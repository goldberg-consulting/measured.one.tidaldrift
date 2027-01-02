import Network
import XCTest
@testable import TidalDrift

final class LANDiscoveryTests: XCTestCase {
    let wifi = NetworkUtils.Adapter(name: "en0", endpoint: .init(address: "192.168.4.2", kind: .wifi), mask: "255.255.254.0")
    let ethernet = NetworkUtils.Adapter(name: "en3", endpoint: .init(address: "10.1.0.2", kind: .ethernet), mask: "255.255.255.0")
    let vpn = NetworkUtils.Adapter(name: "utun4", endpoint: .init(address: "10.10.0.1", kind: .other), mask: "255.255.0.0")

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
