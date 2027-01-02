import XCTest
@testable import TidalDrift

final class GatewayDetectionTests: XCTestCase {
    private let addresses: [String: LocalLink.Subnet] = [
        "en0": .init(address: "192.168.5.20", mask: "255.255.254.0"),
        "utun4": .init(address: "100.64.0.2", mask: "255.255.255.255")
    ]
    private let tunnel = "default 100.64.0.1 UGSc utun4\n"
    private let neighbor = "192.168.4.1 2:3:4:5:6:7 UHLWIir en0 1200"

    func testSystemRouterWorksWithoutPhysicalDefaultButFingerprintMustMatch() throws {
        let table = GatewayDetection.RouteTable(tunnel + neighbor)
        let candidates = GatewayDetection.candidates(
            addresses: addresses, routers: ["en0": ["192.168.4.1"], "utun4": ["100.64.0.1"]], table: table
        )
        let routes = GatewayDetection.routes(
            candidates: candidates, table: table, resolve: { _ in XCTFail("Already resolved") },
            recheck: { XCTFail("No refresh needed"); return table }
        )
        let route = try XCTUnwrap(routes.first)
        XCTAssertEqual(routes.map(\.interface), ["en0"])
        XCTAssertEqual(route.network.gateway, "192.168.4.1")
        XCTAssertEqual(route.network.mac, "02:03:04:05:06:07")
        XCTAssertEqual(route.network.mask, "255.255.254.0")
        let inventory = NetworkInventory(home: routes)
        XCTAssertNotNil(inventory.select([route.network]))
        for mismatch in [
            TrustedNetwork(gateway: "192.168.4.2", mac: route.network.mac, mask: route.network.mask),
            TrustedNetwork(gateway: route.network.gateway, mac: "02:03:04:05:06:08", mask: route.network.mask),
            TrustedNetwork(gateway: route.network.gateway, mac: route.network.mac, mask: "255.255.255.0")
        ] {
            XCTAssertNil(inventory.select([mismatch]))
        }
    }

    func testUsesScopedDefaultIfSystemRouterIsInvalid() {
        let table = GatewayDetection.RouteTable(tunnel + "default 192.168.4.1 UGSc en0\n" + neighbor)
        let candidates = GatewayDetection.candidates(
            addresses: addresses, routers: ["en0": ["192.168.7.1", "192.168.5.20"]], table: table
        )
        XCTAssertEqual(candidates.map(\.gateway), ["192.168.4.1"])
    }

    func testMissingMACProbesOnceAndRechecksOnlyMatchingInterface() {
        let wrongInterface = neighbor.replacingOccurrences(of: "en0", with: "en1")
        let table = GatewayDetection.RouteTable(tunnel + wrongInterface)
        let candidates = GatewayDetection.candidates(addresses: addresses, routers: ["en0": ["192.168.4.1"]], table: table)
        for shouldResolve in [true, false] {
            var probes: [[String]] = []
            var reads = 0
            let routes = GatewayDetection.routes(candidates: candidates, table: table) {
                probes.append($0.probeArguments)
            } recheck: {
                reads += 1
                return GatewayDetection.RouteTable(self.tunnel + (shouldResolve ? self.neighbor : wrongInterface))
            }
            XCTAssertEqual(probes, [["-n", "-c", "1", "-W", "350", "-t", "1", "-b", "en0", "-S", "192.168.5.20", "192.168.4.1"]])
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(routes.count, shouldResolve ? 1 : 0)
        }
    }
}
