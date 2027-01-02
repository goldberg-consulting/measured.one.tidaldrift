import Network
import XCTest
@testable import TidalDrift

final class LANDiscoveryTests: XCTestCase {
    let wifi = NetworkUtils.Adapter(name: "en0", endpoint: .init(address: "192.168.4.2", kind: .wifi), mask: "255.255.254.0")
    let ethernet = NetworkUtils.Adapter(name: "en3", endpoint: .init(address: "10.1.0.2", kind: .ethernet), mask: "255.255.255.0")
    let vpn = NetworkUtils.Adapter(name: "utun4", endpoint: .init(address: "10.10.0.1", kind: .other), mask: "255.255.0.0")

    func testPeerAndSSHBrowserPreferencesAreIndependent() throws {
        let peer = try XCTUnwrap(NetworkDiscoveryService.tcpServices["_tidaldrift._tcp"])
        let ssh = try XCTUnwrap(NetworkDiscoveryService.tcpServices["_ssh._tcp"])
        XCTAssertEqual(peer, .tidalDrift)
        XCTAssertEqual(ssh, .ssh)
        for peers in [false, true] {
            for remoteLogin in [false, true] {
                let settings = AppSettings(peerDiscoveryEnabled: peers, sshDiscoveryEnabled: remoteLogin)
                XCTAssertEqual(NetworkDiscoveryService.discoveryEnabled(for: peer, settings: settings), peers)
                XCTAssertEqual(NetworkDiscoveryService.discoveryEnabled(for: ssh, settings: settings), remoteLogin)
                XCTAssertTrue(NetworkDiscoveryService.discoveryEnabled(for: .tidalDrop, settings: settings))
                XCTAssertTrue(NetworkDiscoveryService.discoveryEnabled(for: .localCast, settings: settings))
            }
        }
    }

    @MainActor
    func testDisablingPeerDiscoveryClearsCachedBadgesWithoutChangingIdentityOrManualDevices() throws {
        let suite = "LANDiscoveryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = DiscoveredDevice(name: "Studio", hostname: "studio.local", ipAddress: "192.0.2.10",
                                    services: [.tidalDrift, .localCast, .ssh], isTidalDriftPeer: true, peerId: "studio")
        let beacon = DiscoveredDevice(name: "Mini", hostname: "mini.local", ipAddress: "192.0.2.11", services: [.tidalDrift])
        defaults.set(try JSONEncoder().encode([peer, beacon]), forKey: "com.tidaldrift.savedDevices")
        let discovery = NetworkDiscoveryService(defaults: defaults)
        discovery.addManualDevice(name: "Saved", ipAddress: "192.0.2.12", services: [.ssh])
        discovery.applySettings(AppSettings(peerDiscoveryEnabled: false))
        let remaining = try XCTUnwrap(discovery.discoveredDevices.first { $0.id == peer.id })
        XCTAssertEqual(remaining.services, [.localCast, .ssh])
        XCTAssertEqual(remaining.identityKey, peer.identityKey)
        XCTAssertFalse(remaining.isTidalDriftPeer)
        XCTAssertFalse(discovery.discoveredDevices.contains(beacon))
        discovery.applySettings(AppSettings(peerDiscoveryEnabled: true, sshDiscoveryEnabled: false))
        let restored = NetworkDiscoveryService(defaults: defaults).discoveredDevices
        XCTAssertEqual(restored.first { $0.id == peer.id }?.services, [.localCast])
        XCTAssertEqual(restored.first(where: \.isManualDevice)?.services, [.ssh])
    }

    func testReenablingPeerBrowserDoesNotDropFirstResultOrResetOtherCooldowns() {
        var lookups = NetworkDiscoveryService.Lookups()
        XCTAssertTrue(lookups.allow("_tidaldrift._tcp|Studio"))
        XCTAssertTrue(lookups.allow("_ssh._tcp|Studio"))
        lookups.forgetService("_tidaldrift._tcp")
        XCTAssertTrue(lookups.allow("_tidaldrift._tcp|Studio"))
        XCTAssertFalse(lookups.allow("_ssh._tcp|Studio"))
    }

    func testOnlyLANChangesTriggerReset() {
        var changes = NetworkDiscoveryService.LANChanges()
        XCTAssertFalse(changes.update([wifi]))
        XCTAssertFalse(changes.update([wifi, vpn]))
        XCTAssertTrue(changes.update([ethernet, wifi, vpn]))
        XCTAssertFalse(changes.update([ethernet, wifi]))
        XCTAssertTrue(changes.update([.init(name: "en1", endpoint: wifi.endpoint, mask: wifi.mask)]))
        XCTAssertTrue(changes.update([vpn]))
        XCTAssertFalse(changes.update([]))
        XCTAssertTrue(changes.update([wifi]))
    }

    func testRemovalWaitsForLastInterfaceAndInvalidatesInflightLookup() throws {
        func event(_ action: String, _ index: Int) throws -> BonjourParsing.BrowseEvent {
            try XCTUnwrap(.init("12:34:56.789  \(action)  2   \(index) local. _tidaldrift-cast._udp.   Add Studio",
                                type: "_tidaldrift-cast._udp."))
        }
        var lookups = NetworkDiscoveryService.Lookups()
        let add = try event("Add", 1)
        XCTAssertEqual(add.name, "Add Studio")
        guard case .resolve(let token) = lookups.localCast(add) else { return XCTFail("First add did not resolve") }
        XCTAssertEqual(try lookups.localCast(event("Add", 2)), .ignore)
        XCTAssertEqual(try lookups.localCast(event("Rmv", 1)), .ignore)
        XCTAssertEqual(lookups.liveLocalCastNames, ["Add Studio"])
        XCTAssertTrue(lookups.current(token, for: add.name))
        XCTAssertEqual(try lookups.localCast(event("Rmv", 2)), .withdraw)
        XCTAssertTrue(lookups.liveLocalCastNames.isEmpty)
        guard case .resolve(let fresh) = lookups.localCast(add) else { return XCTFail("Re-add dropped by cooldown") }
        XCTAssertFalse(lookups.current(token, for: add.name))
        XCTAssertTrue(lookups.allow("ssh|Studio"))
        XCTAssertEqual(lookups.endLocalCastBrowse(), ["Add Studio"])
        XCTAssertFalse(lookups.current(fresh, for: add.name))
        guard case .resolve = lookups.localCast(add) else { return XCTFail("Helper restart inherited cooldown") }
        XCTAssertFalse(lookups.allow("ssh|Studio"))
        lookups = .init()
        XCTAssertTrue(lookups.allow("ssh|Studio"))
        guard case .resolve = lookups.localCast(add) else { return XCTFail("New LAN inherited cooldown") }
    }

    func testPrefersSameSubnetAcrossRealNetmaskAndIgnoresTunnel() {
        let candidates = ["10.10.0.20", "192.168.6.4", "192.168.5.4"]
        XCTAssertEqual(NetworkUtils.preferredAddress(candidates, on: [vpn, wifi]), "192.168.5.4")
        XCTAssertEqual(NetworkUtils.preferredAddress(candidates, on: []), candidates.first)
        XCTAssertNil(NetworkUtils.preferredAddress(["::1", "127.0.0.1", "192.168.5.4\0evil"], on: [wifi]))
    }

    func testProbeBindsLANSourceAndScanFailsClosedOnPathLoss() throws {
        let parameters = try XCTUnwrap(NetworkUtils.probeParameters(for: "192.168.5.1", on: [vpn, ethernet, wifi]))
        XCTAssertEqual(parameters.requiredLocalEndpoint, .hostPort(host: "192.168.4.2", port: .any))
        XCTAssertTrue(parameters.prohibitedInterfaceTypes?.contains(.other) == true)
        XCTAssertFalse(parameters.includePeerToPeer)
        XCTAssertNil(NetworkUtils.probeParameters(for: "10.10.0.20", lanOnly: true, on: [vpn, wifi]))
        XCTAssertNil(NetworkUtils.probeParameters(for: "192.168.5.1", lanOnly: true, on: []))
        XCTAssertNil(NetworkUtils.probeParameters(for: "10.10.0.20", on: [vpn, wifi])?.requiredLocalEndpoint)
    }

    func testBeaconNeverFallsBackToTunnelOrUnknownMedia() {
        let unknown = NetworkUtils.Adapter(name: "en7", endpoint: vpn.endpoint, mask: vpn.mask)
        let virtual = NetworkUtils.Adapter(name: "bridge0", endpoint: ethernet.endpoint, mask: ethernet.mask)
        XCTAssertTrue(TidalDriftPeerService.beaconArguments(for: [vpn, unknown, virtual]).isEmpty)
        let args = TidalDriftPeerService.beaconArguments(for: [ethernet, wifi])
        XCTAssertEqual(args, TidalDriftPeerService.beaconArguments(for: [vpn, ethernet, wifi]))
        XCTAssertEqual(args["en0"], ["ip=192.168.4.2", "addrs=192.168.4.2|wifi,10.1.0.2|ethernet"])
        XCTAssertEqual(args["en3"]?.first, "ip=10.1.0.2")
    }

    func testLANRegistrationPreservesLocalCastTXT() {
        let spec = LocalCastService.AdvertisementSpec(displayName: "Studio", port: 5904, appVersion: "1", codec: .hevc,
                                                      fps: 60, ip: wifi.endpoint.address, authEnabled: true)
        let original = LocalCastService.advertisementArguments(for: spec)
        XCTAssertEqual(original.first, "-R")
        XCTAssertEqual(LocalCastService.advertisementArguments(for: spec, lanInterface: wifi.name), ["-i", "en0"] + original)
    }
}
