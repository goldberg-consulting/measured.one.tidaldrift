import XCTest
@testable import TidalDrift

final class NetworkCheckRoutesTests: XCTestCase {
    private let lan = NetworkCheckLink(interface: "en0", kind: .wifi, address: "192.168.1.20", mask: "255.255.255.0")

    private let normal = """
    Routing tables

    Internet:
    Destination        Gateway            Flags               Netif Expire
    default            192.168.1.1        UGScg                 en0
    127                127.0.0.1          UCS                   lo0
    127.0.0.1          127.0.0.1          UH                    lo0
    169.254            link#11            UCS                   en0      !
    192.168.1          link#11            UCS                   en0      !
    192.168.1.1/32     link#11            UCS                   en0      !
    192.168.1.1        2:3:4:5:6:7        UHLWIir               en0   1190
    192.168.1.20/32    link#11            UCS                   en0      !
    224.0.0/4          link#11            UmCS                  en0      !
    """

    private func inspect(_ table: String, routers: [String: String] = [:], tunnels: [String] = []) -> NetworkCheckInspection {
        .build(links: [lan], tunnels: tunnels, routers: routers, table: NetworkCheckRouteTable(netstat: table))
    }

    func testParsesAbbreviatedDestinations() {
        XCTAssertEqual(NetworkCheckRouteTable.destination("default")?.prefix, 0)
        XCTAssertEqual(NetworkCheckRouteTable.destination("192.168.1")?.prefix, 24)
        XCTAssertEqual(NetworkCheckRouteTable.destination("10.112/29")?.prefix, 29)
        XCTAssertEqual(NetworkCheckRouteTable.destination("128.0/1")?.network, 0x8000_0000)
        XCTAssertEqual(NetworkCheckRouteTable.destination("10.0.0.7")?.prefix, 32)
        XCTAssertNil(NetworkCheckRouteTable.destination("Destination"))
        XCTAssertNil(NetworkCheckRouteTable.destination("10/40"))
    }

    func testOrdinaryLAN() throws {
        let result = inspect(normal)
        let link = try XCTUnwrap(result.links.first)
        XCTAssertEqual(link.gateway, "192.168.1.1")
        XCTAssertTrue(link.gatewayResolved)
        XCTAssertEqual(link.subnetRoute, .direct)
        XCTAssertEqual(link.subnet, "192.168.1.0/24")
        XCTAssertFalse(result.tunnelCarriesDefaultRoute)
    }

    func testSplitTunnelLeavesLANDirect() {
        let result = inspect(normal + "\n10.20/16 10.8.0.1 UGSc utun3\n0/1 10.8.0.1 UGScg utun3\n128.0/1 10.8.0.1 UGSc utun3",
                             tunnels: ["utun3"])
        XCTAssertEqual(result.links.first?.subnetRoute, .direct)
        XCTAssertTrue(result.tunnelCarriesDefaultRoute)
    }

    func testFullTunnelCapturingSubnet() throws {
        let table = """
        default            link#20            UCSg                utun4
        default            192.168.1.1        UGScIg                en0
        192.168.1          link#20            UCS                 utun4
        192.168.1          link#11            UCSI                  en0
        """
        let link = try XCTUnwrap(inspect(table).links.first)
        XCTAssertEqual(link.gateway, "192.168.1.1")
        XCTAssertFalse(link.gatewayResolved)
        XCTAssertEqual(link.subnetRoute, .tunnel("utun4"))
    }

    func testGatewayHostRouteDoesNotHideCapturedSubnet() {
        let table = """
        default            link#20            UCSg                utun4
        192.168.1.1        link#11            UHS                   en0
        """
        let link = inspect(table, routers: ["en0": "192.168.1.1"]).links.first
        XCTAssertEqual(link?.gateway, "192.168.1.1")
        XCTAssertEqual(link?.tunnelInterface, "utun4")
    }

    func testNonUtunTunnelsComeFromRouteTable() {
        let table = normal + "\n10.20/16 10.8.0.1 UGSc ipsec0\n172.16/12 link#30 UCS ppp0\n172.16.0.1 link#30 UHS ppp0"
        let result = inspect(table, tunnels: ["utun3"])
        XCTAssertEqual(result.tunnelInterfaces, ["ipsec0", "ppp0", "utun3"])
        XCTAssertFalse(result.tunnelCarriesDefaultRoute)
        XCTAssertEqual(NetworkCheckStatus.evaluate(NetworkCheckInput(inspection: inspect(table))),
                       [.gatewayNotFound(vpnActive: true)])
    }

    func testMissingGatewayAndEmptyTable() {
        let link = inspect("", routers: ["en0": "10.9.9.9"]).links.first
        XCTAssertNil(link?.gateway)
        XCTAssertEqual(link?.subnetRoute, .unknown)
        XCTAssertEqual(NetworkCheckLink.subnetRoute(address: "10.0.0.1", mask: "255.255.255.255", gateway: nil,
                                                    interface: "en0", table: .init(netstat: normal)), .unknown)
    }

    func testLiveInspectionOnlyReportsPhysicalLinks() {
        let result = NetworkCheckInspection.read(knownGateways: [:])
        XCTAssertTrue(result.links.allSatisfy { $0.interface.hasPrefix("en") && $0.kind != .other })
    }

    // MARK: UDP errors

    func testUDPErrorsKeepLatestNotableFailure() {
        let errors = NetworkCheckUDPErrors()
        errors.record(EAGAIN)
        errors.record(EMSGSIZE)
        XCTAssertNil(errors.last)
        errors.record(ENETUNREACH)
        let date = Date(timeIntervalSince1970: 100)
        errors.record(EHOSTUNREACH, at: date)
        XCTAssertEqual(errors.last, NetworkCheckUDPError(code: EHOSTUNREACH, date: date, count: 2))
        XCTAssertNotNil(errors.last?.hint)
    }

    func testCapturePreservesErrno() {
        for code in [EAGAIN, EWOULDBLOCK, ENOBUFS, EMSGSIZE, EINTR, EHOSTUNREACH] {
            errno = code
            NetworkCheckUDPErrors.capture()
            XCTAssertEqual(errno, code)
        }
        XCTAssertFalse(NetworkCheckUDPErrors.isNotable(EWOULDBLOCK))
        XCTAssertFalse(NetworkCheckUDPErrors.isNotable(ENOBUFS))
        XCTAssertTrue(NetworkCheckUDPErrors.isNotable(EADDRINUSE))
    }

    func testFailedSocketSendIsRecorded() throws {
        let socket = try BSDUDPSocket.bind(sourceIPv4: "127.0.0.1", port: 0)
        defer { socket.close() }
        let before = NetworkCheckUDPErrors.shared.last?.count ?? 0
        // An unconnected socket has no destination.
        XCTAssertFalse(socket.sendSingle(Data([1, 2, 3])))
        let afterSingle = NetworkCheckUDPErrors.shared.last?.count ?? 0
        XCTAssertGreaterThan(afterSingle, before)
        XCTAssertEqual(socket.sendBatch([Data([1, 2, 3])][...]), 0)
        XCTAssertGreaterThan(NetworkCheckUDPErrors.shared.last?.count ?? 0, afterSingle)
    }

    // MARK: Report

    func testReportListsChecksAndOmitsSecrets() {
        let network = TrustedNetwork(gateway: "192.168.1.1", mac: "02:03:04:05:06:07", mask: "255.255.255.0",
                                     vpn: nil, name: "Private Name")
        var input = NetworkCheckInput(isHosting: true, isAdvertisementRegistered: true)
        input.trustedRoute = MetalRoute(network: network, source: "192.168.1.20", interface: "en0")
        input.inspection = inspect(normal)
        input.hostingError = "Failed password=hunter2hunter2 sessionKey: \"abc def\" token: t0k3n "
            + "smb://alice:pw123@host/share 00112233445566778899aabbccddeeff\nInjected: line"
        let report = NetworkCheckReport(appVersion: "1.0", systemVersion: "15.0", date: Date(timeIntervalSince1970: 0),
                                        input: input, peerBeaconActive: true, permission: .denied,
                                        udpError: .init(code: EHOSTUNREACH, date: Date(timeIntervalSince1970: 0), count: 3))
        let text = report.text
        for expected in ["en0", "192.168.1.20", "gateway 192.168.1.1", "Direct over en0", "LocalCast Bonjour: Registered",
                         "Local Network permission: Not allowed", "errno \(EHOSTUNREACH)", "hosting-error"] {
            XCTAssertTrue(text.contains(expected), expected)
        }
        for secret in ["hunter2", "abc def", "t0k3n", "pw123", "00112233445566778899", "02:03:04:05:06:07", "Private Name",
                       "\nInjected"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
    }

    func testRedactionKeepsOrdinaryMessages() {
        let message = "Set a Metal Streaming password in Security settings before starting authenticated hosting."
        XCTAssertEqual(NetworkCheckReport.clean(message), message)
        let pem = "-----BEGIN " + "PRIVATE KEY-----\nMIIabc\n-----END " + "PRIVATE KEY-----"
        XCTAssertEqual(NetworkCheckReport.clean("x \(pem) y"), "x [redacted] y")
    }
}
