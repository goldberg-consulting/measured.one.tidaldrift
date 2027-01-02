import Foundation

extension NetworkDiscoveryService {
    /// Main-queue state. Each new browse starts with empty cooldowns.
    struct Lookups {
        private var lastLookup: [String: Date] = [:]
        private var interfaces: [String: Set<UInt32>] = [:]
        private var tokens: [String: UUID] = [:]

        mutating func allow(_ key: String, now: Date = Date(), cooldown: TimeInterval = 30) -> Bool {
            if let last = lastLookup[key], now.timeIntervalSince(last) < cooldown { return false }
            lastLookup[key] = now
            return true
        }

        mutating func forget(_ key: String) {
            lastLookup[key] = nil
        }

        mutating func forgetService(_ type: String) {
            let prefix = "\(type)|"
            lastLookup = lastLookup.filter { !$0.key.hasPrefix(prefix) }
        }

        enum Action: Equatable {
            case resolve(UUID)
            case withdraw
            case ignore
        }

        /// Each interface gets its own Add/Rmv pair. A callback from a
        /// withdrawn service must not restore its badge after a rapid re-add.
        mutating func localCast(_ event: BonjourParsing.BrowseEvent, now: Date = Date()) -> Action {
            let name = event.name
            let key = "_tidaldrift-cast._udp|\(name)"
            if event.added {
                interfaces[name, default: []].insert(event.interface)
                guard allow(key, now: now, cooldown: 60) else { return .ignore }
                let token = UUID()
                tokens[name] = token
                return .resolve(token)
            }
            guard interfaces[name]?.remove(event.interface) != nil,
                  interfaces[name]?.isEmpty == true else { return .ignore }
            interfaces[name] = nil
            tokens[name] = nil
            forget(key)
            return .withdraw
        }

        func current(_ token: UUID, for name: String) -> Bool { tokens[name] == token }

        var liveLocalCastNames: Set<String> { Set(interfaces.keys) }

        mutating func endLocalCastBrowse() -> Set<String> {
            let names = liveLocalCastNames
            for name in names { forget("_tidaldrift-cast._udp|\(name)") }
            interfaces.removeAll()
            tokens.removeAll()
            return names
        }
    }

    struct LANChanges {
        private var previous: [NetworkUtils.Adapter]?

        mutating func update(_ adapters: [NetworkUtils.Adapter]) -> Bool {
            let lan = adapters.filter(\.isLAN)
            defer { previous = lan }
            return previous != nil && previous != lan
        }
    }

    /// Run on the resolver queue. Only use an on-link TXT address; a
    /// multi-homed host may have advertised a different network's IP.
    static func resolvedLANAddress(in output: String, port: Int) -> String? {
        let lan = NetworkUtils.lanInterfaces()
        if let ip = advertisedIPAddress(in: output), lan.contains(where: { $0.contains(ip) }) {
            return ip
        }
        guard let line = output.split(separator: "\n").first(where: { $0.contains("can be reached at") }),
              let target = line.components(separatedBy: "can be reached at ").last,
              let host = target.split(separator: ":").first, host.lowercased().hasSuffix(".local.") else { return nil }
        return ConnectionResolver.blockingGetaddrinfo(hostname: String(host), port: port)
            .map(\.address).first { ip in lan.contains { $0.contains(ip) } }
    }
}
