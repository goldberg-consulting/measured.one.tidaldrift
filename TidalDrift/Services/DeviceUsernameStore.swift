import Foundation

protocol DeviceUsernameKeychain {
    func peekCredential(for account: String) -> (username: String, password: String)?
    func getCredential(for account: String) throws -> (username: String, password: String)?
    func hasCredential(for account: String) -> Bool
    func updateCredentialValue(for account: String, username: String, password: String) throws
    func deleteCredential(for account: String) throws
}

extension KeychainService: DeviceUsernameKeychain {}

/// VNC, SMB, AFP and SSH delegate authentication to the receiving app.
/// Store an optional username separately so saving a hint never rewrites an
/// older login. Read legacy aliases individually to avoid password migration.
struct DeviceUsernameStore {
    private let keychain: DeviceUsernameKeychain
    private let accounts: [String]
    private let primary: String

    init(device: DiscoveredDevice, keychain: DeviceUsernameKeychain = KeychainService.shared) {
        self.keychain = keychain
        let aliases = device.credentialAliases
        primary = "username:v1:" + device.identityKey
        accounts = aliases.map { "username:v1:" + $0 } + aliases
    }

    enum Login: Equatable {
        case none
        case locked
        case remembered(String)
    }

    static func hint(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.contains(":"), value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }

    func load(unlock: Bool) throws -> Login {
        for account in accounts where keychain.hasCredential(for: account) {
            let username = unlock
                ? try keychain.getCredential(for: account)?.username
                : keychain.peekCredential(for: account)?.username
            guard let username else { return .locked }
            return .remembered(Self.hint(username) ?? "")
        }
        return .none
    }

    func save(_ value: String) throws {
        guard let username = Self.hint(value) else { throw KeychainError.invalidData }
        // Keep the existing Keychain payload format for biometric migrations.
        try keychain.updateCredentialValue(for: primary, username: username, password: "")
    }

    func forget() throws {
        for account in accounts { try keychain.deleteCredential(for: account) }
    }

    /// Passive Keychain lookup (never triggers a biometric prompt) for quick
    /// connections initiated from the menu bar.
    static func rememberedUsername(
        for device: DiscoveredDevice,
        keychain: DeviceUsernameKeychain = KeychainService.shared
    ) -> String? {
        guard case .remembered(let value) = try? DeviceUsernameStore(device: device, keychain: keychain).load(unlock: false) else {
            return nil
        }
        return Self.hint(value)
    }
}
