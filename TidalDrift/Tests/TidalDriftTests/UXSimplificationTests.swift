import XCTest
@testable import TidalDrift

final class UXSimplificationTests: XCTestCase {
    func test_settingsTab_mapsLegacyStoredTabsToConsolidatedTabs() {
        XCTAssertEqual(SettingsTab.fromStored("metalStreaming"), .streaming)
        XCTAssertEqual(SettingsTab.fromStored("permissions"), .diagnostics)
        XCTAssertEqual(SettingsTab.fromStored("maintenance"), .diagnostics)
        XCTAssertEqual(SettingsTab.fromStored("tests"), .diagnostics)
        XCTAssertEqual(SettingsTab.fromStored("about"), .general)
        XCTAssertEqual(SettingsTab.fromStored("security"), .security)
        XCTAssertEqual(SettingsTab.fromStored("unknown-future-tab"), .general)
        XCTAssertEqual(SettingsTab.allCases.count, 5)
    }

    func test_discoveredDevice_identifiesRaspberryPiAndLinuxCapabilities() {
        let pi = DiscoveredDevice(
            name: "raspberrypi",
            hostname: "raspberrypi.local",
            ipAddress: "192.168.1.50",
            services: [.screenSharing, .ssh, .tidalDrift],
            isTidalDriftPeer: true,
            peerModelName: "Raspberry Pi 5 Model B Rev 1.0",
            peerMacOSVersion: "Debian GNU/Linux 12 (bookworm)"
        )
        XCTAssertTrue(pi.isRaspberryPiPeer)
        XCTAssertTrue(pi.isLinuxPeer)
        XCTAssertEqual(pi.peerBadgeLabel, "Pi")
        XCTAssertEqual(pi.deviceIcon, "cpu")
        XCTAssertFalse(pi.supportsLocalCastHost)
        XCTAssertFalse(pi.supportsFileShare)

        let linux = DiscoveredDevice(
            name: "homelab",
            hostname: "homelab.local",
            ipAddress: "192.168.1.51",
            services: [.screenSharing, .ssh, .tidalDrift],
            isTidalDriftPeer: true,
            peerModelName: "Linux",
            peerMacOSVersion: "Ubuntu 24.04 LTS"
        )
        XCTAssertFalse(linux.isRaspberryPiPeer)
        XCTAssertTrue(linux.isLinuxPeer)
        XCTAssertEqual(linux.peerBadgeLabel, "Linux")
        XCTAssertEqual(linux.deviceIcon, "server.rack")
        XCTAssertFalse(linux.supportsLocalCastHost)
        XCTAssertFalse(linux.supportsFileShare)

        let mac = DiscoveredDevice(
            name: "Mac Studio",
            hostname: "mac-studio.local",
            ipAddress: "192.168.1.52",
            services: [.screenSharing, .localCast, .tidalDrift],
            isTidalDriftPeer: true,
            peerModelName: "Mac Studio",
            peerMacOSVersion: "15.4"
        )
        XCTAssertFalse(mac.isLinuxPeer)
        XCTAssertEqual(mac.peerBadgeLabel, "TD")
        XCTAssertEqual(mac.deviceIcon, "macstudio")
        XCTAssertTrue(mac.supportsLocalCastHost)
        XCTAssertTrue(mac.supportsFileShare)
    }

    func test_deviceUsernameStore_rememberedUsernameReturnsPassiveHint() throws {
        final class FakeKeychain: DeviceUsernameKeychain {
            var storage: [String: (String, String)] = [:]
            func peekCredential(for account: String) -> (username: String, password: String)? { storage[account] }
            func getCredential(for account: String) throws -> (username: String, password: String)? { storage[account] }
            func hasCredential(for account: String) -> Bool { storage[account] != nil }
            func updateCredentialValue(for account: String, username: String, password: String) throws {
                storage[account] = (username, password)
            }
            func deleteCredential(for account: String) throws { storage.removeValue(forKey: account) }
        }

        let keychain = FakeKeychain()
        let pi = DiscoveredDevice(
            name: "pi5",
            hostname: "pi5.local",
            ipAddress: "192.168.1.60",
            peerId: "pi5-stable-id"
        )
        XCTAssertNil(DeviceUsernameStore.rememberedUsername(for: pi, keychain: keychain))

        try DeviceUsernameStore(device: pi, keychain: keychain).save("piuser")
        XCTAssertEqual(DeviceUsernameStore.rememberedUsername(for: pi, keychain: keychain), "piuser")
    }

    @MainActor
    func test_clientSession_requestRestoreAppsClearsIsolatedAppPID() {
        let device = DiscoveredDevice(name: "Studio", hostname: "studio.local", ipAddress: "192.0.2.10")
        let session = ClientSession(device: device)
        session.isolatedAppPID = 4242
        session.requestRestoreApps()
        XCTAssertNil(session.isolatedAppPID)
    }
}
