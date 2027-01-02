import Foundation

/// Snapshot of existing hosting and trust state plus route inspection.
struct NetworkCheckInput: Equatable {
    var isHosting = false
    var isStartingHosting = false
    var isRecoveringHosting = false
    var isAdvertisementRegistered = false
    /// How long hosting has run without a confirmed Bonjour registration.
    var unregisteredDuration: TimeInterval = 0
    var hostingError: String?
    var advertisementFailureWarning = ""
    var trustedRoute: MetalRoute?
    var hasDetectedLAN = false
    var waitingNetworkName: String?
    /// Nil until the first route inspection finishes.
    var inspection: NetworkCheckInspection?
}

enum NetworkCheckBonjourState: Equatable {
    case off, registering, registered, failed

    /// Longer than two watchdog intervals, so the normal registration delay
    /// never reads as a failure.
    static let failureThreshold: TimeInterval = 12

    init(_ input: NetworkCheckInput) {
        guard input.isHosting else { self = .off; return }
        if input.isAdvertisementRegistered {
            self = .registered
        } else if (!input.advertisementFailureWarning.isEmpty && input.hostingError == input.advertisementFailureWarning)
                    || input.unregisteredDuration >= Self.failureThreshold {
            self = .failed
        } else {
            self = .registering
        }
    }

    var summary: String {
        switch self {
        case .off: return "Off while LocalCast Host is off"
        case .registering: return "Registering…"
        case .registered: return "Registered"
        case .failed: return "Failed to register"
        }
    }
}

enum NetworkCheckStatus: Equatable, Identifiable {
    case noLAN
    case gatewayNotFound(vpnActive: Bool)
    case subnetThroughTunnel(interface: String)
    case waitingForNetwork(name: String?)
    case resuming(name: String)
    case hostingError(String)
    case bonjourFailed

    var id: String { code }

    /// Stable identifier for copied diagnostics.
    var code: String {
        switch self {
        case .noLAN: return "no-lan"
        case .gatewayNotFound: return "gateway-not-found"
        case .subnetThroughTunnel: return "subnet-through-tunnel"
        case .waitingForNetwork: return "waiting-for-network"
        case .resuming: return "resuming"
        case .hostingError: return "hosting-error"
        case .bonjourFailed: return "bonjour-failed"
        }
    }

    var title: String {
        switch self {
        case .noLAN: return "No Wi-Fi or Ethernet connection"
        case .gatewayNotFound: return "Can’t find this network’s router"
        case .subnetThroughTunnel: return "VPN is routing your local network"
        case .waitingForNetwork(let name): return "Paused, waiting for \(name ?? "a trusted network")"
        case .resuming(let name): return "Resuming hosting on \(name)…"
        case .hostingError: return "LocalCast Host ran into a problem"
        case .bonjourFailed: return "Hosting, but not visible to nearby devices"
        }
    }

    var detail: String {
        switch self {
        case .noLAN:
            return "Connect to Wi-Fi or Ethernet to host or connect."
        case .gatewayNotFound(let vpnActive):
            return vpnActive
                ? "Hosting is blocked. Your VPN may be hiding the router. Check its local network setting."
                : "Hosting is blocked until the router responds. Retry in a moment."
        case .subnetThroughTunnel:
            return "Allow local network access in your VPN app."
        case .waitingForNetwork:
            return "Hosting starts again when the network is back."
        case .resuming:
            return "The trusted network is available again."
        case .hostingError(let message):
            return message
        case .bonjourFailed:
            return "Bonjour registration failed. Other devices can still connect by IP address."
        }
    }

    var symbol: String {
        switch self {
        case .noLAN: return "wifi.slash"
        case .gatewayNotFound: return "shield.slash"
        case .subnetThroughTunnel: return "network.badge.shield.half.filled"
        case .waitingForNetwork: return "pause.circle"
        case .resuming: return "arrow.clockwise.circle"
        case .hostingError: return "exclamationmark.triangle"
        case .bonjourFailed: return "eye.slash"
        }
    }

    var isRecovery: Bool {
        switch self {
        case .waitingForNetwork, .resuming: return true
        default: return false
        }
    }

    /// Every condition worth showing, most relevant first.
    static func evaluate(_ input: NetworkCheckInput) -> [NetworkCheckStatus] {
        var result: [NetworkCheckStatus] = []
        let recovering = input.isRecoveringHosting && !input.isHosting
        if recovering {
            if let route = input.trustedRoute {
                result.append(.resuming(name: route.network.displayName))
            } else {
                result.append(.waitingForNetwork(name: input.waitingNetworkName))
            }
        }
        if let link = linkStatus(input) { result.append(link) }
        if NetworkCheckBonjourState(input) == .failed { result.append(.bonjourFailed) }
        if let error = input.hostingError?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty,
           error != input.advertisementFailureWarning {
            // A retry that failed for lack of trust repeats what the rows above say.
            let repeatsBlock = input.trustedRoute == nil && !result.isEmpty && isTrustBlock(error)
            if !repeatsBlock { result.append(.hostingError(error)) }
        }
        return result
    }

    static func isTrustBlock(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("blocked on this network") || lower.contains("no trusted")
    }

    private static func linkStatus(_ input: NetworkCheckInput) -> NetworkCheckStatus? {
        guard let inspection = input.inspection else { return nil }
        if let route = input.trustedRoute {
            // The opt-in VPN route is expected to use its tunnel.
            guard !route.tunnel else { return nil }
            return inspection.links.first { $0.interface == route.interface }?.tunnelInterface
                .map { .subnetThroughTunnel(interface: $0) }
        }
        if input.hasDetectedLAN {
            guard let tunnel = inspection.links.first?.tunnelInterface else { return nil }
            return .subnetThroughTunnel(interface: tunnel)
        }
        guard !inspection.links.isEmpty else { return .noLAN }
        if let tunnel = inspection.links.lazy.compactMap(\.tunnelInterface).first {
            return .subnetThroughTunnel(interface: tunnel)
        }
        return .gatewayNotFound(vpnActive: inspection.tunnelCarriesDefaultRoute || !inspection.tunnelInterfaces.isEmpty)
    }

    /// Name of the network that paused hosting is waiting for.
    static func waitingName(suspended: MetalRoute?, saved: [TrustedNetwork]) -> String? {
        if let suspended {
            return (saved.first { $0.matches(suspended.network) } ?? suspended.network).displayName
        }
        switch saved.count {
        case 0: return nil
        case 1: return saved[0].displayName
        default: return "\(saved[0].displayName) or another trusted network"
        }
    }
}

enum NetworkCheckAddress {
    static let unknown = "Unknown"

    /// Prefers the trusted LocalCast address while this Mac still holds it.
    static func preferred(trusted: String?, available: [DeviceNetworkAddress]) -> String {
        if let trusted, available.contains(where: { $0.address == trusted }) { return trusted }
        return available.first { $0.kind != .other }?.address ?? unknown
    }

    static func isCopyable(_ address: String) -> Bool {
        NetworkCheckIPv4.parse(address) != nil
    }
}
