import Foundation
import Network

enum LocalCastConfiguration {
    enum Codec { case h264, hevc }

    static func dropToNewestEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "localCastDropToNewest") as? Bool ?? true
    }

    static func forwardErrorCorrectionEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "localCastFEC") as? Bool ?? true
    }
}

enum MobileLAN {
    struct Interface: Equatable {
        let name: String
        let address: UInt32
        let mask: UInt32

        var isLAN: Bool { name.hasPrefix("en") }
        var isVPN: Bool { name.hasPrefix("utun") || name.hasPrefix("ipsec") }
        var dottedAddress: String { MobileLAN.formatIPv4(address) }
    }

    struct Route: Equatable {
        enum Kind: Equatable { case lan, vpn }
        let kind: Kind
        let interface: String
        let source: String
    }

    static func parseIPv4(_ ip: String) -> UInt32? {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        var addr = in_addr()
        guard inet_pton(AF_INET, trimmed, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    static func formatIPv4(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> $0) & 255) }.joined(separator: ".")
    }

    static func isValidIPv4(_ ip: String) -> Bool {
        parseIPv4(ip) != nil
    }

    /// Parses an IPv4 address with an optional `:port` suffix (e.g. `192.168.1.16` or `192.168.1.16:5901`).
    static func parseHostPort(_ input: String, defaultPort: UInt16) -> (host: String, port: UInt16)? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 1 {
            guard isValidIPv4(trimmed) else { return nil }
            return (trimmed, defaultPort)
        }
        guard parts.count == 2 else { return nil }
        let host = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let portString = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidIPv4(host),
              let port = UInt16(portString),
              port >= 1 else {
            return nil
        }
        return (host, port)
    }

    static func isRFC1918(_ ip: UInt32) -> Bool {
        let ranges: [(network: UInt32, mask: UInt32)] = [
            (0x0a000000, 0xff000000), // 10.0.0.0/8
            (0xac100000, 0xfff00000), // 172.16.0.0/12
            (0xc0a80000, 0xffff0000)  // 192.168.0.0/16
        ]
        for range in ranges where (ip & range.mask) == range.network {
            let host = ip & ~range.mask
            return host != 0 && host != ~range.mask
        }
        return false
    }

    static func isCGNAT(_ ip: UInt32) -> Bool {
        let network: UInt32 = 0x64400000 // 100.64.0.0/10
        let mask: UInt32 = 0xffc00000
        guard (ip & mask) == network else { return false }
        let host = ip & ~mask
        return host != 0 && host != ~mask
    }

    /// Private RFC1918 or RFC6598 CGNAT host IPv4 address eligible for L3 VPN routing.
    /// Rejects public internet, loopback, link-local (169.254/16), and multicast/reserved space.
    static func isPrivateRoutable(_ ip: UInt32) -> Bool {
        isRFC1918(ip) || isCGNAT(ip)
    }

    static func isPrivateRoutable(_ ip: String) -> Bool {
        guard let value = parseIPv4(ip) else { return false }
        return isPrivateRoutable(value)
    }

    static func accepts(_ peer: UInt32, local: UInt32, mask: UInt32) -> Bool {
        let host = peer & ~mask
        return mask != 0 && peer != local && peer & mask == local & mask &&
            host != 0 && host != ~mask && peer >> 24 != 127 && peer >> 28 < 14
    }

    static func activeVPNInterfaces(in interfaces: [Interface]) -> [Interface] {
        interfaces.filter { $0.isVPN && isPrivateRoutable($0.address) }
    }

    static func activeVPNInterfaces() -> [Interface] {
        activeVPNInterfaces(in: currentInterfaces())
    }

    static var hasActiveVPN: Bool {
        !activeVPNInterfaces().isEmpty
    }

    static func suggestedSubnetCIDR(for ip: String) -> String? {
        guard let value = parseIPv4(ip), isPrivateRoutable(value) else { return nil }
        return formatIPv4(value & 0xffffff00) + "/24"
    }

    static func currentInterfaces() -> [Interface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [Interface] = []
        var cursor = first
        while let link = cursor?.pointee {
            cursor = link.ifa_next
            guard let address = link.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  link.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: link.ifa_name)
            let isLAN = name.hasPrefix("en")
            let isVPN = name.hasPrefix("utun") || name.hasPrefix("ipsec")
            guard isLAN || isVPN else { continue }
            func read(_ ptr: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                UInt32(bigEndian: UnsafeRawPointer(ptr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr)
            }
            let mask: UInt32
            if let netmask = link.ifa_netmask, netmask.pointee.sa_family == UInt8(AF_INET) {
                mask = read(netmask)
            } else if isVPN {
                // Point-to-point utun* interfaces on iOS often omit or zero ifa_netmask.
                mask = UInt32.max
            } else {
                continue
            }
            result.append(Interface(name: name, address: read(address), mask: mask))
        }
        return result
    }

    /// Ask the Darwin routing table which local source IP the kernel selects for `peer`
    /// without transmitting any datagrams.
    private static func kernelRouteSource(for peer: UInt32, port: UInt16 = 5904) -> UInt32? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = port.bigEndian
        remote.sin_addr = in_addr(s_addr: peer.bigEndian)
        let connected = withUnsafePointer(to: &remote) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard got == 0, local.sin_family == sa_family_t(AF_INET) else { return nil }
        let address = UInt32(bigEndian: local.sin_addr.s_addr)
        return address == 0 ? nil : address
    }

    static func route(
        for ip: String,
        interfaces: [Interface],
        routedSource: UInt32? = nil
    ) -> Route? {
        guard let peer = parseIPv4(ip) else { return nil }
        guard !interfaces.contains(where: { $0.address == peer }) else { return nil }

        let vpns = activeVPNInterfaces(in: interfaces)

        // Respect an explicit kernel VPN route first (handles overlapping hotel Wi-Fi + VPN).
        if let routedSource, isPrivateRoutable(peer),
           let vpn = vpns.first(where: { $0.address == routedSource }) {
            return Route(kind: .vpn, interface: vpn.name, source: vpn.dottedAddress)
        }

        // Direct same-subnet LAN interface.
        if let routedSource,
           let lan = interfaces.first(where: {
               $0.isLAN && $0.address == routedSource && accepts(peer, local: $0.address, mask: $0.mask)
           }) {
            return Route(kind: .lan, interface: lan.name, source: lan.dottedAddress)
        }
        for iface in interfaces where iface.isLAN && accepts(peer, local: iface.address, mask: iface.mask) {
            return Route(kind: .lan, interface: iface.name, source: iface.dottedAddress)
        }

        // Cross-subnet private routing over an active VPN tunnel (e.g. WiFiman VPN).
        guard isPrivateRoutable(peer), !vpns.isEmpty else { return nil }
        if let sameSubnetVPN = vpns.first(where: {
            $0.mask != 0 && $0.mask != UInt32.max && accepts(peer, local: $0.address, mask: $0.mask)
        }) {
            return Route(kind: .vpn, interface: sameSubnetVPN.name, source: sameSubnetVPN.dottedAddress)
        }
        let peerIsCGNAT = isCGNAT(peer)
        if let familyMatched = vpns.first(where: { isCGNAT($0.address) == peerIsCGNAT }) {
            return Route(kind: .vpn, interface: familyMatched.name, source: familyMatched.dottedAddress)
        }
        let fallback = vpns[0]
        return Route(kind: .vpn, interface: fallback.name, source: fallback.dottedAddress)
    }

    static func route(for ip: String) -> Route? {
        guard let peer = parseIPv4(ip) else { return nil }
        let interfaces = currentInterfaces()
        guard !interfaces.isEmpty else { return nil }
        let routed = kernelRouteSource(for: peer)
        return route(for: ip, interfaces: interfaces, routedSource: routed)
    }

    static func source(for ip: String) -> String? {
        route(for: ip)?.source
    }

    @discardableResult
    static func bind(_ params: NWParameters, to endpoint: NWEndpoint, route: Route) -> Bool {
        guard case .hostPort(.ipv4, _) = endpoint else { return false }
        params.includePeerToPeer = false
        switch route.kind {
        case .lan:
            params.prohibitedInterfaceTypes = [.cellular, .other]
        case .vpn:
            // Network.framework classifies utun* VPN tunnels as .other and their
            // underlay may be cellular or Wi-Fi; keep local endpoint pinned to the
            // tunnel IP so traffic cannot leak if the VPN drops.
            params.prohibitedInterfaceTypes = nil
        }
        params.requiredLocalEndpoint = .hostPort(host: .init(route.source), port: .any)
        return true
    }

    static func bind(_ params: NWParameters, to endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(.ipv4(let address), _) = endpoint else { return false }
        let bare = address.debugDescription.split(separator: "%", maxSplits: 1).first.map(String.init)
            ?? address.debugDescription
        guard let selected = route(for: bare) else { return false }
        return bind(params, to: endpoint, route: selected)
    }
}
