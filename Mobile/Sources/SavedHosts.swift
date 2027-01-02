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

/// One address-keyed Keychain login: LocalCast, or Screen Sharing on one port.
struct LoginEndpoint: Hashable {
    let mode: ConnectionMode
    let port: UInt16

    init(_ mode: ConnectionMode, port: UInt16? = nil) {
        self.mode = mode
        self.port = mode == .metal ? mode.defaultPort : (port ?? mode.defaultPort)
    }
}

/// A recent card can change or expire without the Keychain item changing.
/// Keep a non-secret owner for each saved login, independently of the five-card history.
enum LoginPeers {
    enum Owner: Equatable {
        case peer(String)
        /// A guarded login that was replaced by a connection with no peer ID.
        /// Only later connections without a peer ID may reuse it.
        case noPeer
    }

    /// Finds the logins stored for an address. `knownPorts` are custom Screen
    /// Sharing ports seen in recents. Returns nil if storage can't be listed.
    typealias Inventory = (_ address: String, _ knownPorts: Set<UInt16>) -> Set<LoginEndpoint>?

    private static let noPeerValue = ""

    /// Address-wide guard, used only when the stored logins couldn't be listed.
    private static func key(_ address: String) -> String { "loginPeer.v1.\(address)" }
    private static func key(_ address: String, _ endpoint: LoginEndpoint) -> String {
        "\(key(address)).\(endpoint.mode.rawValue).\(endpoint.port)"
    }

    static func owner(address: String, _ endpoint: LoginEndpoint, defaults: UserDefaults = .standard) -> Owner? {
        guard let value = defaults.string(forKey: key(address, endpoint)) ?? defaults.string(forKey: key(address))
        else { return nil }
        return value == noPeerValue ? .noPeer : .peer(value)
    }

    private static func set(_ owner: Owner, address: String, _ endpoint: LoginEndpoint, defaults: UserDefaults) {
        switch owner {
        case let .peer(id): defaults.set(id, forKey: key(address, endpoint))
        case .noPeer: defaults.set(noPeerValue, forKey: key(address, endpoint))
        }
    }

    /// Call only after this exact endpoint's login was replaced in Keychain.
    /// A login that never had an owner stays unowned until a peer connects there,
    /// so saving before the peer beacon arrives doesn't block the next tap.
    static func noteSaved(
        _ peerId: String?, address: String, mode: ConnectionMode, port: UInt16, defaults: UserDefaults = .standard
    ) {
        let endpoint = LoginEndpoint(mode, port: port)
        if let peerId {
            set(.peer(peerId), address: address, endpoint, defaults: defaults)
        } else if owner(address: address, endpoint, defaults: defaults) != nil {
            set(.noPeer, address: address, endpoint, defaults: defaults)
        }
    }

    static func matches(
        _ peerId: String?, address: String, mode: ConnectionMode, port: UInt16, defaults: UserDefaults
    ) -> Bool {
        switch owner(address: address, LoginEndpoint(mode, port: port), defaults: defaults) {
        case nil: return true
        case .noPeer?: return peerId == nil
        case let .peer(owner)?: return owner == peerId
        }
    }

    /// Ownership changes for one connection. Build it before connecting, while
    /// recents still describe who used each address, and apply it once live.
    struct Update {
        fileprivate struct Claim {
            let address: String
            let peerId: String
            let endpoints: Set<LoginEndpoint>?
        }

        fileprivate let claims: [Claim]
        fileprivate let address: String
        fileprivate let endpoint: LoginEndpoint
        fileprivate let peerId: String?

        /// Logins without an owner stay with the peer that used the address.
        /// A connection that saved nothing never reassigns an owned login.
        func apply(saved: Bool, defaults: UserDefaults = .standard) {
            for claim in claims {
                guard let endpoints = claim.endpoints else {
                    if defaults.string(forKey: key(claim.address)) == nil {
                        defaults.set(claim.peerId, forKey: key(claim.address))
                    }
                    continue
                }
                for endpoint in endpoints {
                    guard owner(address: claim.address, endpoint, defaults: defaults) == nil else { continue }
                    set(.peer(claim.peerId), address: claim.address, endpoint, defaults: defaults)
                }
            }
            if saved {
                noteSaved(peerId, address: address, mode: endpoint.mode, port: endpoint.port, defaults: defaults)
            }
        }
    }

    static func update(
        for target: ConnectionTarget, mode: ConnectionMode, port: UInt16,
        recents: [SavedHost], inventory: Inventory
    ) -> Update {
        let address = target.mac.address
        var owners: [(address: String, peerId: String)] = []
        var seen = Set<String>()
        // The newest record at an address speaks for it, as in ConnectionTarget.
        for host in recents where seen.insert(host.address).inserted {
            if let id = host.peerId { owners.append((host.address, id)) }
        }
        if !owners.contains(where: { $0.address == address }), let id = target.peerId {
            owners.append((address, id))
        }
        let claims = owners.map { entry -> Update.Claim in
            var ports = Set(recents.filter { $0.address == entry.address }.compactMap(\.port))
            if entry.address == address {
                ports.insert(target.screenSharingPort)
                ports.insert(target.mac.screenSharingPort)
                if mode == .screenSharing { ports.insert(port) }
            }
            return Update.Claim(address: entry.address, peerId: entry.peerId, endpoints: inventory(entry.address, ports))
        }
        return Update(claims: claims, address: address, endpoint: LoginEndpoint(mode, port: port), peerId: target.peerId)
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

    /// Screen Sharing hands credentials to whatever answers, so a host with a known
    /// peer ID must advertise it before one tap sends them. LocalCast needs no such
    /// check because its host proves it knows the password first. Cards built from
    /// recents have no services and only repeat the saved ID.
    func needsConfirmation(mode: ConnectionMode) -> Bool {
        guard mode == .screenSharing, access == .currentAddress, let known = saved?.peerId else { return false }
        return mac.services.isEmpty || mac.peerId != known
    }

    func directLogin<Login>(
        mode: ConnectionMode? = nil, defaults: UserDefaults = .standard, read: (ConnectionMode) -> Login?
    ) -> Login? {
        guard access == .currentAddress else { return nil }
        func allowed(_ mode: ConnectionMode) -> Login? {
            guard !needsConfirmation(mode: mode),
                  canReuse(mode: mode, port: screenSharingPort, defaults: defaults) else { return nil }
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
