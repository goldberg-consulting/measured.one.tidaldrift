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

struct ConnectionTarget {
    let mac: Discovery.Mac
    let saved: SavedHost?
    let access: LoginAccess

    init(_ mac: Discovery.Mac, recents: [SavedHost]) {
        self.mac = mac
        let atAddress = recents.first { $0.address == mac.address }
        let peer = mac.peerId.flatMap { id in recents.first { $0.peerId == id } }
        if let known = atAddress?.peerId, let advertised = mac.peerId, known != advertised {
            saved = peer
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

    func directLogin<Login>(mode: ConnectionMode? = nil, read: (ConnectionMode) -> Login?) -> Login? {
        guard access == .currentAddress else { return nil }
        if let mode = mode ?? saved?.mode { return read(mode) }
        return read(preferredMode) ?? read(preferredMode == .metal ? .screenSharing : .metal)
    }

    /// Never offer to move a password to another service/port or overwrite another login.
    func moveSource(mode: ConnectionMode, port: UInt16, destinationOccupied: Bool) -> String? {
        guard case let .confirmMove(from) = access, !destinationOccupied,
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
        store(host, defaults: defaults)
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
        let prior = peerId.flatMap { id in existing.first { $0.peerId == id } }
            ?? existing.first { $0.address == cleanAddress && ($0.peerId == nil || peerId == nil) }
        let names = [name, serverName, prior?.name].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        let chosenName = names.first { !["", "Mac", "Last connection", "Recent Mac"].contains($0) } ?? "Recent Mac"
        let savedPort = mode == .screenSharing ? (port ?? ConnectionMode.screenSharing.defaultPort) : prior?.port
        store(SavedHost(
            name: chosenName, address: cleanAddress, mode: mode, port: savedPort,
            peerId: peerId ?? prior?.peerId, nickname: prior?.nickname, pinned: prior?.pinned
        ), defaults: defaults)
    }

    private static func store(_ host: SavedHost, defaults: UserDefaults) {
        let others = load(defaults: defaults).filter {
            $0.address != host.address && (host.peerId == nil || $0.peerId != host.peerId)
        }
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
