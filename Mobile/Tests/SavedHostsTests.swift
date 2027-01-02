import XCTest
import Foundation

final class SavedHostsTests: XCTestCase {
    private func testDefaults() throws -> UserDefaults {
        let suite = "TidalDriftMobile.SavedHostsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testOldRecentsStillLoadAndKeepStoredModeValues() throws {
        let defaults = try testDefaults()
        defaults.set(Data("""
            [{"name":"Office","address":"192.168.1.10","mode":"metal"},
             {"name":"Legacy","address":"192.168.1.11"}]
            """.utf8), forKey: "recentMetalHosts.v1")
        let hosts = SavedHosts.load(defaults: defaults)
        XCTAssertEqual(hosts.map(\.address), ["192.168.1.10", "192.168.1.11"])
        XCTAssertEqual(hosts.first?.mode, .metal)
        XCTAssertNil(hosts.last?.mode)
        XCTAssertEqual(ConnectionMode.metal.rawValue, "metal")
        XCTAssertEqual(ConnectionMode.screenSharing.rawValue, "screenSharing")
        XCTAssertEqual(SavedHosts.load(defaults: defaults, legacyLast: "192.168.1.12").count, 3)
    }

    func testRememberedModeAndPortWinOverBonjourAndFallbackIsExplicit() {
        let address = "192.168.1.10"
        let saved = SavedHost(name: "Desk", address: address, mode: .screenSharing, port: 5902)
        let mac = Discovery.Mac(name: "Desk", address: address, ready: true, screenSharingReady: true)
        let target = ConnectionTarget(mac, recents: [saved])
        XCTAssertEqual(target.screenSharingPort, 5902)
        XCTAssertEqual(target.directLogin { $0 }, .screenSharing)
        XCTAssertNil(target.directLogin { $0 == .metal ? true : nil })
        XCTAssertEqual(target.directLogin(mode: .metal) { $0 }, .metal)

        let legacy = ConnectionTarget(mac, recents: [])
        XCTAssertEqual(legacy.directLogin { $0 == .screenSharing ? $0 : nil }, .screenSharing)
    }

    func testMovedPeerIsOneCardAndNeverReadsLoginForDirectUse() throws {
        let defaults = try testDefaults()
        let old = "192.168.1.10"
        let new = "192.168.1.12"
        SavedHosts.record(name: "Desk", address: old, mode: .screenSharing, port: 5901, peerId: "desk", defaults: defaults)
        let discovered = Discovery.Mac(name: "Office", address: new, allAddresses: [old], peerId: "desk")
        let recents = SavedHosts.load(defaults: defaults)
        let cards = SavedHosts.cards(discovered: [discovered], recents: recents) { _ in true }
        XCTAssertEqual(cards.map(\.address), [new])
        let target = ConnectionTarget(try XCTUnwrap(cards.first), recents: recents)
        XCTAssertEqual(target.access, .confirmMove(from: old))
        for mode in ConnectionMode.allCases {
            XCTAssertNil(target.directLogin(mode: mode) { _ in XCTFail("Unexpected Keychain lookup"); return true })
        }
        XCTAssertEqual(target.moveSource(mode: .screenSharing, port: 5901, destinationOccupied: false), old)
        XCTAssertNil(target.moveSource(mode: .screenSharing, port: 5900, destinationOccupied: false))
        XCTAssertNil(target.moveSource(mode: .metal, port: 5904, destinationOccupied: true))

        SavedHosts.edit(target, defaults: defaults) { $0.nickname = "Work"; $0.pinned = true }
        let edited = SavedHosts.load(defaults: defaults)
        XCTAssertEqual(edited.map(\.address), [old])
        XCTAssertEqual(ConnectionTarget(discovered, recents: edited).access, .confirmMove(from: old))
        SavedHosts.record(name: "Office", address: new, peerId: "desk", defaults: defaults)
        let migrated = SavedHosts.load(defaults: defaults)
        XCTAssertEqual(migrated.map(\.address), [new])
        XCTAssertEqual(migrated.first?.nickname, "Work")
        XCTAssertEqual(migrated.first?.pinned, true)
        XCTAssertEqual(migrated.first?.port, 5901)
        XCTAssertEqual(ConnectionTarget(discovered, recents: migrated).access, .currentAddress)
    }

    func testDifferentPeerAtSameAddressCannotInheritLoginOrNickname() {
        let saved = SavedHost(name: "Desk", address: "192.168.1.10", peerId: "desk", nickname: "Work")
        let other = Discovery.Mac(name: "Other", address: saved.address, peerId: "other")
        let target = ConnectionTarget(other, recents: [saved])
        XCTAssertEqual(target.access, .manualOnly)
        XCTAssertNil(target.directLogin { _ in XCTFail("Unexpected Keychain lookup"); return true })
        XCTAssertEqual(target.name, "Other")
    }

    func testPinsDoNotConsumeHistoryAndDesktopNameIsSearchable() throws {
        let defaults = try testDefaults()
        let address = "192.168.1.10"
        SavedHosts.record(name: "Mac", address: address, mode: .screenSharing, serverName: " Studio \n", defaults: defaults)
        let recent = SavedHosts.load(defaults: defaults)
        XCTAssertEqual(recent.first?.name, "Studio")
        let mac = Discovery.Mac(name: "Studio", address: address)
        SavedHosts.edit(ConnectionTarget(mac, recents: recent), defaults: defaults) {
            $0.nickname = "Sound booth"
            $0.pinned = true
        }
        for value in 11...17 {
            SavedHosts.record(name: "Mac", address: "192.168.1.\(value)", defaults: defaults)
        }
        let hosts = SavedHosts.load(defaults: defaults)
        XCTAssertEqual(hosts.count, 6)
        let cards = SavedHosts.cards(discovered: [], recents: hosts) { _ in true }
        XCTAssertEqual(cards.first?.address, address)
        XCTAssertTrue(try XCTUnwrap(cards.first).matches("booth"))
        SavedHosts.edit(ConnectionTarget(mac, recents: hosts), defaults: defaults) { $0.pinned = false }
        XCTAssertEqual(SavedHosts.load(defaults: defaults).count, 5)
    }
}
