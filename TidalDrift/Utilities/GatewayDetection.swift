import Foundation
import SystemConfiguration

enum GatewayDetection {
    static func isLANInterface(_ name: String) -> Bool {
        let digits = name.utf8.dropFirst(2)
        return name.hasPrefix("en") && (1...10).contains(digits.count)
            && digits.allSatisfy { (48...57).contains($0) }
    }

    static func canonicalMAC(_ value: String) -> String? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6, parts.allSatisfy({ part in
            (1...2).contains(part.utf8.count) && part.utf8.allSatisfy {
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }
        }) else { return nil }
        let bytes = parts.compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 6, bytes[0] & 1 == 0, bytes.contains(where: { $0 != 0 }) else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// State keys describe the live IPv4 configuration of each service. In
    /// particular, these don't depend on which service owns the default route.
    static func systemRouters(addresses: [String: LocalLink.Subnet]) -> [String: [String]] {
        guard let store = SCDynamicStoreCreate(nil, "TidalDrift LAN gateway" as CFString, nil, nil),
              let states = SCDynamicStoreCopyMultiple(store, nil, ["State:/Network/Service/[^/]+/IPv4"] as CFArray)
                as? [String: [String: Any]] else { return [:] }
        var routers: [String: [String]] = [:]
        for key in states.keys.sorted() {
            guard let state = states[key],
                  let name = state[kSCPropInterfaceName as String] as? String, isLANInterface(name),
                  let link = addresses[name],
                  let assigned = state[kSCPropNetIPv4Addresses as String] as? [String], assigned.contains(link.address),
                  let router = state[kSCPropNetIPv4Router as String] as? String else { continue }
            if routers[name]?.contains(router) != true { routers[name, default: []].append(router) }
        }
        return routers
    }

    struct RouteTable {
        private let entries: [[Substring]]

        init(_ text: String) {
            entries = text.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }
        }

        var defaults: [(interface: String, gateway: String)] {
            entries.compactMap { row in
                guard row.count >= 4, row[0] == "default", isLANInterface(String(row[3])),
                      NetworkUtils.isLocalNetworkAddress(String(row[1])) else { return nil }
                return (String(row[3]), String(row[1]))
            }
        }

        func mac(for gateway: String, on interface: String) -> String? {
            for row in entries where row.count >= 4 && row[0] == gateway && row[3] == interface {
                if let mac = canonicalMAC(String(row[1])) { return mac }
            }
            return nil
        }
    }

    struct Candidate {
        let interface: String
        let gateway: String
        let link: LocalLink.Subnet

        var probeArguments: [String] {
            ["-n", "-c", "1", "-W", "350", "-t", "1", "-b", interface, "-S", link.address, gateway]
        }
    }

    static func candidates(
        addresses: [String: LocalLink.Subnet], routers: [String: [String]], table: RouteTable
    ) -> [Candidate] {
        let defaults = table.defaults
        let ordered = defaults.map(\.interface) + addresses.keys.sorted()
        var seen = Set<String>()
        return ordered.compactMap { name in
            guard isLANInterface(name), seen.insert(name).inserted, let link = addresses[name] else { return nil }
            let fallback = defaults.filter { $0.interface == name }.map(\.gateway)
            let configured = routers[name] ?? []
            // Prefer a default-router match if multiple live services share an interface.
            let preferred = fallback.filter { configured.contains($0) } + configured + fallback
            guard let ip = preferred.first(where: {
                NetworkUtils.isLocalNetworkAddress($0) && $0 != link.address && link.contains($0)
            }) else { return nil }
            return Candidate(interface: name, gateway: ip, link: link)
        }
    }

    static func routes(
        candidates: [Candidate], table: RouteTable, resolve: (Candidate) -> Void, recheck: () -> RouteTable
    ) -> [MetalRoute] {
        let missing = candidates.filter { table.mac(for: $0.gateway, on: $0.interface) == nil }
        missing.forEach(resolve)
        let refreshed = missing.isEmpty ? table : recheck()
        return candidates.compactMap { candidate in
            guard let mac = refreshed.mac(for: candidate.gateway, on: candidate.interface) else { return nil }
            let network = TrustedNetwork(gateway: candidate.gateway, mac: mac, mask: candidate.link.mask)
            return MetalRoute(network: network, source: candidate.link.address, interface: candidate.interface)
        }
    }

    static func routingTable() -> String {
        ShellExecutor.execute(executable: "/usr/sbin/netstat", arguments: ["-rn", "-f", "inet"], timeout: 2).output
    }

    static func resolve(_ candidate: Candidate) {
        ShellExecutor.execute(executable: "/sbin/ping", arguments: candidate.probeArguments, timeout: 1.5)
    }
}
