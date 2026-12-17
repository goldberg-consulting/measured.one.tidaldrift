import CryptoKit
import Foundation
import Security

/// Hosting must work unattended after wake. Keep the existing, device-local
/// host record separate from viewer credentials that may require Touch ID.
struct LocalCastPasswordStore {
    static let host = LocalCastPasswordStore(
        read: readHostItem, write: writeHostItem, defaults: .standard
    )
    private static let legacyKey = "localCastHostPassword"
    let read: () throws -> String?
    let write: (String) throws -> Void
    let defaults: UserDefaults

    func save(_ password: String) throws {
        guard !password.isEmpty else { throw KeychainError.invalidData }
        try write(password)
        defaults.removeObject(forKey: Self.legacyKey)
    }

    func load() throws -> String? {
        // Only an actual missing item permits migration. A locked Keychain
        // must not revive an outdated password from preferences.
        if let stored = try read() {
            defaults.removeObject(forKey: Self.legacyKey)
            return stored
        }
        guard let legacy = defaults.string(forKey: Self.legacyKey), !legacy.isEmpty else { return nil }
        try save(legacy)
        return legacy
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: AppIdentity.keychainService("com.tidaldrift.localcast"),
            kSecAttrAccount as String: "hostPassword"
        ]
    }

    private static func readHostItem() throws -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.retrieveFailed(status) }
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8),
              !password.isEmpty else { throw KeychainError.invalidData }
        return password
    }

    private static func writeHostItem(_ password: String) throws {
        let value = [kSecValueData as String: Data(password.utf8)]
        let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError.updateFailed(status) }
        var attributes = query
        attributes[kSecValueData as String] = Data(password.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(attributes as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError.saveFailed(added) }
    }
}

/// Use the app's existing Keychain protection and biometric migration policy,
/// but never look up a screen/file sharing credential or a legacy alias.
struct LocalCastViewerLogin {
    let account: String
    private(set) var hasAttemptedPassword = false
    private(set) var remember = false
    private var pendingPassword: String?

    init(device: DiscoveredDevice) {
        let digest = SHA256.hash(data: Data(device.identityKey.utf8))
        account = "Metal Streaming " + digest.map { String(format: "%02x", $0) }.joined()
    }

    mutating func useStoredPassword() {
        hasAttemptedPassword = true
        remember = true
        pendingPassword = nil
    }

    mutating func submitted(password: String, remember: Bool) {
        hasAttemptedPassword = true
        self.remember = remember
        pendingPassword = remember && !password.isEmpty ? password : nil
    }

    mutating func rejected() {
        pendingPassword = nil
    }

    /// Called once the encrypted authSuccess arrives. Heartbeats and video
    /// cannot cause a credential write, even on an unauthenticated stream.
    mutating func takeAuthenticatedPassword() -> String? {
        defer { pendingPassword = nil }
        return pendingPassword
    }
}
