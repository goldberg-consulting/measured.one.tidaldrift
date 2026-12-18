import XCTest
@testable import TidalDrift

final class LocalCastPasswordTests: XCTestCase {
    func testProtectedKeychainRequiresSignedIdentity() {
        XCTAssertFalse(KeychainService.supportsProtectedStore(identifier: nil, groups: []))
        XCTAssertFalse(KeychainService.supportsProtectedStore(identifier: "", groups: [""]))
        XCTAssertTrue(KeychainService.supportsProtectedStore(identifier: "TEAM.example", groups: []))
        XCTAssertTrue(KeychainService.supportsProtectedStore(identifier: nil, groups: ["TEAM.example"]))
    }

    func testViewerOverlayPassesThroughLocalControlsOnly() {
        let frames = ViewerOverlayFrames()
        frames.frames = [CGRect(x: 100, y: 800, width: 320, height: 40)]
        XCTAssertTrue(frames.contains(CGPoint(x: 390, y: 820)))
        XCTAssertFalse(frames.contains(CGPoint(x: 20, y: 820)))
        XCTAssertFalse(frames.contains(CGPoint(x: 390, y: 100)))
        frames.frames = []
        XCTAssertFalse(frames.contains(CGPoint(x: 390, y: 820)))
    }

    private let legacyKey = "localCastHostPassword"
    private let device = DiscoveredDevice(name: "Office", hostname: "office.local", ipAddress: "192.0.2.1", peerId: "1234")

    private func preferences() throws -> UserDefaults {
        let suite = "LocalCastPasswordTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testHostOnlyMigratesAfterVerifiedKeychainMiss() throws {
        let defaults = try preferences()
        defaults.set("old", forKey: legacyKey)
        var writes = [String]()
        let store = LocalCastPasswordStore(read: { nil }, write: { writes.append($0) }, defaults: defaults)
        XCTAssertEqual(try store.load(), "old")
        XCTAssertEqual(writes, ["old"])
        XCTAssertNil(defaults.string(forKey: legacyKey))
    }

    func testKeychainReadFailureDoesNotResurrectLegacyPassword() throws {
        let defaults = try preferences()
        defaults.set("legacy", forKey: legacyKey)
        let store = LocalCastPasswordStore(
            read: { throw KeychainError.authenticationFailed },
            write: { _ in XCTFail("Unexpected write") },
            defaults: defaults
        )
        XCTAssertThrowsError(try store.load())
        XCTAssertEqual(defaults.string(forKey: legacyKey), "legacy")
    }

    func testFailedSaveKeepsOnlyRemainingCopy() throws {
        let defaults = try preferences()
        defaults.set("legacy", forKey: legacyKey)
        let store = LocalCastPasswordStore(read: { nil }, write: { _ in throw KeychainError.saveFailed(-1) }, defaults: defaults)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save("replacement"))
        XCTAssertEqual(defaults.string(forKey: legacyKey), "legacy")
    }

    func testCurrentHostPasswordWinsAndEmptyEditsNeverWrite() throws {
        let defaults = try preferences()
        defaults.set("stale", forKey: legacyKey)
        let store = LocalCastPasswordStore(read: { "current" }, write: { _ in XCTFail("Unexpected write") }, defaults: defaults)
        XCTAssertEqual(try store.load(), "current")
        XCTAssertNil(defaults.string(forKey: legacyKey))
        XCTAssertThrowsError(try store.save(""))
    }

    func testViewerCredentialIsSeparateAndStableAcrossNetworkChanges() {
        let account = LocalCastViewerLogin(device: device).account
        XCTAssertFalse(device.credentialAliases.contains(account))
        var changed = device
        changed.ipAddress = "192.0.2.2"
        changed.hostname = "office-wifi.local"
        XCTAssertEqual(LocalCastViewerLogin(device: changed).account, account)
        changed.peerId = "5678"
        XCTAssertNotEqual(LocalCastViewerLogin(device: changed).account, account)
    }

    func testRetryOnlySavesCorrectedCredentialAfterSuccess() {
        var login = LocalCastViewerLogin(device: device)
        XCTAssertFalse(login.hasAttemptedPassword)
        login.submitted(password: "mistake", remember: true)
        login.rejected()
        XCTAssertNil(login.takeAuthenticatedPassword())
        XCTAssertTrue(login.hasAttemptedPassword)
        XCTAssertTrue(login.remember)
        login.submitted(password: " corrected ", remember: true)
        XCTAssertEqual(login.takeAuthenticatedPassword(), " corrected ")
        XCTAssertNil(login.takeAuthenticatedPassword())
    }

    func testExistingAndOneTimeLoginsNeverTriggerKeychainWrites() {
        var login = LocalCastViewerLogin(device: device)
        login.useStoredPassword()
        XCTAssertTrue(login.hasAttemptedPassword)
        XCTAssertNil(login.takeAuthenticatedPassword())
        login.rejected()
        login.submitted(password: "one time", remember: false)
        XCTAssertNil(login.takeAuthenticatedPassword())
        XCTAssertFalse(login.remember)
    }
}
