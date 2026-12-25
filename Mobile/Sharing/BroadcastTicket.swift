import Foundation
import Security

/// ReplayKit runs in a separate process. Share only a single short-lived
/// invitation with it, never the viewer's saved Mac credentials.
struct BroadcastTicket: Codable {
    let address: String
    let code: String
    private let expiry: Date

    init(address: String, code: String) {
        self.address = address
        self.code = code
        expiry = Date().addingTimeInterval(120)
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "TidalDrift.Broadcast",
         kSecAttrAccount as String: "pending",
         kSecAttrAccessGroup as String: Bundle.main.object(forInfoDictionaryKey: "MirrorGroup") as? String ?? ""]
    }

    static func clear() { SecItemDelete(query as CFDictionary) }

    func save() -> Bool {
        Self.clear()
        var item = Self.query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = try? JSONEncoder().encode(self)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func take() -> Self? {
        var item = query
        item[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &value) == errSecSuccess,
              SecItemDelete(query as CFDictionary) == errSecSuccess,
              let data = value as? Data, let ticket = try? JSONDecoder().decode(Self.self, from: data),
              ticket.expiry > Date() else { return nil }
        return ticket
    }
}
