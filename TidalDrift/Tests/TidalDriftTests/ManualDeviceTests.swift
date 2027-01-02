import XCTest
@testable import TidalDrift

@MainActor
final class ManualDeviceTests: XCTestCase {
    private let address = "192.0.2.81"

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "ManualDeviceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testSavedDeviceSurvivesCleanupBothRescansAndRelaunch() async throws {
        let defaults = try isolatedDefaults()
        let discovery = NetworkDiscoveryService(defaults: defaults)
        discovery.addManualDevice(name: "Studio", ipAddress: address, port: 5912, services: [.screenSharing, .localCast, .ssh])
        let old = try XCTUnwrap(discovery.discoveredDevices.first)
        XCTAssertTrue(old.isManualDevice)
        XCTAssertFalse(old.isOnline, "Saving an IP is not evidence the host is online")
        XCTAssertFalse(old.isStale)
        XCTAssertFalse(old.isTrusted)
        XCTAssertNil(old.localCastAuthRequired)
        XCTAssertEqual(old.identityKey, "manual:ip-\(address)")
        discovery.clearStaleDevices()
        discovery.refreshScan()
        discovery.clearAllAndRescan()
        discovery.stopBrowsing() // Invalidate delayed starts; this test never touches the network.
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(discovery.discoveredDevices, [old])
        let relaunched = NetworkDiscoveryService(defaults: defaults)
        let saved = try XCTUnwrap(relaunched.discoveredDevices.first)
        XCTAssertEqual(saved.id, old.id)
        XCTAssertEqual(saved.name, "Studio")
        XCTAssertEqual(saved.services, [.screenSharing, .localCast, .ssh])
        XCTAssertEqual(saved.port, 5912)
        relaunched.removeDevice(ipAddress: address, manualID: saved.id)
        XCTAssertTrue(relaunched.discoveredDevices.isEmpty)
        XCTAssertTrue(NetworkDiscoveryService(defaults: defaults).discoveredDevices.isEmpty)
    }

    func testLegacyManualRecordMigratesOnceEvenIfExpired() throws {
        let defaults = try isolatedDefaults()
        let old = DiscoveredDevice(name: "Cabin", hostname: address, ipAddress: address, services: [.screenSharing],
                                   lastSeen: .distantPast, savedCredentialRef: "ip-\(address)", port: 5911)
        let neighbor = DiscoveredDevice(name: "Other", hostname: "other.local", ipAddress: address, peerId: "existing")
        defaults.set(try JSONEncoder().encode([neighbor, old]), forKey: "com.tidaldrift.savedDevices")
        let discovery = NetworkDiscoveryService(defaults: defaults)
        let migrated = try XCTUnwrap(discovery.discoveredDevices.first(where: \.isManualDevice))
        XCTAssertEqual(migrated.id, old.id)
        XCTAssertEqual(migrated.identityKey, old.identityKey)
        XCTAssertEqual(migrated.port, old.port)
        XCTAssertNil(migrated.peerId)
        discovery.removeDevice(ipAddress: address, manualID: old.id)
        let remaining = NetworkDiscoveryService(defaults: defaults).discoveredDevices
        XCTAssertEqual(remaining, [neighbor], "Remove must not delete a different identity at the same IP")
    }

    func testResaveKeepsIdentityAndDoesNotResurrectDeletedRows() throws {
        let defaults = try isolatedDefaults()
        let discovery = NetworkDiscoveryService(defaults: defaults)
        discovery.addManualDevice(name: "One", ipAddress: address)
        let first = try XCTUnwrap(discovery.discoveredDevices.first)
        discovery.addManualDevice(name: "Two", ipAddress: address, services: [.localCast])
        XCTAssertEqual(discovery.discoveredDevices, [first])
        XCTAssertEqual(discovery.discoveredDevices.first?.services, [.localCast])
        discovery.removeDevice(ipAddress: address)
        discovery.addManualDevice(name: "Three", ipAddress: address, services: [.fileSharing])
        discovery.removeDevice(ipAddress: address, manualID: first.id)
        discovery.recordConnection(to: first, address: address)
        XCTAssertEqual(discovery.discoveredDevices.first?.name, "Three")
        XCTAssertFalse(try XCTUnwrap(discovery.discoveredDevices.first).isOnline)
    }

    func testStatusChecksRespectSSHPreferenceAndNeverTreatUDPAsTCP() {
        let entry = ManualDevice(id: UUID(), name: "Studio", address: address, port: 5911,
                                 services: [.localCast, .screenSharing, .ssh, .fileSharing])
        XCTAssertEqual(entry.statusPorts(sshEnabled: false), [5911, 445])
        XCTAssertEqual(entry.statusPorts(sshEnabled: true), [5911, 445, 22])
        let cast = ManualDevice(id: UUID(), name: "Studio", address: address, port: 5904, services: [.localCast])
        XCTAssertEqual(cast.statusPorts(sshEnabled: true), [5900])
        XCTAssertFalse(cast.device.isTrusted)
    }

    func testInvalidEntriesAreNotPersisted() throws {
        let defaults = try isolatedDefaults()
        let discovery = NetworkDiscoveryService(defaults: defaults)
        discovery.addManualDevice(name: "Invalid", ipAddress: "example.com")
        discovery.addManualDevice(name: "Invalid", ipAddress: address, port: -1)
        discovery.addManualDevice(name: "Invalid", ipAddress: address, services: [])
        discovery.addManualDevice(name: "Invalid", ipAddress: address, services: [.tidalDrift])
        XCTAssertTrue(NetworkDiscoveryService(defaults: defaults).discoveredDevices.isEmpty)
    }
}
