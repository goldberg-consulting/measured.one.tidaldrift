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

    struct LANOverrideToken: Equatable, Hashable {
        fileprivate let id = UUID()
    }

    private struct ScopedLANOverride {
        let token: LANOverrideToken
        let address: String
        let expectedLANInterface: String
        let expectedLANSource: String
    }

    private static let overrideLock = NSLock()
    private static var activeLANOverrides: [LANOverrideToken: ScopedLANOverride] = [:]

    /// Registers a scoped LAN override for a single connection attempt, pinned to the
    /// currently active same-subnet LAN interface and source IP. Moving to another LAN
    /// interface or IP automatically invalidates the override even before `endLANOverride` runs.
    @discardableResult
    static func beginLANOverride(
        for ip: String,
        interfaces: [Interface],
        routedSource: UInt32? = nil
    ) -> LANOverrideToken? {
        let normalized = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidIPv4(normalized),
              let lan = lanRoute(for: normalized, interfaces: interfaces, routedSource: routedSource)
        else { return nil }
        return registerLANOverride(for: normalized, pinnedTo: lan)
    }

    private static func registerLANOverride(for normalized: String, pinnedTo lan: Route) -> LANOverrideToken {
        let token = LANOverrideToken()
        let entry = ScopedLANOverride(
            token: token,
            address: normalized,
            expectedLANInterface: lan.interface,
            expectedLANSource: lan.source
        )
        overrideLock.lock()
        activeLANOverrides[token] = entry
        overrideLock.unlock()
        return token
    }

    static func endLANOverride(_ token: LANOverrideToken) {
        overrideLock.lock()
        activeLANOverrides.removeValue(forKey: token)
        overrideLock.unlock()
    }

    static func clearLANOverrides() {
        overrideLock.lock()
        activeLANOverrides.removeAll()
        overrideLock.unlock()
    }

    static func hasActiveLANOverride(for ip: String, interfaces: [Interface]) -> Bool {
        heldLANOverrides(for: ip).contains { isPinnedLANPresent($0, for: ip, interfaces: interfaces) }
    }

    private static func heldLANOverrides(for ip: String) -> [Route] {
        let normalized = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        overrideLock.lock()
        defer { overrideLock.unlock() }
        return activeLANOverrides.values.filter { $0.address == normalized }.map {
            Route(kind: .lan, interface: $0.expectedLANInterface, source: $0.expectedLANSource)
        }
    }

    private static func isPinnedLANPresent(_ lan: Route, for ip: String, interfaces: [Interface]) -> Bool {
        guard let peer = parseIPv4(ip), !interfaces.contains(where: { $0.address == peer }) else { return false }
        return interfaces.contains {
            $0.isLAN && $0.name == lan.interface && $0.dottedAddress == lan.source &&
            accepts(peer, local: $0.address, mask: $0.mask)
        }
    }

    /// The user's route choice for one connection attempt and the retries that continue it.
    /// A Connect over Wi-Fi choice is pinned to the address and local interface it was made on.
    /// Once that interface or its source IP is gone, the choice yields no route, so a retry
    /// fails and never moves to the VPN or to another network that reuses the same subnet.
    struct RouteChoice: Equatable {
        private struct WiFiPin: Equatable {
            let address: String
            let route: Route?
        }

        private let pin: WiFiPin?

        /// Follow the system's route. Every fresh manual, recent, or tapped connection uses this.
        static let automatic = RouteChoice(pin: nil)

        static func overWiFi(for ip: String, interfaces: [Interface], routedSource: UInt32? = nil) -> RouteChoice {
            let normalized = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            return RouteChoice(pin: WiFiPin(
                address: normalized,
                route: MobileLAN.lanRoute(for: normalized, interfaces: interfaces, routedSource: routedSource)
            ))
        }

        static func overWiFi(for ip: String) -> RouteChoice {
            let (interfaces, routed) = MobileLAN.networkSnapshot(for: ip)
            return overWiFi(for: ip, interfaces: interfaces, routedSource: routed)
        }

        var prefersLAN: Bool { pin != nil }

        /// Address a retry must use. A Wi-Fi choice only applies to the address it was made for.
        func retryAddress(suggested: String) -> String {
            pin?.address ?? suggested
        }

        func route(for ip: String, interfaces: [Interface], routedSource: UInt32? = nil) -> Route? {
            guard let pin else {
                return MobileLAN.route(for: ip, interfaces: interfaces, routedSource: routedSource, preferLAN: false)
            }
            guard ip.trimmingCharacters(in: .whitespacesAndNewlines) == pin.address,
                  let route = pin.route,
                  MobileLAN.isPinnedLANPresent(route, for: pin.address, interfaces: interfaces)
            else { return nil }
            return route
        }

        func route(for ip: String) -> Route? {
            let (interfaces, routed) = MobileLAN.networkSnapshot(for: ip)
            return route(for: ip, interfaces: interfaces, routedSource: routed)
        }

        /// Resolves the route for a starting session. A Wi-Fi choice also takes a scoped
        /// override so `MobileLAN.bind(_:to:)` honors it until `endLANOverride` is called.
        func startSession(for ip: String, interfaces: [Interface], routedSource: UInt32? = nil) -> SessionRoute {
            guard let route = route(for: ip, interfaces: interfaces, routedSource: routedSource) else {
                return .unavailable(prefersLAN
                    ? "Local Wi-Fi route to \(ip) is no longer available."
                    : "Join the same Wi-Fi subnet or connect your VPN to reach your Mac.")
            }
            guard let pin else { return .ready(route, token: nil) }
            return .ready(route, token: MobileLAN.registerLANOverride(for: pin.address, pinnedTo: route))
        }

        func startSession(for ip: String) -> SessionRoute {
            let (interfaces, routed) = MobileLAN.networkSnapshot(for: ip)
            return startSession(for: ip, interfaces: interfaces, routedSource: routed)
        }
    }

    enum SessionRoute: Equatable {
        case ready(Route, token: LANOverrideToken?)
        case unavailable(String)
    }

    private static func networkSnapshot(for ip: String) -> ([Interface], UInt32?) {
        guard let peer = parseIPv4(ip) else { return ([], nil) }
        let interfaces = currentInterfaces()
        guard !interfaces.isEmpty else { return ([], nil) }
        return (interfaces, kernelRouteSource(for: peer))
    }

    static func activeLANInterfaces(in interfaces: [Interface]) -> [Interface] {
        interfaces.filter(\.isLAN)
    }

    static func activeVPNInterfaces(in interfaces: [Interface]) -> [Interface] {
        interfaces.filter { $0.isVPN && isPrivateRoutable($0.address) }
    }

    static func activeVPNInterfaces() -> [Interface] {
        activeVPNInterfaces(in: currentInterfaces())
    }

    static var hasActiveLAN: Bool {
        !activeLANInterfaces(in: currentInterfaces()).isEmpty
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
    static func kernelRouteSource(for peer: UInt32, port: UInt16 = 5904) -> UInt32? {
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

    private static func sameSubnetLANRoute(
        for peer: UInt32,
        interfaces: [Interface],
        routedSource: UInt32? = nil
    ) -> Route? {
        if let routedSource,
           let lan = interfaces.first(where: {
               $0.isLAN && $0.address == routedSource && accepts(peer, local: $0.address, mask: $0.mask)
           }) {
            return Route(kind: .lan, interface: lan.name, source: lan.dottedAddress)
        }
        for iface in interfaces where iface.isLAN && accepts(peer, local: iface.address, mask: iface.mask) {
            return Route(kind: .lan, interface: iface.name, source: iface.dottedAddress)
        }
        return nil
    }

    static func lanRoute(
        for ip: String,
        interfaces: [Interface],
        routedSource: UInt32? = nil
    ) -> Route? {
        guard let peer = parseIPv4(ip) else { return nil }
        guard !interfaces.contains(where: { $0.address == peer }) else { return nil }
        return sameSubnetLANRoute(for: peer, interfaces: interfaces, routedSource: routedSource)
    }

    static func lanRoute(for ip: String) -> Route? {
        guard let peer = parseIPv4(ip) else { return nil }
        let interfaces = currentInterfaces()
        guard !interfaces.isEmpty else { return nil }
        return lanRoute(for: ip, interfaces: interfaces, routedSource: kernelRouteSource(for: peer))
    }

    static func hasOverlappingLANRoute(
        for ip: String,
        interfaces: [Interface],
        routedSource: UInt32? = nil
    ) -> Bool {
        guard lanRoute(for: ip, interfaces: interfaces, routedSource: routedSource) != nil,
              let defaultRoute = route(for: ip, interfaces: interfaces, routedSource: routedSource, preferLAN: false)
        else { return false }
        return defaultRoute.kind == .vpn
    }

    static func hasOverlappingLANRoute(for ip: String) -> Bool {
        guard let peer = parseIPv4(ip) else { return false }
        let interfaces = currentInterfaces()
        guard !interfaces.isEmpty else { return false }
        return hasOverlappingLANRoute(
            for: ip,
            interfaces: interfaces,
            routedSource: kernelRouteSource(for: peer)
        )
    }

    /// Lower rank is preferred when ordering discovered addresses:
    /// 0 = direct LAN route, 1 = same-subnet LAN address currently overlapped by VPN,
    /// 2 = off-subnet VPN route, nil = unroutable.
    static func routeRank(
        for ip: String,
        interfaces: [Interface],
        routedSource: UInt32? = nil,
        preferLAN: Bool = false
    ) -> Int? {
        guard let selected = route(for: ip, interfaces: interfaces, routedSource: routedSource, preferLAN: preferLAN) else {
            return nil
        }
        if selected.kind == .lan { return 0 }
        if lanRoute(for: ip, interfaces: interfaces, routedSource: routedSource) != nil { return 1 }
        return 2
    }

    static func routeRank(for ip: String) -> Int? {
        guard let peer = parseIPv4(ip) else { return nil }
        let interfaces = currentInterfaces()
        guard !interfaces.isEmpty else { return nil }
        return routeRank(
            for: ip,
            interfaces: interfaces,
            routedSource: kernelRouteSource(for: peer),
            preferLAN: false
        )
    }

    static func route(
        for ip: String,
        interfaces: [Interface],
        routedSource: UInt32? = nil,
        preferLAN: Bool = false
    ) -> Route? {
        guard let peer = parseIPv4(ip) else { return nil }
        guard !interfaces.contains(where: { $0.address == peer }) else { return nil }

        let vpns = activeVPNInterfaces(in: interfaces)

        // When the user explicitly chose Wi-Fi for an overlapping LAN device,
        // prefer the same-subnet LAN route over the kernel's VPN route.
        if preferLAN, let lan = sameSubnetLANRoute(for: peer, interfaces: interfaces, routedSource: routedSource) {
            return lan
        }

        // Respect an explicit kernel VPN route first (handles overlapping hotel Wi-Fi + VPN).
        if let routedSource, isPrivateRoutable(peer),
           let vpn = vpns.first(where: { $0.address == routedSource }) {
            return Route(kind: .vpn, interface: vpn.name, source: vpn.dottedAddress)
        }

        // Direct same-subnet LAN interface.
        if let lan = sameSubnetLANRoute(for: peer, interfaces: interfaces, routedSource: routedSource) {
            return lan
        }

        // If the kernel already resolved a non-VPN route for an off-subnet private address,
        // do not fabricate a VPN route.
        guard routedSource == nil else { return nil }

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
        let useLAN = hasActiveLANOverride(for: ip, interfaces: interfaces)
        return route(for: ip, interfaces: interfaces, routedSource: routed, preferLAN: useLAN)
    }

    /// Preference-independent route lookup for Share My Screen (main app sheet,
    /// iOS 27 ScreenCaptureKit sender, and iOS 17–26 ReplayKit broadcast extension).
    /// Always ignores any viewer-scoped LAN override so preflight validation matches
    /// the separate Broadcast Extension process identically.
    static func sharingRoute(
        for ip: String,
        interfaces: [Interface],
        routedSource: UInt32? = nil
    ) -> Route? {
        route(for: ip, interfaces: interfaces, routedSource: routedSource, preferLAN: false)
    }

    static func sharingRoute(for ip: String) -> Route? {
        guard let peer = parseIPv4(ip) else { return nil }
        let interfaces = currentInterfaces()
        guard !interfaces.isEmpty else { return nil }
        return sharingRoute(for: ip, interfaces: interfaces, routedSource: kernelRouteSource(for: peer))
    }

    static func source(for ip: String) -> String? {
        route(for: ip)?.source
    }

    enum RouteRecheck: Equatable {
        case unchanged
        case indeterminate
        case changed(reason: String)
    }

    /// Distinguishes a confirmed mid-session route change or interface loss from a
    /// transient failed kernel route probe (`routedSource == nil`) while the original
    /// interface and source IP are still present.
    static func recheckRoute(
        for ip: String,
        from initial: Route,
        interfaces: [Interface],
        routedSource: UInt32?,
        preferLAN: Bool = false
    ) -> RouteRecheck {
        guard let peer = parseIPv4(ip) else {
            return .changed(reason: routeChangeReason(from: initial, to: nil)!)
        }

        let initialPresent: Bool
        switch initial.kind {
        case .lan:
            initialPresent = interfaces.contains {
                $0.isLAN && $0.name == initial.interface && $0.dottedAddress == initial.source &&
                accepts(peer, local: $0.address, mask: $0.mask)
            }
        case .vpn:
            initialPresent = activeVPNInterfaces(in: interfaces).contains {
                $0.name == initial.interface && $0.dottedAddress == initial.source
            }
        }

        guard initialPresent else {
            let current = route(for: ip, interfaces: interfaces, routedSource: routedSource, preferLAN: preferLAN)
            return .changed(reason: routeChangeReason(from: initial, to: current) ?? (
                initial.kind == .vpn
                    ? "VPN connection lost. Reconnect once your VPN is back."
                    : "Local network connection lost. Reconnect once you’re back on Wi-Fi or Ethernet."
            ))
        }

        if initial.kind == .lan && preferLAN {
            return .unchanged
        }

        guard let routedSource else {
            if initial.kind == .lan && activeVPNInterfaces(in: interfaces).isEmpty {
                return .unchanged
            }
            return .indeterminate
        }

        let current = route(for: ip, interfaces: interfaces, routedSource: routedSource, preferLAN: preferLAN)
        if current == initial {
            return .unchanged
        }
        return .changed(reason: routeChangeReason(from: initial, to: current)!)
    }

    /// Tracks consecutive indeterminate kernel probes on a live session so a single
    /// transient probe failure does not disconnect a healthy stream while confirmed
    /// route changes and interface losses fail immediately.
    struct RouteMonitor {
        let initialRoute: Route
        let maxConsecutiveIndeterminate: Int
        private(set) var consecutiveIndeterminate = 0

        init(initialRoute: Route, maxConsecutiveIndeterminate: Int = 3) {
            self.initialRoute = initialRoute
            self.maxConsecutiveIndeterminate = max(1, maxConsecutiveIndeterminate)
        }

        mutating func evaluate(
            for ip: String,
            interfaces: [Interface],
            routedSource: UInt32?,
            preferLAN: Bool = false
        ) -> String? {
            switch MobileLAN.recheckRoute(
                for: ip,
                from: initialRoute,
                interfaces: interfaces,
                routedSource: routedSource,
                preferLAN: preferLAN
            ) {
            case .unchanged:
                consecutiveIndeterminate = 0
                return nil
            case .indeterminate:
                consecutiveIndeterminate += 1
                if consecutiveIndeterminate >= maxConsecutiveIndeterminate {
                    return initialRoute.kind == .vpn
                        ? "Could not confirm the VPN route (\(initialRoute.interface)). Reconnect to continue."
                        : "Could not confirm the local network route (\(initialRoute.interface)). Reconnect to continue."
                }
                return nil
            case .changed(let reason):
                consecutiveIndeterminate = 0
                return reason
            }
        }

        mutating func check(for ip: String, preferLAN: Bool = false) -> String? {
            let interfaces = MobileLAN.currentInterfaces()
            let routed = MobileLAN.parseIPv4(ip).flatMap { MobileLAN.kernelRouteSource(for: $0) }
            let effectivePreferLAN = preferLAN && MobileLAN.hasActiveLANOverride(for: ip, interfaces: interfaces)
            return evaluate(for: ip, interfaces: interfaces, routedSource: routed, preferLAN: effectivePreferLAN)
        }
    }

    /// Returns a clear user-facing disconnect reason if an active session's route is lost
    /// or changes kind, interface, or source address; returns `nil` when unchanged.
    static func routeChangeReason(from initial: Route, to current: Route?) -> String? {
        guard let current else {
            return initial.kind == .vpn
                ? "VPN connection lost. Reconnect once your VPN is back."
                : "Local network connection lost. Reconnect once you’re back on Wi-Fi or Ethernet."
        }
        guard current != initial else { return nil }
        if initial.kind != current.kind {
            switch (initial.kind, current.kind) {
            case (.lan, .vpn):
                return "Network route switched from local network (\(initial.interface)) to VPN (\(current.interface)). Reconnect to continue."
            case (.vpn, .lan):
                return "Network route switched from VPN (\(initial.interface)) to local network (\(current.interface)). Reconnect to continue."
            default:
                break
            }
        }
        if initial.interface != current.interface {
            return initial.kind == .vpn
                ? "VPN interface changed (\(initial.interface) → \(current.interface)). Reconnect to continue."
                : "Local network interface changed (\(initial.interface) → \(current.interface)). Reconnect to continue."
        }
        return initial.kind == .vpn
            ? "VPN address changed (\(initial.source) → \(current.source)). Reconnect to continue."
            : "Local IP address changed (\(initial.source) → \(current.source)). Reconnect to continue."
    }

    /// Returns the user-facing reason Share My Screen cannot continue, or `nil` when ready.
    /// Rejects VPN routes because the Mac receiver only accepts connections on the trusted LAN.
    static func shareBlockingReason(
        address: String,
        code: String,
        route: Route?,
        alphabet: String
    ) -> String? {
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAddress.isEmpty {
            return "Pick a Mac on your local network or enter its IPv4 address."
        }
        if !isValidIPv4(trimmedAddress) {
            return "Enter a valid IPv4 address (for example, 192.168.1.16)."
        }
        if !isPrivateRoutable(trimmedAddress) {
            return "Only local network IPv4 addresses are allowed."
        }
        if let route {
            if route.kind == .vpn {
                return "Share My Screen works on local Wi-Fi or Ethernet only, not over VPN. Disconnect your VPN or join your Mac’s local network."
            }
        } else {
            return "That address isn’t on your current Wi-Fi or Ethernet subnet. Join the same local network as your Mac."
        }

        let normalizedCode = code.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        if normalizedCode.isEmpty {
            return "Enter the 12-character one-time code shown on your Mac."
        }
        if !normalizedCode.allSatisfy({ alphabet.contains($0) }) {
            return "The code contains an invalid character (letters I, O and digits 0, 1 aren’t used)."
        }
        if normalizedCode.count < 12 {
            return "Enter all 12 characters of the one-time code (\(normalizedCode.count)/12)."
        }
        if normalizedCode.count > 12 {
            return "The one-time code must be 12 characters (\(normalizedCode.count) entered)."
        }
        return nil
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

    @discardableResult
    static func bind(
        _ params: NWParameters,
        to endpoint: NWEndpoint,
        interfaces: [Interface],
        routedSource: UInt32? = nil
    ) -> Bool {
        guard case .hostPort(.ipv4(let address), _) = endpoint else { return false }
        let bare = address.debugDescription.split(separator: "%", maxSplits: 1).first.map(String.init)
            ?? address.debugDescription
        // While a session holds an override, a socket reopened after a UDP failure stays on
        // the pinned LAN or is refused. It never falls back to the system route.
        let held = heldLANOverrides(for: bare)
        let selected = held.isEmpty
            ? route(for: bare, interfaces: interfaces, routedSource: routedSource)
            : held.first { isPinnedLANPresent($0, for: bare, interfaces: interfaces) }
        guard let selected else { return false }
        return bind(params, to: endpoint, route: selected)
    }

    static func bind(_ params: NWParameters, to endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(.ipv4(let address), _) = endpoint else { return false }
        let bare = address.debugDescription.split(separator: "%", maxSplits: 1).first.map(String.init)
            ?? address.debugDescription
        let (interfaces, routed) = networkSnapshot(for: bare)
        guard !interfaces.isEmpty else { return false }
        return bind(params, to: endpoint, interfaces: interfaces, routedSource: routed)
    }
}
