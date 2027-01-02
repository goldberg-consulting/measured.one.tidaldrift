import XCTest

final class RoutePolicyTests: XCTestCase {
    func testPeerBeaconIdentitySurvivesMergingWithStreamingRecords() throws {
        let beacon = Discovery.Record(name: "Studio", address: "192.168.1.5", type: "_tidaldrift._tcp",
                                      ready: false, peerId: " Peer-Studio ")
        let stream = Discovery.Record(name: "Studio Stream", address: "192.168.1.5", type: "_tidaldrift-cast._udp",
                                      ready: true)
        let mac = try XCTUnwrap(Discovery.computers([stream, beacon]).first)
        XCTAssertEqual(mac.peerId, "peer-studio")
        XCTAssertTrue(mac.ready)
        XCTAssertNil(Discovery.computers([stream]).first?.peerId)
    }
}
