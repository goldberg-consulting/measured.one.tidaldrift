import Foundation
import Network

extension HostSession {
    /// Loopback capture must never inject into the same viewer. Compare
    /// addresses exactly, independent of port, IPv6 spelling or IPv4 mapping.
    static func isLocalEndpoint(_ endpoint: NWEndpoint, localAddresses: [String]? = nil) -> Bool {
        guard case .hostPort(let host, _) = endpoint, let peer = ViewerHostAddress(host) else { return false }
        if peer.isLoopback { return true }
        return (localAddresses ?? ViewerHostAddress.interfaceAddresses()).contains { address in
            guard let local = ViewerHostAddress(.name(address, nil)) else { return false }
            return peer.matches(local)
        }
    }
}

private struct ViewerHostAddress {
    let bytes: Data
    let scope: String?

    init?(_ host: NWEndpoint.Host) {
        var numeric = host
        var zone = host.interface?.name
        if case .name(let name, _) = host {
            let parts = name.split(separator: "%", maxSplits: 1)
            guard let bare = parts.first else { return nil }
            if parts.count == 2 { zone = String(parts[1]) }
            numeric = bare.lowercased() == "localhost" ? .ipv4(.loopback) : .init(String(bare))
        }
        switch numeric {
        case .ipv4(let address):
            bytes = address.rawValue
            scope = nil
        case .ipv6(let address):
            bytes = address.isIPv4Mapped ? Data(address.rawValue.suffix(4)) : address.rawValue
            scope = address.isLinkLocal ? zone : nil
        default:
            return nil
        }
    }

    var isLoopback: Bool {
        (bytes.count == 4 && bytes.first == 127) || bytes == IPv6Address.loopback.rawValue
    }

    func matches(_ local: Self) -> Bool {
        guard bytes == local.bytes else { return false }
        // The same link-local address can exist on two different links.
        if let scope, let localScope = local.scope { return scope == localScope }
        return true
    }

    /// Keep all aliases, including IPv6 and VPN addresses, on active links.
    static func interfaceAddresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [String] = []
        var cursor = first
        while let interface = cursor?.pointee {
            cursor = interface.ifa_next
            guard interface.ifa_flags & UInt32(IFF_UP) != 0, let address = interface.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) || address.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host,
                              socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            result.append(String(cString: host))
        }
        return result
    }
}

extension InputRateLimiter {
    /// Reserve capacity for clicks and keystrokes, then for releases even
    /// during key repeat. A 120/s budget admits 106 moves, 7 downs and 7 ups.
    func shouldAllow(_ input: InputInjector.RemoteInput?, at time: TimeInterval? = nil) -> Bool {
        let reserve = min(maxPerSecond / 3, max(1, maxPerSecond / 16))
        switch input {
        case .mouseUp, .keyUp:
            return shouldAllow(at: time)
        case .mouseDown, .keyDown:
            return shouldAllow(reserving: reserve, at: time)
        case .mouseMove, .scroll, nil:
            return shouldAllow(reserving: 2 * reserve, at: time)
        }
    }
}
