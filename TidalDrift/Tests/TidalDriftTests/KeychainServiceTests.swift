import Foundation
import LocalAuthentication
import Security
import XCTest
@testable import TidalDrift

final class KeychainServiceTests: XCTestCase {
    private struct StoreKey: Hashable {
        let service: String
        let account: String
        let dataProtection: Bool
    }

    private struct StoreEntry {
        var data: Data
        var hasAccessControl: Bool
        var accessible: String?
    }

    private final class InMemoryKeychainBackend {
        var items: [StoreKey: StoreEntry] = [:]
        var deleteCount = 0
        var addCount = 0
        var updateCount = 0
        var lastCopyQuery: [String: Any]?
        var shouldFailAdd: (([String: Any]) -> OSStatus?)?

        func makeBackend() -> KeychainStoreBackend {
            KeychainStoreBackend(
                copyMatching: { [weak self] query in
                    guard let self else { return (errSecParam, nil) }
                    self.lastCopyQuery = query
                    let service = query[kSecAttrService as String] as? String ?? ""
                    let dataProtection = query[kSecUseDataProtectionKeychain as String] as? Bool ?? false

                    if (query[kSecMatchLimit as String] as? String) == (kSecMatchLimitAll as String) {
                        let matching: [[String: Any]] = self.items.compactMap { key, entry in
                            guard key.service == service && key.dataProtection == dataProtection else { return nil }
                            return [
                                kSecAttrAccount as String: key.account,
                                kSecValueData as String: entry.data
                            ]
                        }
                        if matching.isEmpty { return (errSecItemNotFound, nil) }
                        return (errSecSuccess, matching as NSArray)
                    }

                    guard let account = query[kSecAttrAccount as String] as? String else {
                        return (errSecParam, nil)
                    }
                    let key = StoreKey(service: service, account: account, dataProtection: dataProtection)
                    guard let entry = self.items[key] else {
                        return (errSecItemNotFound, nil)
                    }
                    if query[kSecReturnData as String] as? Bool == false {
                        return (errSecSuccess, nil)
                    }
                    return (errSecSuccess, entry.data as NSData)
                },
                add: { [weak self] attributes in
                    guard let self else { return errSecParam }
                    self.addCount += 1
                    if let failure = self.shouldFailAdd?(attributes) {
                        return failure
                    }
                    guard let service = attributes[kSecAttrService as String] as? String,
                          let account = attributes[kSecAttrAccount as String] as? String,
                          let data = attributes[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    let dataProtection = attributes[kSecUseDataProtectionKeychain as String] as? Bool ?? false
                    let key = StoreKey(service: service, account: account, dataProtection: dataProtection)
                    if self.items[key] != nil {
                        return errSecDuplicateItem
                    }
                    self.items[key] = StoreEntry(
                        data: data,
                        hasAccessControl: attributes[kSecAttrAccessControl as String] != nil,
                        accessible: attributes[kSecAttrAccessible as String] as? String
                    )
                    return errSecSuccess
                },
                update: { [weak self] query, changes in
                    guard let self else { return errSecParam }
                    self.updateCount += 1
                    guard let service = query[kSecAttrService as String] as? String,
                          let account = query[kSecAttrAccount as String] as? String,
                          let data = changes[kSecValueData as String] as? Data else {
                        return errSecParam
                    }
                    let dataProtection = query[kSecUseDataProtectionKeychain as String] as? Bool ?? false
                    let key = StoreKey(service: service, account: account, dataProtection: dataProtection)
                    guard var existing = self.items[key] else {
                        return errSecItemNotFound
                    }
                    existing.data = data
                    self.items[key] = existing
                    return errSecSuccess
                },
                delete: { [weak self] query in
                    guard let self else { return errSecParam }
                    self.deleteCount += 1
                    guard let service = query[kSecAttrService as String] as? String,
                          let account = query[kSecAttrAccount as String] as? String else {
                        return errSecParam
                    }
                    let dataProtection = query[kSecUseDataProtectionKeychain as String] as? Bool ?? false
                    let key = StoreKey(service: service, account: account, dataProtection: dataProtection)
                    return self.items.removeValue(forKey: key) != nil ? errSecSuccess : errSecItemNotFound
                }
            )
        }
    }

    private func makeService(
        store: InMemoryKeychainBackend = InMemoryKeychainBackend(),
        biometricsEnabled: @escaping () -> Bool,
        dataProtectionAvailable: Bool,
        authenticateForRead: @escaping (String) -> Bool = { _ in true },
        authenticateForMigration: @escaping () async -> LAContext? = { LAContext() }
    ) -> KeychainService {
        KeychainService(
            environment: KeychainEnvironment(
                serviceName: "com.tidaldrift.tests.credentials",
                backend: store.makeBackend(),
                biometricsEnabled: biometricsEnabled,
                dataProtectionAvailable: { dataProtectionAvailable },
                authenticateForRead: authenticateForRead,
                authenticateForMigration: authenticateForMigration
            )
        )
    }

    func testCanRememberMetalPasswordWhenBiometricsEnabledWithoutDataProtectionKeychain() {
        let service = makeService(biometricsEnabled: { true }, dataProtectionAvailable: false)
        XCTAssertTrue(service.requireBiometricAuth)
        XCTAssertFalse(service.usesDataProtectionKeychain)
        XCTAssertTrue(service.canRememberMetalPassword)
    }

    func testLoginKeychainSaveAndUpdateSucceedWhenBiometricsEnabled() throws {
        let store = InMemoryKeychainBackend()
        let service = makeService(store: store, biometricsEnabled: { true }, dataProtectionAvailable: false)
        let account = "Metal Streaming deadbeef"

        try service.updateCredentialValue(for: account, username: "Metal Streaming", password: "first-secret-password")
        try service.saveCredential(for: account, username: "Metal Streaming", password: "updated-secret-password")

        XCTAssertEqual(store.deleteCount, 0, "Login keychain updates should not delete existing items")
        let key = StoreKey(service: "com.tidaldrift.tests.credentials", account: account, dataProtection: false)
        let entry = try XCTUnwrap(store.items[key])
        XCTAssertFalse(entry.hasAccessControl)

        let loaded = try service.getCredential(for: account)
        XCTAssertEqual(loaded?.username, "Metal Streaming")
        XCTAssertEqual(loaded?.password, "updated-secret-password")
    }

    func testLoginKeychainBiometricGatePromptsOnlyForExistingItemsAndRespectsResult() throws {
        let store = InMemoryKeychainBackend()
        var promptReasons: [String] = []
        var allowAuth = true
        let service = makeService(
            store: store,
            biometricsEnabled: { true },
            dataProtectionAvailable: false,
            authenticateForRead: { reason in
                promptReasons.append(reason)
                return allowAuth
            }
        )
        let account = "Metal Streaming 1234abcd"

        // Missing item must not trigger a biometric prompt.
        XCTAssertNil(try service.getCredential(for: account))
        XCTAssertTrue(promptReasons.isEmpty)

        try service.updateCredentialValue(for: account, username: "Metal Streaming", password: "super-secret-password")

        // Peek must never prompt or reveal a biometric-gated credential.
        XCTAssertNil(service.peekCredential(for: account))
        XCTAssertTrue(promptReasons.isEmpty)

        // Approved biometric prompt unlocks the saved password.
        let unlocked = try service.getCredential(for: account)
        XCTAssertEqual(unlocked?.password, "super-secret-password")
        XCTAssertEqual(promptReasons.count, 1)
        XCTAssertTrue(promptReasons[0].contains("LocalCast"))

        // Cancelled/failed biometric prompt throws authenticationFailed.
        allowAuth = false
        XCTAssertThrowsError(try service.getCredential(for: account)) { error in
            guard case KeychainError.authenticationFailed = error else {
                return XCTFail("Expected KeychainError.authenticationFailed, got \(error)")
            }
        }
        XCTAssertEqual(promptReasons.count, 2)
    }

    func testDeviceUsernameStoreLocksAndUnlocksWithInAppBiometricGate() throws {
        let store = InMemoryKeychainBackend()
        var prompts = 0
        let service = makeService(
            store: store,
            biometricsEnabled: { true },
            dataProtectionAvailable: false,
            authenticateForRead: { _ in
                prompts += 1
                return true
            }
        )
        let device = DiscoveredDevice(name: "Studio", hostname: "studio.local", ipAddress: "192.0.2.10", peerId: "peer-1")
        let usernameStore = DeviceUsernameStore(device: device, keychain: service)

        try usernameStore.save("eli")
        XCTAssertEqual(try usernameStore.load(unlock: false), .locked)
        XCTAssertEqual(prompts, 0)

        XCTAssertEqual(try usernameStore.load(unlock: true), .remembered("eli"))
        XCTAssertEqual(prompts, 1)
    }

    func testLoginKeychainReadsWithoutPromptWhenBiometricsDisabled() throws {
        let store = InMemoryKeychainBackend()
        var prompts = 0
        let service = makeService(
            store: store,
            biometricsEnabled: { false },
            dataProtectionAvailable: false,
            authenticateForRead: { _ in
                prompts += 1
                return true
            }
        )
        let account = "Metal Streaming 9999"
        try service.updateCredentialValue(for: account, username: "Metal Streaming", password: "open-secret-password")

        XCTAssertEqual(service.peekCredential(for: account)?.password, "open-secret-password")
        XCTAssertEqual(try service.getCredential(for: account)?.password, "open-secret-password")
        XCTAssertEqual(prompts, 0)
    }

    func testDataProtectionKeychainPreservesNativeACLWithoutInAppDoublePrompt() throws {
        let store = InMemoryKeychainBackend()
        var inAppPrompts = 0
        let service = makeService(
            store: store,
            biometricsEnabled: { true },
            dataProtectionAvailable: true,
            authenticateForRead: { _ in
                inAppPrompts += 1
                return true
            }
        )
        let account = "Metal Streaming native"
        try service.saveCredential(for: account, username: "Metal Streaming", password: "acl-protected-password")

        let key = StoreKey(service: "com.tidaldrift.tests.credentials", account: account, dataProtection: true)
        let entry = try XCTUnwrap(store.items[key])
        XCTAssertTrue(entry.hasAccessControl)

        let loaded = try service.getCredential(for: account)
        XCTAssertEqual(loaded?.password, "acl-protected-password")
        XCTAssertEqual(inAppPrompts, 0, "Data Protection Keychain should use native LAContext instead of double-prompting")
        XCTAssertNotNil(store.lastCopyQuery?[kSecUseAuthenticationContext as String])
    }

    func testMigrationWithoutDataProtectionKeychainIsNonDestructiveNoOp() async throws {
        let store = InMemoryKeychainBackend()
        var biometrics = false
        let service = makeService(
            store: store,
            biometricsEnabled: { biometrics },
            dataProtectionAvailable: false
        )
        let account = "Metal Streaming host-1"
        try service.saveCredential(for: account, username: "Metal Streaming", password: "keep-this-password")

        biometrics = true
        let enableSummary = try await service.migrateCredentialsToCurrentBiometricSetting()
        XCTAssertEqual(enableSummary.processed, 0)
        XCTAssertEqual(enableSummary.failed, 0)
        XCTAssertEqual(store.deleteCount, 0)
        XCTAssertEqual(try service.getCredential(for: account)?.password, "keep-this-password")

        biometrics = false
        let disableSummary = try await service.migrateCredentialsToCurrentBiometricSetting()
        XCTAssertEqual(disableSummary.processed, 0)
        XCTAssertEqual(disableSummary.failed, 0)
        XCTAssertEqual(store.deleteCount, 0)
        XCTAssertEqual(try service.getCredential(for: account)?.password, "keep-this-password")
    }

    func testMigrationWithDataProtectionKeychainUpdatesACLNonDestructively() async throws {
        let store = InMemoryKeychainBackend()
        var biometrics = false
        let service = makeService(
            store: store,
            biometricsEnabled: { biometrics },
            dataProtectionAvailable: true
        )
        let account = "Metal Streaming host-2"
        let key = StoreKey(service: "com.tidaldrift.tests.credentials", account: account, dataProtection: true)

        try service.saveCredential(for: account, username: "Metal Streaming", password: "migrate-me-password")
        XCTAssertFalse(try XCTUnwrap(store.items[key]).hasAccessControl)

        biometrics = true
        let onSummary = try await service.migrateCredentialsToCurrentBiometricSetting()
        XCTAssertEqual(onSummary.processed, 1)
        XCTAssertEqual(onSummary.migrated, 1)
        XCTAssertEqual(onSummary.failed, 0)
        XCTAssertTrue(try XCTUnwrap(store.items[key]).hasAccessControl)
        XCTAssertEqual(try service.getCredential(for: account)?.password, "migrate-me-password")

        biometrics = false
        let offSummary = try await service.migrateCredentialsToCurrentBiometricSetting()
        XCTAssertEqual(offSummary.processed, 1)
        XCTAssertEqual(offSummary.migrated, 1)
        XCTAssertEqual(offSummary.failed, 0)
        XCTAssertFalse(try XCTUnwrap(store.items[key]).hasAccessControl)
        XCTAssertEqual(try service.getCredential(for: account)?.password, "migrate-me-password")
    }

    func testMigrationRestoresCredentialWhenDataProtectionReAddFails() async throws {
        let store = InMemoryKeychainBackend()
        var biometrics = false
        let service = makeService(
            store: store,
            biometricsEnabled: { biometrics },
            dataProtectionAvailable: true
        )
        let account = "Metal Streaming host-3"
        let key = StoreKey(service: "com.tidaldrift.tests.credentials", account: account, dataProtection: true)

        try service.saveCredential(for: account, username: "Metal Streaming", password: "do-not-lose-me")
        XCTAssertEqual(store.items.count, 1)

        // Simulate failure when adding an item with a biometric ACL; the
        // non-ACL rollback add should succeed and preserve the credential.
        store.shouldFailAdd = { attributes in
            attributes[kSecAttrAccessControl as String] != nil ? errSecMissingEntitlement : nil
        }

        biometrics = true
        let summary = try await service.migrateCredentialsToCurrentBiometricSetting()
        XCTAssertEqual(summary.processed, 1)
        XCTAssertEqual(summary.migrated, 0)
        XCTAssertEqual(summary.failed, 1)

        // Existing credential must still be present with its original protection.
        let preserved = try XCTUnwrap(store.items[key])
        XCTAssertFalse(preserved.hasAccessControl)
        biometrics = false
        XCTAssertEqual(try service.getCredential(for: account)?.password, "do-not-lose-me")
    }
}
