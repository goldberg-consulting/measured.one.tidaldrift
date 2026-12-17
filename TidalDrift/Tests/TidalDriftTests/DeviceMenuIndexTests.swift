import XCTest
@testable import TidalDrift

final class DeviceMenuIndexTests: XCTestCase {
    private let studio = DiscoveredDevice(name: "North Studio", hostname: "north.local",
                                           ipAddress: "192.0.2.8", services: [.localCast, .ssh])
    private let laptop = DiscoveredDevice(name: "Air", hostname: "air.local",
                                           ipAddress: "192.0.2.9", services: [.screenSharing])

    func testSearchMatchesServicesHostAndAddress() {
        let menu = DeviceMenuIndex()
        let devices = [laptop, studio]
        for term in ["NORTH ssh", "Metal", "192.0.2.8", "north.local Cast"] {
            XCTAssertEqual(menu.devices(devices, matching: term).map(\.id), [studio.id])
        }
        XCTAssertEqual(menu.devices(devices, matching: "vnc").map(\.id), [laptop.id])
        XCTAssertTrue(menu.devices(devices, matching: "north vnc").isEmpty)
    }

    func testPinSurvivesRediscoveryWithoutMovingToAnotherDeviceAtSameIP() {
        var menu = DeviceMenuIndex(data: Data("invalid".utf8))
        menu.toggle(studio)
        var reopened = DeviceMenuIndex(data: menu.data)
        let moved = DiscoveredDevice(name: "Renamed", hostname: "NORTH.local", ipAddress: "192.0.2.22")
        let reused = DiscoveredDevice(name: "Different", hostname: "south.local", ipAddress: studio.ipAddress)
        let sequence = [laptop, reused, moved]
        XCTAssertEqual(reopened.devices(sequence, matching: "").map(\.id), [moved.id, laptop.id, reused.id])
        reopened.toggle(moved)
        XCTAssertEqual(reopened.devices(sequence, matching: "").map(\.id), sequence.map(\.id))
    }
}
