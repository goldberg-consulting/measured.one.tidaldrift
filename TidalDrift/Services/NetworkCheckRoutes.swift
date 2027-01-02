import Foundation
import SystemConfiguration

/// Read-only view of the IPv4 routing table, used only to explain network
/// problems. Nothing here grants trust or changes how traffic is routed.
struct NetworkCheckRouteTable: Equatable {
    struct Route: Equatable {
        let network: UInt32
        let prefix: Int
        let gateway: String
        let flags: String
        let interface: String

        var isScoped: Bool { flags.contains("I") }
        var isCloned: Bool { flags.contains("W") }

        func contains(_ address: UInt32) -> Bool {
            address & NetworkCheckIPv4.mask(prefix: prefix) == network
        }
    }

    let routes: [Route]

    /// Parses `netstat -rn -f inet` output.
    init(netstat output: String) {
        routes = output.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 4, fields[2].contains("U"),
                  let destination = Self.destination(fields[0]) else { return nil }
            return Route(network: destination.network, prefix: destination.prefix,
                         gateway: fields[1], flags: fields[2], interface: fields[3])
        }
    }

    /// netstat abbreviates destinations: `127`, `10.112/29`, `0/1`.
    static func destination(_ text: String) -> (network: UInt32, prefix: Int)? {
        if text == "default" { return (0, 0) }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard (1...4).contains(octets.count) else { return nil }
        var value: UInt32 = 0
        for (index, octet) in octets.enumerated() {
            guard let octet else { return nil }
            value |= UInt32(octet) << UInt32(24 - index * 8)
        }
        let prefix: Int
        if parts.count == 2 {
            guard let parsed = Int(parts[1]), (0...32).contains(parsed) else { return nil }
            prefix = parsed
        } else {
            prefix = octets.count * 8
        }
        return (value & NetworkCheckIPv4.mask(prefix: prefix), prefix)
    }

    /// Longest-prefix match over unscoped routes. Cloned host entries are
    /// skipped so a cached neighbor cannot hide where the subnet goes.
    func route(to address: UInt32) -> Route? {
        var best: Route?
        for route in routes where !route.isScoped && !route.isCloned && route.contains(address) {
            if best.map({ route.prefix > $0.prefix }) ?? true { best = route }
        }
        return best
    }

    func defaultGateway(on interface: String) -> String? {
        routes.first { $0.prefix == 0 && $0.interface == interface && NetworkCheckIPv4.parse($0.gateway) != nil }?.gateway
    }

    func hasResolvedNeighbor(_ address: String, on interface: String) -> Bool {
        guard let target = NetworkCheckIPv4.parse(address) else { return false }
        return routes.contains {
            $0.network == target && $0.prefix == 32 && $0.interface == interface
                && $0.gateway.split(separator: ":").count == 6
        }
    }

    var tunnelCarriesDefaultRoute: Bool {
        // Two public addresses in different halves catch `0/1` + `128.0/1` splits.
        [UInt32(0x0101_0101), UInt32(0xC000_0201)].contains { sample in
            route(to: sample).map { Self.isTunnel($0.interface) } ?? false
        }
    }

    var tunnelInterfaces: Set<String> {
        Set(routes.lazy.map(\.interface).filter(Self.isTunnel))
    }

    static func isTunnel(_ interface: String) -> Bool {
        ["utun", "ipsec", "ppp", "tun", "tap", "wg"].contains { interface.hasPrefix($0) }
    }
}

enum NetworkCheckIPv4 {
    static func parse(_ text: String) -> UInt32? {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1 else { return nil }
        return UInt32(bigEndian: address.s_addr)
    }

    static func string(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> UInt32($0)) & 255) }.joined(separator: ".")
    }

    static func mask(prefix: Int) -> UInt32 {
        prefix <= 0 ? 0 : UInt32.max << UInt32(32 - min(prefix, 32))
    }
}

/// One active Wi-Fi or Ethernet interface and where its subnet is routed.
struct NetworkCheckLink: Equatable, Identifiable {
    enum SubnetRoute: Equatable {
        case direct
        case tunnel(String)
        case other(String)
        case unknown
    }

    let interface: String
    let kind: DeviceNetworkAddress.Kind
    let address: String
    let mask: String
    var gateway: String?
    var gatewayResolved = false
    var subnetRoute: SubnetRoute = .unknown

    var id: String { interface }

    var subnet: String {
        guard let ip = NetworkCheckIPv4.parse(address), let bits = NetworkCheckIPv4.parse(mask) else { return address }
        return "\(NetworkCheckIPv4.string(ip & bits))/\(bits.nonzeroBitCount)"
    }

    var tunnelInterface: String? {
        if case .tunnel(let name) = subnetRoute { return name }
        return nil
    }

    /// Checks the gateway and one other host, because some VPN clients keep
    /// a host route for the gateway while capturing the rest of the subnet.
    static func subnetRoute(address: String, mask: String, gateway: String?, interface: String,
                            table: NetworkCheckRouteTable) -> SubnetRoute {
        guard let ip = NetworkCheckIPv4.parse(address), let bits = NetworkCheckIPv4.parse(mask),
              bits != 0, bits != .max else { return .unknown }
        let network = ip & bits
        let broadcast = network | ~bits
        var samples: [UInt32] = []
        if let gateway = gateway.flatMap(NetworkCheckIPv4.parse), gateway & bits == network { samples.append(gateway) }
        let candidates = broadcast - network > 1 ? [broadcast - 1, network + 1] : [network, broadcast]
        if let other = candidates.first(where: { $0 != ip && !samples.contains($0) }) {
            samples.append(other)
        }
        let routes = samples.compactMap { table.route(to: $0) }
        if let tunnel = routes.first(where: { NetworkCheckRouteTable.isTunnel($0.interface) }) {
            return .tunnel(tunnel.interface)
        }
        guard let first = routes.first else { return .unknown }
        if let other = routes.first(where: { $0.interface != interface }) { return .other(other.interface) }
        return first.interface == interface ? .direct : .unknown
    }
}

struct NetworkCheckInspection: Equatable {
    var links: [NetworkCheckLink] = []
    var tunnelInterfaces: [String] = []
    var tunnelCarriesDefaultRoute = false

    static func build(links: [NetworkCheckLink], tunnels: [String], routers: [String: String],
                      table: NetworkCheckRouteTable) -> Self {
        let inspected = links.map { link -> NetworkCheckLink in
            var link = link
            let subnet = LocalLink.Subnet(address: link.address, mask: link.mask)
            link.gateway = [link.gateway, routers[link.interface], table.defaultGateway(on: link.interface)]
                .compactMap { $0 }
                .first { subnet.contains($0) }
            link.gatewayResolved = link.gateway.map { table.hasResolvedNeighbor($0, on: link.interface) } ?? false
            link.subnetRoute = NetworkCheckLink.subnetRoute(address: link.address, mask: link.mask,
                                                            gateway: link.gateway, interface: link.interface, table: table)
            return link
        }
        return Self(links: inspected, tunnelInterfaces: table.tunnelInterfaces.union(tunnels).sorted(),
                    tunnelCarriesDefaultRoute: table.tunnelCarriesDefaultRoute)
    }

    /// Blocking; call off the main actor.
    static func read(knownGateways: [String: String]) -> Self {
        let output = ShellExecutor.execute(executable: "/usr/sbin/netstat", arguments: ["-rn", "-f", "inet"], timeout: 2).output
        let addresses = LocalLink.addresses()
        let links = NetworkUtils.localNetworkAddresses().compactMap { entry -> NetworkCheckLink? in
            guard entry.kind != .other,
                  let match = addresses.first(where: { $0.key.hasPrefix("en") && $0.value.address == entry.address }) else { return nil }
            return NetworkCheckLink(interface: match.key, kind: entry.kind, address: entry.address,
                                    mask: match.value.mask, gateway: knownGateways[match.key])
        }
        return build(links: links, tunnels: activeTunnels(),
                     routers: serviceRouters(), table: NetworkCheckRouteTable(netstat: output))
    }

    /// `LocalLink.addresses()` keeps only `utun*`, so read every tunnel type here.
    private static func activeTunnels() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var names: [String] = []
        var cursor = first
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            guard item.ifa_addr?.pointee.sa_family == UInt8(AF_INET),
                  item.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: item.ifa_name)
            if NetworkCheckRouteTable.isTunnel(name) { names.append(name) }
        }
        return names
    }

    /// Per-interface routers from SystemConfiguration, which survive a VPN
    /// replacing the default route.
    private static func serviceRouters() -> [String: String] {
        guard let store = SCDynamicStoreCreate(nil, "TidalDrift.NetworkCheck" as CFString, nil, nil),
              let values = SCDynamicStoreCopyMultiple(store, nil, ["State:/Network/Service/.*/IPv4"] as CFArray)
                as? [String: [String: Any]] else { return [:] }
        var routers: [String: String] = [:]
        for value in values.values {
            if let name = value["InterfaceName"] as? String, let router = value["Router"] as? String {
                routers[name] = router
            }
        }
        return routers
    }
}
