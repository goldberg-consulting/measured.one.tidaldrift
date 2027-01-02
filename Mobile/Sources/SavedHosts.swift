import Foundation

struct SavedHost: Codable, Equatable {
    let name: String
    let address: String
    var mode: ConnectionMode? = nil
    var port: UInt16? = nil
    var peerId: String?
    var nickname: String?
    var pinned: Bool?
}

/// Peer beacons and secondary addresses are discovery hints, never proof of identity.
enum LoginAccess: Equatable {
    case currentAddress
    case confirmMove(from: String)
    case manualOnly
}

/// A recent card can change or expire without the Keychain item changing.
/// Keep a non-secret mismatch guard independently of the five-card history.
enum LoginPeers {
    private static func key(_ address: String) -> String { "loginPeer.v1.\(address)" }
    private static func key(_ address: String, _ mode: ConnectionMode, _ port: UInt16) -> String {
        "\(key(address)).\(mode.rawValue).\(mode == .metal ? mode.defaultPort : port)"
    }

    // Older records have one hint per address, not per login. Never reassign
    // that hint just because a different Mac connected without saving.
    static func noteOriginal(_ peerId: String?, address: String, defaults: UserDefaults) {
        if let peerId, defaults.string(forKey: key(address)) == nil {
            defaults.set(peerId, forKey: key(address))
        }
    }

    static func noteSaved(
        _ peerId: String, address: String, mode: ConnectionMode, port: UInt16, defaults: UserDefaults = .standard
    ) {
        defaults.set(peerId, forKey: key(address, mode, port))
    }

    static func matches(
        _ peerId: String?, address: String, mode: ConnectionMode, port: UInt16, defaults: UserDefaults
    ) -> Bool {
        guard let owner = defaults.string(forKey: key(address, mode, port)) ?? defaults.string(forKey: key(address))
        else { return true }
        return owner == peerId
    }
}

struct ConnectionTarget {
    let mac: Discovery.Mac
    let saved: SavedHost?
    let access: LoginAccess

    init(_ mac: Discovery.Mac, recents: [SavedHost]) {
        self.mac = mac
        let atAddress = recents.first { $0.address == mac.address }
        let peer = mac.peerId.flatMap { id in recents.first { $0.peerId == id } }
        if let known = atAddress?.peerId, let advertised = mac.peerId, known != advertised {
            saved = nil
            access = .manualOnly
        } else if let peer, peer.address != mac.address {
            saved = peer
            access = .confirmMove(from: peer.address)
        } else {
            saved = atAddress
            access = .currentAddress
        }
    }

    var preferredMode: ConnectionMode {
        saved?.mode ?? (!mac.ready && mac.screenSharingReady ? .screenSharing : .metal)
    }

    var screenSharingPort: UInt16 { saved?.port ?? mac.screenSharingPort }
    var name: String { saved?.nickname ?? mac.name }

    var peerId: String? { mac.peerId ?? saved?.peerId }

    func canReuse(mode: ConnectionMode, port: UInt16, defaults: UserDefaults = .standard) -> Bool {
        access == .currentAddress && LoginPeers.matches(
            peerId, address: mac.address, mode: mode, port: port, defaults: defaults
        )
    }

    func directLogin<Login>(
        mode: ConnectionMode? = nil, defaults: UserDefaults = .standard, read: (ConnectionMode) -> Login?
    ) -> Login? {
        guard access == .currentAddress else { return nil }
        func allowed(_ mode: ConnectionMode) -> Login? {
            guard canReuse(mode: mode, port: screenSharingPort, defaults: defaults) else { return nil }
            return read(mode)
        }
        if let mode = mode ?? saved?.mode { return allowed(mode) }
        return allowed(preferredMode) ?? allowed(preferredMode == .metal ? .screenSharing : .metal)
    }

    /// Never offer to move a password to another service/port or overwrite another login.
    func moveSource(
        mode: ConnectionMode, port: UInt16, destinationOccupied: Bool, defaults: UserDefaults = .standard
    ) -> String? {
        guard case let .confirmMove(from) = access, !destinationOccupied,
              LoginPeers.matches(peerId, address: from, mode: mode, port: port, defaults: defaults),
              mode == .metal || port == (saved?.port ?? ConnectionMode.screenSharing.defaultPort)
        else { return nil }
        return from
    }
}

enum SavedHosts {
    private static let key = "recentMetalHosts.v1"
    private static let limit = 5

    static func load(defaults: UserDefaults = .standard, legacyLast: String = "") -> [SavedHost] {
        var result: [SavedHost] = []
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([SavedHost].self, from: data) {
            result = decoded
        }
        let trimmedLast = legacyLast.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLast.isEmpty && !result.contains(where: { $0.address == trimmedLast }) {
            result.append(SavedHost(name: "Last connection", address: trimmedLast))
        }
        return result
    }

    static func cards(
        discovered: [Discovery.Mac], recents: [SavedHost], reachable: (String) -> Bool
    ) -> [Discovery.Mac] {
        var cards: [Discovery.Mac] = []
        var addresses = Set<String>()
        var peers = Set<String>()
        for mac in discovered {
            guard !addresses.contains(mac.address) else { continue }
            if let id = mac.peerId, !peers.insert(id).inserted { continue }
            addresses.insert(mac.address)
            cards.append(mac)
        }
        let aliases = Set(cards.flatMap(\.allAddresses))
        for saved in recents where !addresses.contains(saved.address) && !aliases.contains(saved.address) {
            if let id = saved.peerId, peers.contains(id) { continue }
            guard reachable(saved.address) else { continue }
            addresses.insert(saved.address)
            cards.append(Discovery.Mac(
                name: saved.name, address: saved.address, ready: saved.mode != .screenSharing,
                screenSharingReady: saved.mode == .screenSharing,
                screenSharingPort: saved.port ?? 5900, peerId: saved.peerId
            ))
        }
        var pinned: [Discovery.Mac] = []
        var others: [Discovery.Mac] = []
        for var mac in cards {
            let target = ConnectionTarget(mac, recents: recents)
            if let nickname = target.saved?.nickname { mac.aliases.append(nickname) }
            mac.services = mac.services.map { $0 == "Metal" ? "LocalCast" : $0 }
            if target.saved?.pinned == true {
                pinned.append(mac)
            } else {
                others.append(mac)
            }
        }
        return pinned + others
    }

    /// Editing an unverified, rediscovered Mac must not change its saved endpoint.
    static func edit(
        _ target: ConnectionTarget, defaults: UserDefaults = .standard, update: (inout SavedHost) -> Void
    ) {
        let mac = target.mac
        var host = target.saved ?? SavedHost(name: mac.name, address: mac.address, peerId: mac.peerId)
        guard MobileLAN.isValidIPv4(host.address), target.access != .manualOnly else { return }
        update(&host)
        store(host, replacing: target.saved, defaults: defaults)
    }

    static func record(
        name: String,
        address: String,
        mode: ConnectionMode = .metal,
        port: UInt16? = nil,
        peerId: String? = nil,
        serverName: String? = nil,
        defaults: UserDefaults = .standard
    ) {
        let cleanAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MobileLAN.isValidIPv4(cleanAddress) else { return }
        let existing = load(defaults: defaults)
        let atAddress = existing.first { $0.address == cleanAddress }
        // A known peer follows its own metadata through a swap. Otherwise a
        // successful manual sign-in may be a rotated ID at the same address.
        let prior = peerId.flatMap { id in existing.first { $0.peerId == id } } ?? atAddress
        LoginPeers.noteOriginal(atAddress?.peerId ?? peerId, address: cleanAddress, defaults: defaults)
        if let prior, prior.address != cleanAddress {
            LoginPeers.noteOriginal(prior.peerId, address: prior.address, defaults: defaults)
        }
        let names = [name, serverName, prior?.name].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        let chosenName = names.first { !["", "Mac", "Last connection", "Recent Mac"].contains($0) } ?? "Recent Mac"
        let savedPort = mode == .screenSharing ? (port ?? ConnectionMode.screenSharing.defaultPort) : prior?.port
        store(SavedHost(
            name: chosenName, address: cleanAddress, mode: mode, port: savedPort,
            peerId: peerId ?? prior?.peerId, nickname: prior?.nickname, pinned: prior?.pinned
        ), replacing: prior, defaults: defaults)
    }

    private static func store(_ host: SavedHost, replacing prior: SavedHost?, defaults: UserDefaults) {
        // Replace exactly one record. During a DHCP swap two records may
        // temporarily share a last-known address; cards show only the newest.
        var others = load(defaults: defaults)
        if let prior, let index = others.firstIndex(of: prior) { others.remove(at: index) }
        var remaining = limit
        let updated = ([host] + others).filter { entry in
            if entry.pinned == true { return true }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
        if let data = try? JSONEncoder().encode(updated) {
            defaults.set(data, forKey: key)
        }
    }
}
