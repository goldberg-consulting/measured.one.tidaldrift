import Foundation

/// Plain-text diagnostics for the clipboard. Built from a fixed list of
/// fields; free text is redacted, and network names and MAC addresses are left out.
struct NetworkCheckReport {
    var appVersion: String
    var systemVersion: String
    var date: Date
    var input: NetworkCheckInput
    var peerBeaconActive: Bool
    var permission: NetworkCheckPermission
    var udpError: NetworkCheckUDPError?

    var text: String {
        let stamp = ISO8601DateFormatter()
        var lines = [
            "TidalDrift Network Check",
            "Time: \(stamp.string(from: date))",
            "App: \(Self.clean(appVersion))",
            "macOS: \(Self.clean(systemVersion))",
            "LocalCast host: \(hostState)",
            "Trusted network: \(trustState)"
        ]
        let codes = NetworkCheckStatus.evaluate(input).map(\.code)
        lines.append("Status: \(codes.isEmpty ? "ok" : codes.joined(separator: ", "))")
        if let error = input.hostingError, !error.isEmpty {
            lines.append("Hosting error: \(Self.clean(error))")
        }
        lines.append(contentsOf: linkLines)
        lines.append("LocalCast Bonjour: \(NetworkCheckBonjourState(input).summary)")
        lines.append("Peer discovery beacon: \(peerBeaconActive ? "Active" : "Off")")
        lines.append("Local Network permission: \(permission.summary)")
        if let udpError {
            lines.append("Last UDP send error: \(udpError.message) (errno \(udpError.code)) at "
                + "\(stamp.string(from: udpError.date)), \(udpError.count) since launch")
        } else {
            lines.append("Last UDP send error: None")
        }
        return lines.joined(separator: "\n")
    }

    private var hostState: String {
        if input.isHosting { return "On" }
        if input.isRecoveringHosting { return "Paused, waiting to resume" }
        return input.isStartingHosting ? "Starting" : "Off"
    }

    private var trustState: String {
        guard let route = input.trustedRoute else {
            return input.hasDetectedLAN ? "Not trusted" : "Not verified"
        }
        return "\(Self.clean(route.interface)) \(Self.address(route.source))\(route.tunnel ? " (VPN)" : "")"
    }

    private var linkLines: [String] {
        guard let inspection = input.inspection else { return ["Interfaces: Not inspected"] }
        var lines = inspection.links.isEmpty ? ["Interfaces: No Wi-Fi or Ethernet"] : []
        for link in inspection.links {
            let gateway = link.gateway.map { Self.address($0) + (link.gatewayResolved ? "" : " (unresolved)") } ?? "not found"
            lines.append("Interface \(Self.clean(link.interface)) (\(link.kind.label)): \(Self.address(link.address)), "
                + "subnet \(link.subnet), gateway \(gateway), route \(link.routeSummary)")
        }
        let tunnels = inspection.tunnelInterfaces.map(Self.clean).joined(separator: ", ")
        lines.append("VPN interfaces: \(tunnels.isEmpty ? "None" : tunnels)")
        lines.append("Default route through VPN: \(inspection.tunnelCarriesDefaultRoute ? "Yes" : "No")")
        return lines
    }

    private static func address(_ value: String) -> String {
        NetworkCheckIPv4.parse(value) == nil ? "invalid" : value
    }

    private static let redactions: [(String, String)] = [
        (#"-----BEGIN[\s\S]*?(-----END[^-]*-----|$)"#, "[redacted]"),
        (#"(?i)\b([a-z][a-z0-9+.-]*://)[^\s/@]+@"#, "$1[redacted]@"),
        (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"#, "$1 [redacted]"),
        (#"(?i)\b([\w-]*(?:password|passphrase|passwd|pwd|secret|token|key|credential|code|auth)[\w-]*)\s*["']?\s*(?:=|:|\bis\b)\s*("[^"]*"|'[^']*'|\S+)"#,
         "$1=[redacted]"),
        (#"(?i)\b(?:[0-9a-f]{1,2}:){5}[0-9a-f]{1,2}\b"#, "[mac]"),
        (#"/Users/[^/\s]+"#, "/Users/[user]"),
        (#"\b[A-Fa-f0-9]{24,}\b"#, "[redacted]"),
        (#"[A-Za-z0-9+/_-]{32,}={0,2}"#, "[redacted]")
    ]

    static func clean(_ value: String) -> String {
        var text = value
        for (pattern, replacement) in redactions {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        text = text.components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return text.count > 300 ? String(text.prefix(300)) + "…" : text
    }
}

extension NetworkCheckLink {
    var routeSummary: String {
        switch subnetRoute {
        case .direct: return "Direct over \(interface)"
        case .tunnel(let name): return "Through VPN (\(name))"
        case .other(let name): return "Through \(name)"
        case .unknown: return "Unknown"
        }
    }
}
