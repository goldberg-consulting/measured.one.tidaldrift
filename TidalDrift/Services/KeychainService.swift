import Foundation
import Security
import LocalAuthentication

struct KeychainStoreBackend {
    let copyMatching: ([String: Any]) -> (OSStatus, AnyObject?)
    let add: ([String: Any]) -> OSStatus
    let update: ([String: Any], [String: Any]) -> OSStatus
    let delete: ([String: Any]) -> OSStatus

    static let system = KeychainStoreBackend(
        copyMatching: { query in
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            return (status, result)
        },
        add: { attributes in
            SecItemAdd(attributes as CFDictionary, nil)
        },
        update: { query, attributes in
            SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        },
        delete: { query in
            SecItemDelete(query as CFDictionary)
        }
    )
}

struct KeychainEnvironment {
    var serviceName: String = AppIdentity.keychainService("com.tidaldrift.credentials")
    var backend: KeychainStoreBackend = .system
    var biometricsEnabled: () -> Bool = { AppState.shared.settings.useBiometrics }
    var dataProtectionAvailable: (() -> Bool)?
    var authenticateForRead: (String) -> Bool = KeychainService.evaluateBiometricReadGate
    var authenticateForMigration: () async -> LAContext? = KeychainService.evaluateMigrationContext
}

class KeychainService {
    static let shared = KeychainService()

    private let environment: KeychainEnvironment
    private var serviceName: String { environment.serviceName }
    private var backend: KeychainStoreBackend { environment.backend }

    /// Whether to require biometric authentication for credential access
    var requireBiometricAuth: Bool {
        environment.biometricsEnabled()
    }

    init(environment: KeychainEnvironment = KeychainEnvironment()) {
        self.environment = environment
    }

    // A missing-item lookup can return errSecItemNotFound even when a
    // subsequent update would fail with errSecMissingEntitlement (-34018).
    // Check the signed process before choosing a store for the entire session.
    static func supportsProtectedStore(identifier: String?, groups: [String]) -> Bool {
        !(identifier ?? "").isEmpty || groups.contains { !$0.isEmpty }
    }

    private static let hasKeychainIdentity: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        func entitlement(_ name: String) -> Any? {
            SecTaskCopyValueForEntitlement(task, name as CFString, nil)
        }
        return supportsProtectedStore(
            identifier: entitlement("com.apple.application-identifier") as? String,
            groups: entitlement("keychain-access-groups") as? [String] ?? [])
    }()

    /// Password storage is available on all macOS builds: provisioned builds
    /// use the Data Protection Keychain with native biometric ACLs, while
    /// standard builds use the macOS login Keychain and gate reads with an
    /// in-app Touch ID prompt when biometrics are enabled.
    var canRememberMetalPassword: Bool {
        true
    }

    var usesDataProtectionKeychain: Bool {
        useDataProtectionKeychain
    }

    private var needsInAppBiometricGate: Bool {
        requireBiometricAuth && !useDataProtectionKeychain
    }

    private var dataProtectionProbe: Bool?
    private let probeLock = NSLock()
    private var useDataProtectionKeychain: Bool {
        if let override = environment.dataProtectionAvailable {
            return override()
        }
        guard Self.hasKeychainIdentity else { return false }
        probeLock.lock()
        defer { probeLock.unlock() }
        if let known = dataProtectionProbe { return known }
        let probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: "com.tidaldrift.keychain-probe",
            kSecUseDataProtectionKeychain as String: true,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail
        ]
        let (status, _) = backend.copyMatching(probe)
        let usable = status != errSecMissingEntitlement
        dataProtectionProbe = usable
        if usable { migrateLegacyItemsIfNeeded() }
        return usable
    }

    private func baseQuery(account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecUseDataProtectionKeychain as String: useDataProtectionKeychain
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    private static let legacyMigrationKey = "keychainLegacyMigrationDone"

    /// One-time copy of items saved before queries pinned the data protection
    /// keychain. Legacy items carry no ACL, so reading them never prompts.
    /// Runs from the `useDataProtectionKeychain` initializer, so it must not
    /// touch that property; it addresses both keychains explicitly.
    private func migrateLegacyItemsIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.legacyMigrationKey) else { return }
        defer { UserDefaults.standard.set(true, forKey: Self.legacyMigrationKey) }

        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecUseDataProtectionKeychain as String: false,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail
        ]
        let (legacyStatus, result) = backend.copyMatching(legacyQuery)
        guard legacyStatus == errSecSuccess,
              let items = result as? [[String: Any]] else { return }

        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data else { continue }
            var add: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true,
                kSecValueData as String: data
            ]
            guard (try? applyProtection(to: &add)) != nil else { continue }
            let status = backend.add(add)
            guard status == errSecSuccess || status == errSecDuplicateItem else { continue }
            let legacyDelete: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: false
            ]
            _ = backend.delete(legacyDelete)
        }
    }

    /// Attach the protection class that matches the current biometric setting.
    private func applyProtection(to attributes: inout [String: Any]) throws {
        guard attributes[kSecUseDataProtectionKeychain as String] as? Bool == true else { return }
        if requireBiometricAuth {
            guard let accessControl = createAccessControl(requireBiometrics: true) else {
                throw KeychainError.protectedStoreUnavailable
            }
            attributes[kSecAttrAccessControl as String] = accessControl
        } else {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        }
    }

    /// Credential structure for JSON encoding (safer than delimiter-based storage)
    private struct StoredCredential: Codable {
        let username: String
        let password: String
    }

    /// Create access control with optional biometric requirement
    private func createAccessControl(requireBiometrics: Bool? = nil) -> SecAccessControl? {
        if requireBiometrics ?? requireBiometricAuth {
            // Require biometric auth (Touch ID/Face ID) or device passcode
            return SecAccessControlCreateWithFlags(
                kCFAllocatorDefault,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                [.userPresence],
                nil
            )
        }
        return nil
    }

    func saveCredential(for deviceId: String, username: String, password: String) throws {
        let credential = StoredCredential(username: username, password: password)
        let data: Data
        do {
            data = try JSONEncoder().encode(credential)
        } catch {
            throw KeychainError.encodingFailed
        }

        let query = baseQuery(account: deviceId)

        // Login-keychain items do not carry Data Protection ACLs, so update in
        // place instead of deleting before re-adding.
        guard useDataProtectionKeychain else {
            try updateCredentialValue(for: deviceId, username: username, password: password)
            return
        }

        // Validate and prepare protection attributes before deleting so a
        // validation error cannot wipe an existing item.
        var addQuery = query
        addQuery[kSecValueData as String] = data
        try applyProtection(to: &addQuery)

        // Delete and re-add rather than update: SecItemUpdate cannot change
        // the protection class, so an item saved before Touch ID was enabled
        // would otherwise keep its old ACL forever.
        let deleteStatus = backend.delete(query)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            throw KeychainError.deleteFailed(deleteStatus)
        }

        let addStatus = backend.add(addQuery)
        if addStatus == errSecDuplicateItem {
            // Lost a race with a concurrent save; the value wins, the ACL is
            // whatever the winner set.
            let update: [String: Any] = [kSecValueData as String: data]
            let retryStatus = backend.update(query, update)
            guard retryStatus == errSecSuccess else {
                throw KeychainError.updateFailed(retryStatus)
            }
            return
        }
        guard addStatus == errSecSuccess else {
            throw KeychainError.saveFailed(addStatus)
        }
    }

    /// Change the value while preserving the existing item's protection class.
    /// Explicit biometric policy migrations use saveCredential separately.
    func updateCredentialValue(for account: String, username: String, password: String) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(StoredCredential(username: username, password: password))
        } catch {
            throw KeychainError.encodingFailed
        }
        let query = baseQuery(account: account)
        let changes = [kSecValueData as String: data]
        let status = backend.update(query, changes)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError.updateFailed(status) }

        var attributes = query
        attributes[kSecValueData as String] = data
        try applyProtection(to: &attributes)
        let added = backend.add(attributes)
        guard added == errSecSuccess else { throw KeychainError.saveFailed(added) }
    }

    func saveCredential(for device: DiscoveredDevice, username: String, password: String) throws {
        try saveCredential(for: device.identityKey, username: username, password: password)
    }

    func getCredential(for deviceId: String) throws -> (username: String, password: String)? {
        try copyCredential(for: deviceId, allowUI: true)
    }

    /// Look up the device's credential under every identity it has ever been
    /// keyed by (peer ID, manual ref, hostname, cache UUID, legacy name_ip).
    /// A hit under a non-canonical alias is re-saved under the canonical key
    /// so the next lookup is direct. This is what keeps a saved login seated
    /// when the computer comes back with a new IP, a different NIC, or a
    /// late-resolving hostname.
    func getCredential(for device: DiscoveredDevice) throws -> (username: String, password: String)? {
        let aliases = device.credentialAliases
        guard let canonical = aliases.first else { return nil }

        for alias in aliases {
            guard let credentials = try copyCredential(for: alias, allowUI: true) else { continue }
            if alias != canonical {
                try saveCredential(for: canonical, username: credentials.username, password: credentials.password)
                try? deleteCredential(for: alias)
            }
            return credentials
        }
        return nil
    }

    /// Reads a credential without ever triggering a biometric prompt or sheet.
    /// Returns nil if the item exists but requires authentication. Use this
    /// from SwiftUI view bodies and other paths where blocking the main
    /// thread on Touch ID would freeze the UI. When you need the value for
    /// an actual connection, call `getCredential(for:)` from a background
    /// task after the app has been activated.
    func peekCredential(for deviceId: String) -> (username: String, password: String)? {
        guard let credentials = try? copyCredential(for: deviceId, allowUI: false) else {
            return nil
        }
        return credentials
    }

    /// Alias-walking variant of `peekCredential`. Read-only: no migration,
    /// so it stays safe to call from SwiftUI view bodies.
    func peekCredential(for device: DiscoveredDevice) -> (username: String, password: String)? {
        for alias in device.credentialAliases {
            if let credentials = peekCredential(for: alias) {
                return credentials
            }
        }
        return nil
    }

    private func copyCredential(for deviceId: String, allowUI: Bool) throws -> (username: String, password: String)? {
        if needsInAppBiometricGate {
            guard allowUI else { return nil }
            guard hasCredential(for: deviceId) else { return nil }
            let reason = deviceId.hasPrefix("Metal Streaming ")
                ? "Access your saved LocalCast password"
                : "Access saved credentials"
            guard environment.authenticateForRead(reason) else {
                throw KeychainError.authenticationFailed
            }
        }

        var query = baseQuery(account: deviceId)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        if allowUI && useDataProtectionKeychain {
            let context = LAContext()
            context.localizedReason = deviceId.hasPrefix("Metal Streaming ")
                ? "Access your saved LocalCast password"
                : "Access saved credentials"
            query[kSecUseAuthenticationContext as String] = context
        } else if !allowUI {
            // Probe-only read: returns errSecInteractionNotAllowed instead
            // of putting up Touch ID. The caller treats that as "no credential
            // available right now" and falls back to the auth-required path
            // only when the user explicitly initiates a connection.
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        }

        let (status, result) = backend.copyMatching(query)

        guard status == errSecSuccess, let data = result as? Data else {
            switch status {
            case errSecItemNotFound, errSecInteractionNotAllowed:
                return nil
            case errSecUserCanceled, errSecAuthFailed:
                throw KeychainError.authenticationFailed
            default:
                throw KeychainError.retrieveFailed(status)
            }
        }

        return try decodeCredential(from: data)
    }

    private func decodeCredential(from data: Data) throws -> (username: String, password: String) {
        if let credential = try? JSONDecoder().decode(StoredCredential.self, from: data) {
            return (username: credential.username, password: credential.password)
        }

        if let credentials = String(data: data, encoding: .utf8) {
            let parts = credentials.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 {
                return (username: parts[0], password: parts[1])
            }
        }

        throw KeychainError.invalidData
    }

    func deleteCredential(for deviceId: String) throws {
        let status = backend.delete(baseQuery(account: deviceId))

        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.deleteFailed(status)
        }
    }

    func deleteCredential(for device: DiscoveredDevice) throws {
        let aliases = device.credentialAliases
        guard let canonical = aliases.first else { return }
        try deleteCredential(for: canonical)
        for alias in aliases.dropFirst() {
            try? deleteCredential(for: alias)
        }
    }

    func hasCredential(for deviceId: String) -> Bool {
        var query = baseQuery(account: deviceId)
        query[kSecReturnData as String] = false
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail

        let (status, _) = backend.copyMatching(query)
        return status == errSecSuccess
    }

    func hasCredential(for device: DiscoveredDevice) -> Bool {
        device.credentialAliases.contains { hasCredential(for: $0) }
    }

    func getAllSavedDeviceIds() throws -> [String] {
        var query = baseQuery()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll

        let (status, result) = backend.copyMatching(query)

        guard status == errSecSuccess,
              let items = result as? [[String: Any]] else {
            if status == errSecItemNotFound {
                return []
            }
            throw KeychainError.retrieveFailed(status)
        }

        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    private static func laErrorCode(from error: NSError?) -> LAError.Code? {
        guard let error, error.domain == LAErrorDomain else { return nil }
        return LAError.Code(rawValue: error.code)
    }

    private enum BiometricGateDisposition {
        case prompt(LAPolicy)
        case allowWithoutPrompt
        case deny
    }

    private static func biometricGateDisposition(for context: LAContext) -> BiometricGateDisposition {
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            return .prompt(.deviceOwnerAuthentication)
        }
        switch laErrorCode(from: error) {
        case .biometryNotAvailable, .biometryNotEnrolled:
            return .allowWithoutPrompt
        case .biometryLockout:
            return .prompt(.deviceOwnerAuthentication)
        default:
            return .deny
        }
    }

    /// Evaluate Touch ID (with password fallback) when available on this Mac.
    /// Returns `true` if authenticated or if Touch ID hardware/enrollment is
    /// genuinely unavailable ("Use Touch ID when available"); returns `false`
    /// on cancellation, failure, or lockout rejection.
    static func evaluateBiometricReadGate(reason: String) -> Bool {
        let context = LAContext()
        switch biometricGateDisposition(for: context) {
        case .allowWithoutPrompt:
            return true
        case .deny:
            return false
        case .prompt(let policy):
            let semaphore = DispatchSemaphore(value: 0)
            var authenticated = false
            context.evaluatePolicy(policy, localizedReason: reason) { success, _ in
                authenticated = success
                semaphore.signal()
            }
            semaphore.wait()
            return authenticated
        }
    }

    static func evaluateMigrationContext() async -> LAContext? {
        let context = LAContext()
        context.localizedReason = "Update saved credentials for the new authentication setting"

        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return nil
        }
        let authenticated = await withCheckedContinuation { continuation in
            context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Update saved credentials"
            ) { success, _ in
                continuation.resume(returning: success)
            }
        }
        return authenticated ? context : nil
    }

    func authenticateWithBiometrics(reason: String) async -> Bool {
        let context = LAContext()
        guard case .prompt(let policy) = Self.biometricGateDisposition(for: context) else {
            return false
        }

        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(policy, localizedReason: reason) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }

    /// Result of a biometric-ACL migration pass.
    struct MigrationSummary {
        let processed: Int
        let migrated: Int
        let skipped: Int
        let failed: Int
    }

    /// Re-save every credential in the Data Protection Keychain under the
    /// access policy that matches the current `useBiometrics` setting. Use this
    /// when the user changes Touch ID so previously-saved items update their
    /// Keychain ACL. On standard builds using the login Keychain, Touch ID is
    /// enforced dynamically on read so no destructive rewrite pass is needed.
    func migrateCredentialsToCurrentBiometricSetting() async throws -> MigrationSummary {
        guard useDataProtectionKeychain else {
            return MigrationSummary(processed: 0, migrated: 0, skipped: 0, failed: 0)
        }

        if requireBiometricAuth && createAccessControl(requireBiometrics: true) == nil {
            throw KeychainError.protectedStoreUnavailable
        }

        let allAccounts = try getAllSavedDeviceIds()
        guard !allAccounts.isEmpty else {
            return MigrationSummary(processed: 0, migrated: 0, skipped: 0, failed: 0)
        }

        let context = await environment.authenticateForMigration()

        var migrated = 0
        var skipped = 0
        var failed = 0

        for account in allAccounts {
            // Read with the shared context. Items not protected by an ACL
            // succeed without prompting; ACL-protected items reuse the
            // context's prior evaluation.
            let credentials: (username: String, password: String)?
            do {
                credentials = try readWithContext(account: account, context: context)
            } catch {
                failed += 1
                continue
            }

            guard let credentials else {
                skipped += 1
                continue
            }

            // Re-save through saveCredential (which validates before deleting
            // and re-adding). Never pre-delete here; if re-adding fails, restore
            // the item under its previous protection class.
            do {
                try saveCredential(for: account, username: credentials.username, password: credentials.password)
                migrated += 1
            } catch {
                restoreMigratedCredential(
                    account: account,
                    credentials: credentials,
                    previousRequireBiometrics: !requireBiometricAuth
                )
                failed += 1
            }
        }

        return MigrationSummary(processed: allAccounts.count, migrated: migrated, skipped: skipped, failed: failed)
    }

    private func restoreMigratedCredential(
        account: String,
        credentials: (username: String, password: String),
        previousRequireBiometrics: Bool
    ) {
        guard !hasCredential(for: account),
              let data = try? JSONEncoder().encode(StoredCredential(username: credentials.username, password: credentials.password)) else {
            return
        }
        var restoreQuery = baseQuery(account: account)
        restoreQuery[kSecValueData as String] = data
        if previousRequireBiometrics, let accessControl = createAccessControl(requireBiometrics: true) {
            restoreQuery[kSecAttrAccessControl as String] = accessControl
        } else {
            restoreQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        }
        _ = backend.add(restoreQuery)
    }

    private func readWithContext(account: String, context: LAContext?) throws -> (username: String, password: String)? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if let context {
            query[kSecUseAuthenticationContext as String] = context
        } else {
            // No usable context: read non-prompting so we never block here.
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        }

        let (status, result) = backend.copyMatching(query)
        guard status == errSecSuccess, let data = result as? Data else {
            switch status {
            case errSecItemNotFound, errSecInteractionNotAllowed:
                return nil
            case errSecUserCanceled, errSecAuthFailed:
                throw KeychainError.authenticationFailed
            default:
                throw KeychainError.retrieveFailed(status)
            }
        }

        return try decodeCredential(from: data)
    }
}

enum KeychainError: LocalizedError {
    case protectedStoreUnavailable
    case encodingFailed
    case saveFailed(OSStatus)
    case updateFailed(OSStatus)
    case retrieveFailed(OSStatus)
    case deleteFailed(OSStatus)
    case invalidData
    case authenticationFailed

    var errorDescription: String? {
        switch self {
        case .protectedStoreUnavailable: return "This build cannot save Touch ID protected credentials."
        case .encodingFailed:
            return "Failed to encode credentials"
        case .saveFailed(let status):
            return "Failed to save credentials (error: \(status))"
        case .updateFailed(let status):
            return "Failed to update credentials (error: \(status))"
        case .retrieveFailed(let status):
            return "Failed to retrieve credentials (error: \(status))"
        case .deleteFailed(let status):
            return "Failed to delete credentials (error: \(status))"
        case .invalidData:
            return "Invalid credential data"
        case .authenticationFailed:
            return "Biometric authentication failed or was cancelled"
        }
    }
}
