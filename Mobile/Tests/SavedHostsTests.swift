import XCTest
import Foundation

final class SavedHostsTests: XCTestCase {
    private func testDefaults() throws -> UserDefaults {
        let suite = "TidalDriftMobile.SavedHostsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    /// Stands in for Keychain: which endpoints hold a login at each address.
    private var keychain: [String: Set<LoginEndpoint>] = [:]

    /// Mirrors a live connection: ownership is planned first, then applied and recorded.
    @discardableResult
    private func connect(
        _ mac: Discovery.Mac, mode: ConnectionMode = .metal, port: UInt16? = nil,
        remember: Bool = false, defaults: UserDefaults
    ) -> [SavedHost] {
        let recents = SavedHosts.load(defaults: defaults)
        let endpoint = LoginEndpoint(mode, port: port)
        let update = LoginPeers.update(
            for: ConnectionTarget(mac, recents: recents), mode: mode, port: endpoint.port, recents: recents
        ) { address, _ in self.keychain[address] ?? [] }
        if remember { keychain[mac.address, default: []].insert(endpoint) }
        update.apply(saved: remember, defaults: defaults)
        SavedHosts.record(name: mac.name, address: mac.address, mode: mode, port: endpoint.port,
                          peerId: mac.peerId, defaults: defaults)
        return SavedHosts.load(defaults: defaults)
    }

    private func evictAll(defaults: UserDefaults) -> [SavedHost] {
        for value in 200...204 {
            connect(Discovery.Mac(name: "Mac", address: "192.168.1.\(value)"), defaults: defaults)
        }
        return SavedHosts.load(defaults: defaults)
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

    func testRotatedPeerKeepsMetadataAfterManualLogin() throws {
        let defaults = try testDefaults()
        let address = "192.168.1.30"
        let prior = SavedHost(name: "Studio", address: address, mode: .screenSharing, port: 5907,
                              peerId: "old", nickname: "Work", pinned: true)
        defaults.set(try JSONEncoder().encode([prior]), forKey: "recentMetalHosts.v1")
        let changed = Discovery.Mac(name: "New", address: address, peerId: "new")
        let target = ConnectionTarget(changed, recents: [prior])
        XCTAssertEqual(target.access, .manualOnly)
        XCTAssertNil(target.directLogin { _ in XCTFail("Unexpected automatic login"); return true })
        keychain[address] = [LoginEndpoint(.metal), LoginEndpoint(.screenSharing, port: 5907),
                             LoginEndpoint(.screenSharing, port: 5900)]
        let hosts = connect(changed, defaults: defaults)
        XCTAssertEqual(hosts.count, 1)
        XCTAssertEqual(hosts.first?.peerId, "new")
        XCTAssertEqual(hosts.first?.nickname, "Work")
        XCTAssertEqual(hosts.first?.pinned, true)
        XCTAssertEqual(hosts.first?.port, 5907)

        // The live session updated the card, not the old Keychain login.
        let next = ConnectionTarget(changed, recents: hosts)
        XCTAssertNil(next.directLogin(defaults: defaults) { _ in XCTFail("Reused old login"); return true })
        XCTAssertNil(next.directLogin(mode: .screenSharing, defaults: defaults) { _ in
            XCTFail("Fallback reused the old login")
            return true
        })
        let moved = Discovery.Mac(name: "New", address: "192.168.1.31", peerId: "new")
        XCTAssertNil(ConnectionTarget(moved, recents: hosts).moveSource(
            mode: .metal, port: 5904, destinationOccupied: false, defaults: defaults
        ))
        connect(changed, remember: true, defaults: defaults)
        XCTAssertEqual(next.directLogin(defaults: defaults) { $0 }, .metal)
        XCTAssertFalse(next.canReuse(mode: .screenSharing, port: 5907, defaults: defaults))
        LoginPeers.noteSaved("new", address: address, mode: .screenSharing, port: 5907, defaults: defaults)
        XCTAssertTrue(next.canReuse(mode: .screenSharing, port: 5907, defaults: defaults))
        XCTAssertFalse(next.canReuse(mode: .screenSharing, port: 5900, defaults: defaults))
    }

    func testCredentialMismatchGuardOutlivesRecentCardEviction() throws {
        let defaults = try testDefaults()
        let address = "192.168.1.60"
        keychain[address] = [LoginEndpoint(.screenSharing)]
        connect(Discovery.Mac(name: "Old", address: address, peerId: "old"), remember: true, defaults: defaults)
        for value in 61...65 {
            SavedHosts.record(name: "Mac", address: "192.168.1.\(value)", defaults: defaults)
        }
        let recents = SavedHosts.load(defaults: defaults)
        XCTAssertFalse(recents.contains { $0.address == address })
        let mac = Discovery.Mac(name: "Other", address: address, peerId: "new")
        let target = ConnectionTarget(mac, recents: recents)
        XCTAssertNil(target.directLogin(defaults: defaults) { _ in XCTFail("Reused orphaned login"); return true })
        XCTAssertFalse(target.canReuse(mode: .screenSharing, port: 5900, defaults: defaults))
    }

    func testSwappedAddressesRetainBothRecordsAndHideConflictingMetadata() throws {
        let defaults = try testDefaults()
        let a = SavedHost(name: "Alpha", address: "192.168.1.20", mode: .screenSharing, port: 5902,
                          peerId: "a", nickname: "Studio", pinned: true)
        let b = SavedHost(name: "Beta", address: "192.168.1.21", mode: .metal, port: 5903,
                          peerId: "b", nickname: "Workshop", pinned: true)
        defaults.set(try JSONEncoder().encode([a, b]), forKey: "recentMetalHosts.v1")
        let movedA = Discovery.Mac(name: "Reported", address: b.address, peerId: "a")
        let target = ConnectionTarget(movedA, recents: [a, b])
        XCTAssertEqual(target.access, .manualOnly)
        XCTAssertNil(target.saved)
        XCTAssertEqual(target.name, "Reported")
        XCTAssertEqual(target.screenSharingPort, 5900)
        for mode in ConnectionMode.allCases {
            XCTAssertNil(target.directLogin(mode: mode) { _ in XCTFail("Unexpected automatic login"); return true })
        }
        let another = Discovery.Mac(name: "Another", address: "192.168.1.22")
        let cards = SavedHosts.cards(discovered: [another, movedA], recents: [a, b]) { _ in true }
        XCTAssertEqual(cards.map(\.address), [another.address, b.address])
        XCTAssertFalse(cards.contains { $0.matches("Studio") || $0.matches("Workshop") })

        keychain[a.address] = [LoginEndpoint(.metal), LoginEndpoint(.screenSharing, port: 5902)]
        keychain[b.address] = [LoginEndpoint(.metal), LoginEndpoint(.screenSharing, port: 5903)]
        let first = connect(Discovery.Mac(name: a.name, address: b.address, peerId: "a"), defaults: defaults)
        XCTAssertEqual(first.count, 2)
        XCTAssertTrue(first.contains(b))
        XCTAssertEqual(first.first?.nickname, a.nickname)
        XCTAssertEqual(first.first?.port, a.port)
        XCTAssertEqual(SavedHosts.cards(discovered: [], recents: first) { _ in true }.count, 1)
        SavedHosts.edit(ConnectionTarget(movedA, recents: first), defaults: defaults) { $0.pinned = false }
        XCTAssertTrue(SavedHosts.load(defaults: defaults).contains(b))
        let both = connect(Discovery.Mac(name: b.name, address: a.address, peerId: "b"), defaults: defaults)
        XCTAssertEqual(both.map(\.address), [a.address, b.address])
        XCTAssertEqual(both.map(\.peerId), ["b", "a"])
        XCTAssertEqual(both.map(\.nickname), ["Workshop", "Studio"])
        XCTAssertEqual(both.map(\.port), [5903, 5902])
        XCTAssertEqual(both.map(\.pinned), [true, false])
        let movedB = Discovery.Mac(name: "Beta", address: a.address, peerId: "b")
        for mac in [movedA, movedB] {
            let current = ConnectionTarget(mac, recents: both)
            XCTAssertNil(current.directLogin(defaults: defaults) { _ in XCTFail("Swapped login"); return true })
        }
    }

    func testConnectionWithoutPeerCanReplaceStaleOwnerBySaving() throws {
        let defaults = try testDefaults()
        let address = "192.168.1.70"
        keychain[address] = [LoginEndpoint(.screenSharing)]
        connect(Discovery.Mac(name: "Desk", address: address, peerId: "desk"), remember: true, defaults: defaults)
        let recents = evictAll(defaults: defaults)
        XCTAssertFalse(recents.contains { $0.address == address })

        let manual = Discovery.Mac(name: "Mac", address: address)
        let target = ConnectionTarget(manual, recents: recents)
        XCTAssertNil(target.peerId)
        XCTAssertNil(target.directLogin(defaults: defaults) { _ in XCTFail("Reused another peer's login"); return true })

        // Signing in without saving keeps the old owner.
        connect(manual, defaults: defaults)
        XCTAssertEqual(LoginPeers.owner(address: address, LoginEndpoint(.metal), defaults: defaults), .peer("desk"))
        XCTAssertFalse(target.canReuse(mode: .metal, port: 5904, defaults: defaults))

        let after = connect(manual, remember: true, defaults: defaults)
        XCTAssertEqual(LoginPeers.owner(address: address, LoginEndpoint(.metal), defaults: defaults), .noPeer)
        let next = ConnectionTarget(manual, recents: after)
        XCTAssertEqual(next.directLogin(defaults: defaults) { $0 }, .metal)
        XCTAssertNil(next.directLogin(mode: .screenSharing, defaults: defaults) { _ in
            XCTFail("Replaced an endpoint that was not saved")
            return true
        })

        // An identified peer can't silently take over the replaced login.
        let other = Discovery.Mac(name: "Other", address: address, peerId: "other")
        let claimed = ConnectionTarget(other, recents: connect(other, defaults: defaults))
        XCTAssertEqual(claimed.access, .currentAddress)
        XCTAssertNil(claimed.directLogin(defaults: defaults) { _ in XCTFail("Reused no-peer login"); return true })
        let moved = ConnectionTarget(Discovery.Mac(name: "Other", address: "192.168.1.71", peerId: "other"),
                                     recents: SavedHosts.load(defaults: defaults))
        XCTAssertEqual(moved.access, .confirmMove(from: address))
        XCTAssertNil(moved.moveSource(mode: .metal, port: 5904, destinationOccupied: false, defaults: defaults))
        connect(other, remember: true, defaults: defaults)
        XCTAssertEqual(claimed.directLogin(defaults: defaults) { $0 }, .metal)
    }

    func testOnlySavedLoginsGetAnOwner() throws {
        let defaults = try testDefaults()
        let old = "192.168.1.80"
        let new = "192.168.1.81"
        connect(Discovery.Mac(name: "Desk", address: old, peerId: "desk"), defaults: defaults)
        XCTAssertNil(LoginPeers.owner(address: old, LoginEndpoint(.metal), defaults: defaults))

        connect(Discovery.Mac(name: "Desk", address: old, peerId: "desk"),
                mode: .screenSharing, port: 5905, remember: true, defaults: defaults)
        let recents = connect(Discovery.Mac(name: "Desk", address: new, peerId: "desk"), defaults: defaults)
        XCTAssertEqual(recents.map(\.address), [new])
        XCTAssertNil(LoginPeers.owner(address: new, LoginEndpoint(.metal), defaults: defaults))

        let plain = ConnectionTarget(Discovery.Mac(name: "VNC", address: old), recents: recents)
        XCTAssertTrue(plain.canReuse(mode: .metal, port: 5904, defaults: defaults))
        XCTAssertTrue(plain.canReuse(mode: .screenSharing, port: 5900, defaults: defaults))
        XCTAssertFalse(plain.canReuse(mode: .screenSharing, port: 5905, defaults: defaults))

        // A first login saved without a peer ID is claimed by the next peer.
        let fresh = "192.168.1.82"
        connect(Discovery.Mac(name: "Mac", address: fresh), remember: true, defaults: defaults)
        XCTAssertNil(LoginPeers.owner(address: fresh, LoginEndpoint(.metal), defaults: defaults))
        connect(Discovery.Mac(name: "Lab", address: fresh, peerId: "lab"), defaults: defaults)
        XCTAssertEqual(LoginPeers.owner(address: fresh, LoginEndpoint(.metal), defaults: defaults), .peer("lab"))
    }

    func testUnlistedLoginsStayGuarded() throws {
        let defaults = try testDefaults()
        let old = "192.168.1.90"
        let desk = Discovery.Mac(name: "Desk", address: old, peerId: "desk")
        LoginPeers.update(for: ConnectionTarget(desk, recents: []), mode: .metal, port: 5904, recents: []) { _, _ in nil }
            .apply(saved: false, defaults: defaults)
        SavedHosts.record(name: "Desk", address: old, peerId: "desk", defaults: defaults)
        let manual = ConnectionTarget(Discovery.Mac(name: "Mac", address: old), recents: [])
        XCTAssertFalse(manual.canReuse(mode: .screenSharing, port: 5999, defaults: defaults))
        LoginPeers.noteSaved(nil, address: old, mode: .screenSharing, port: 5999, defaults: defaults)
        XCTAssertTrue(manual.canReuse(mode: .screenSharing, port: 5999, defaults: defaults))
        XCTAssertFalse(manual.canReuse(mode: .metal, port: 5904, defaults: defaults))
    }

    func testScreenSharingAsksWhenKnownPeerIsNotAdvertised() throws {
        let defaults = try testDefaults()
        let address = "192.168.1.100"
        let saved = SavedHost(name: "Desk", address: address, mode: .screenSharing, port: 5900, peerId: "desk")
        LoginPeers.noteSaved("desk", address: address, mode: .screenSharing, port: 5900, defaults: defaults)
        LoginPeers.noteSaved("desk", address: address, mode: .metal, port: 5904, defaults: defaults)

        let anonymous = Discovery.Mac(name: "Other", address: address, ready: false, screenSharingReady: true,
                                      services: ["Screen Sharing"])
        let undiscovered = try XCTUnwrap(SavedHosts.cards(discovered: [], recents: [saved]) { _ in true }.first)
        for mac in [anonymous, undiscovered] {
            let target = ConnectionTarget(mac, recents: [saved])
            XCTAssertTrue(target.needsConfirmation(mode: .screenSharing))
            XCTAssertNil(target.directLogin(defaults: defaults) { _ in XCTFail("Sent without asking"); return true })
            XCTAssertNil(target.directLogin(mode: .screenSharing, defaults: defaults) { _ in
                XCTFail("Fallback sent without asking")
                return true
            })
            // The sheet still offers the saved login, and LocalCast still connects directly.
            XCTAssertTrue(target.canReuse(mode: .screenSharing, port: 5900, defaults: defaults))
            XCTAssertEqual(target.directLogin(mode: .metal, defaults: defaults) { $0 }, .metal)

            var pinned = saved
            pinned.mode = nil
            XCTAssertNil(ConnectionTarget(mac, recents: [pinned]).directLogin(defaults: defaults) { mode -> Bool? in
                if mode == .screenSharing { XCTFail("Sent without asking") }
                return nil
            })
        }
    }

    func testOneTapRemainsForMatchingPeerAndHostsWithoutIdentity() throws {
        let defaults = try testDefaults()
        let address = "192.168.1.101"
        var saved = SavedHost(name: "Desk", address: address, mode: .screenSharing, port: 5900, peerId: "desk")
        let matching = Discovery.Mac(name: "Desk", address: address, screenSharingReady: true,
                                     services: ["Screen Sharing", "TidalDrift"], peerId: "desk")
        let target = ConnectionTarget(matching, recents: [saved])
        XCTAssertFalse(target.needsConfirmation(mode: .screenSharing))
        XCTAssertEqual(target.directLogin(defaults: defaults) { $0 }, .screenSharing)
        XCTAssertEqual(target.directLogin(mode: .screenSharing, defaults: defaults) { $0 }, .screenSharing)

        saved.peerId = nil
        let plain = Discovery.Mac(name: "VNC", address: address, ready: false, screenSharingReady: true,
                                  services: ["Screen Sharing"])
        let undiscovered = try XCTUnwrap(SavedHosts.cards(discovered: [], recents: [saved]) { _ in true }.first)
        for mac in [plain, undiscovered] {
            let target = ConnectionTarget(mac, recents: [saved])
            XCTAssertEqual(target.directLogin(defaults: defaults) { $0 }, .screenSharing)
        }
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
