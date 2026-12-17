import XCTest
import Network
@testable import TidalDrift

final class LocalLinkTests: XCTestCase {
    func testPhysicalSubnetUsesActualMaskAndFailsClosed() {
        let link = LocalLink.Subnet(address: "192.168.1.140", mask: "255.255.255.128")
        XCTAssertTrue(link.contains("192.168.1.144"))
        XCTAssertFalse(link.contains("192.168.1.20"))
        XCTAssertFalse(link.contains("host.local"))
        XCTAssertFalse(LocalLink.Subnet(address: "10.1.1.1", mask: "0.0.0.0").contains("10.3.4.5"))
    }

    func testListenerAndViewerRestrictions() {
        for params in [NWParameters.udp, NWParameters.tcp] {
            LocalLink.restrict(params, listener: true, routed: false)
            XCTAssertTrue(params.acceptLocalOnly)
            XCTAssertTrue(params.prohibitedInterfaceTypes?.contains(.other) == true)
            XCTAssertFalse(params.includePeerToPeer)
        }
        let viewer = NWParameters.udp
        LocalLink.restrict(viewer, routed: false)
        XCTAssertTrue(viewer.prohibitedInterfaceTypes?.contains(.other) == true)
    }
}
