import XCTest
import Foundation

final class SavedHostsTests: XCTestCase {
    func testOldRecentsStillLoadAndKeepStoredModeValues() throws {
        let suite = "TidalDriftMobile.SavedHostsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(Data("""
            [{"name":"Office","address":"192.168.1.10","mode":"metal"},
             {"name":"Legacy","address":"192.168.1.11"}]
            """.utf8), forKey: "recentMetalHosts.v1")
        let hosts = SavedHosts.load(defaults: defaults)
        XCTAssertEqual(hosts.map(\.address), ["192.168.1.10", "192.168.1.11"])
        XCTAssertEqual(hosts.first?.mode, .metal)
        XCTAssertNil(hosts.last?.mode)
    }
}
