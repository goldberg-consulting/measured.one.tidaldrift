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
    /// Route continuous pointer/scroll traffic through a smooth 50 ms token
    /// bucket and discrete clicks/keystrokes through an independent bucket so
    /// high-polling mice and 120 Hz trackpads never suffer 800 ms blackouts or
    /// starve clicks and key releases.
    func shouldAllow(_ input: InputInjector.RemoteInput?, at time: TimeInterval? = nil) -> Bool {
        switch input {
        case .mouseUp, .keyUp:
            return shouldAllowDiscrete(isRelease: true, at: time)
        case .mouseDown, .keyDown:
            return shouldAllowDiscrete(isRelease: false, at: time)
        case .mouseMove, .mouseDragged, .scroll, nil:
            return shouldAllowContinuous(at: time)
        }
    }
}

/// Drops stale out-of-order `.mouseMove` and `.mouseDragged` datagrams so a
/// delayed pre-click or mid-drag packet can never yank the host cursor
/// backward or turn into a spurious drag after a triple-sent `mouseDown` or
/// `mouseUp` already landed. Discrete button/key events are never dropped;
/// `mouseDown`/`mouseUp` advance the pointer watermark because they carry
/// authoritative pointer coordinates.
struct HostPointerSequencer {
    private var lastPointerSequence: UInt32?

    mutating func shouldAccept(_ input: InputInjector.RemoteInput, sequenceNumber: UInt32) -> Bool {
        guard sequenceNumber != 0 else { return true }
        switch input {
        case .mouseMove, .mouseDragged:
            if let last = lastPointerSequence, Int32(bitPattern: sequenceNumber &- last) <= 0 {
                return false
            }
            lastPointerSequence = sequenceNumber
            return true
        case .mouseDown, .mouseUp:
            if let last = lastPointerSequence {
                if Int32(bitPattern: sequenceNumber &- last) > 0 {
                    lastPointerSequence = sequenceNumber
                }
            } else {
                lastPointerSequence = sequenceNumber
            }
            return true
        case .keyDown, .keyUp, .scroll:
            return true
        }
    }

    mutating func reset() {
        lastPointerSequence = nil
    }
}
