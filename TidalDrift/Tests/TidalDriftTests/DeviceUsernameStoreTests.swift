import XCTest
@testable import TidalDrift

final class DeviceUsernameStoreTests: XCTestCase {
    private final class MemoryKeychain: DeviceUsernameKeychain {
        typealias Credential = (username: String, password: String)
        var records: [String: Credential] = [:]
        var locked = false
        var prompts = 0

        func peekCredential(for account: String) -> Credential? { locked ? nil : records[account] }
        func getCredential(for account: String) throws -> Credential? {
            prompts += 1
            return records[account]
        }
        func hasCredential(for account: String) -> Bool { records[account] != nil }
        func updateCredentialValue(for account: String, username: String, password: String) throws {
            records[account] = (username, password)
        }
        func deleteCredential(for account: String) throws { records.removeValue(forKey: account) }
    }

    private let device = DiscoveredDevice(name: "Office", hostname: "office.local", ipAddress: "192.0.2.2")
    private let keychain = MemoryKeychain()

    func testSavedHintNeverMigratesOrCopiesALegacyPassword() throws {
        let store = DeviceUsernameStore(device: device, keychain: keychain)
        keychain.records[device.stableId] = ("old", "legacy")
        XCTAssertEqual(try store.load(unlock: false), .remembered("old"))
        XCTAssertNil(keychain.records[device.identityKey])
        try store.save("new")
        XCTAssertEqual(try store.load(unlock: false), .remembered("new"))
        XCTAssertEqual(keychain.records[device.stableId]?.password, "legacy")
        XCTAssertEqual(keychain.records.values.map(\.password).sorted(), ["", "legacy"])
    }

    func testForgetRemovesCurrentAndLegacyAliasesAndKeepsMetalPassword() throws {
        let store = DeviceUsernameStore(device: device, keychain: keychain)
        let metal = LocalCastViewerLogin(device: device).account
        keychain.records[metal] = ("Metal Streaming", "cast")
        for alias in device.credentialAliases { keychain.records[alias] = ("old", "legacy") }
        try store.save("new")
        try store.forget()
        XCTAssertEqual(try store.load(unlock: false), .none)
        XCTAssertEqual(Array(keychain.records.keys), [metal])
    }

    func testBiometricPromptRequiresExplicitUnlock() throws {
        let store = DeviceUsernameStore(device: device, keychain: keychain)
        try store.save("alex")
        keychain.locked = true
        XCTAssertEqual(try store.load(unlock: false), .locked)
        XCTAssertEqual(keychain.prompts, 0)
        XCTAssertEqual(try store.load(unlock: true), .remembered("alex"))
        XCTAssertEqual(keychain.prompts, 1)
    }

    func testRejectsPastedCredentialsAndControlCharactersBeforeSaving() {
        let store = DeviceUsernameStore(device: device, keychain: keychain)
        for input in ["", "  ", "alex:secret", "alex\nsecret"] {
            XCTAssertThrowsError(try store.save(input))
        }
        XCTAssertTrue(keychain.records.isEmpty)
    }
}
