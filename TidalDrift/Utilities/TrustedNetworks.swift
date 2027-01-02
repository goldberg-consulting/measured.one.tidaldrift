import Foundation
import Network
import Combine
import CoreWLAN
import CoreLocation

struct TrustedNetwork: Codable, Equatable, Hashable {
    let gateway: String
    let mac: String
    let mask: String
    var vpn: String?
    var name: String?
    var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? gateway }

    var lan: LocalLink.Subnet { .init(address: gateway, mask: mask) }

    static func vpnRange(_ value: String) -> LocalLink.Subnet? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = Int(parts[1]), (16...32).contains(prefix) else { return nil }
        let base = String(parts[0])
        var ip = in_addr()
        guard inet_pton(AF_INET, base, &ip) == 1 else { return nil }
        let addr = UInt32(bigEndian: ip.s_addr)
        let isCGNAT = (addr & 0xffc00000) == 0x64400000
        let isPrivate = (NetworkUtils.isLocalNetworkAddress(base) && !base.hasPrefix("169.254.")) || isCGNAT
        let mask = UInt32.max << (32 - prefix)
        guard isPrivate, addr & ~mask == 0 else { return nil }
        let dotted = [24, 16, 8, 0].map { String((mask >> $0) & 255) }.joined(separator: ".")
        return .init(address: base, mask: dotted)
    }

    func acceptsVPN(_ value: String) -> Bool {
        guard let range = Self.vpnRange(value) else { return false }
        return !lan.contains(range.address) && !range.contains(gateway)
    }

    func matches(_ other: Self) -> Bool {
        gateway == other.gateway && mac == other.mac && mask == other.mask
    }
}

struct MetalRoute: Equatable {
    var network: TrustedNetwork
    let source: String
    let interface: String
    var additionalSources: [String] = []
    var tunnel: Bool { interface.hasPrefix("utun") }

    /// Every local IPv4 address attached to this same trusted gateway.
    /// The primary `source` comes first; additional `en*` interfaces sharing
    /// the gateway fingerprint follow so multi-homed Macs accept Metal traffic
    /// on both Ethernet and Wi-Fi without opening sockets on untrusted networks.
    var listenerSources: [String] {
        var seen: Set<String> = [source]
        var result = [source]
        for candidate in additionalSources where seen.insert(candidate).inserted {
            result.append(candidate)
        }
        return result
    }

    func allows(_ peer: String) -> Bool {
        if network.lan.contains(peer) { return true }
        return !tunnel && network.vpn.flatMap(TrustedNetwork.vpnRange)?.contains(peer) == true
    }

    func bind(_ params: NWParameters, listener: Bool, port: NWEndpoint.Port = .any, source: String? = nil) {
        LocalLink.restrict(params, listener: listener, routed: tunnel || network.vpn != nil)
        if !tunnel { params.prohibitedInterfaceTypes = [.other, .cellular] }
        params.requiredLocalEndpoint = .hostPort(host: .init(source ?? self.source), port: port)
    }
}

/// Group only identical gateway fingerprints. Names never grant access.
struct DetectedLAN: Identifiable, Equatable {
    let network: TrustedNetwork
    var names: [String] = []
    var wifi = false
    var ethernet = false
    var id: TrustedNetwork { network }

    var media: String {
        [wifi ? "Wi-Fi" : nil, ethernet ? "Ethernet" : nil].compactMap { $0 }.joined(separator: " + ")
    }

    var title: String {
        names.isEmpty ? "\(media) · \(network.gateway)" : names.joined(separator: " / ")
    }

    var profile: TrustedNetwork {
        var value = network
        value.name = names.first
        return value
    }
}

struct NetworkInventory: Equatable {
    var wifiInterfaces: Set<String> = []
    var ssids: [String: String] = [:]

    var networks: [DetectedLAN] {
        var groups: [DetectedLAN] = []
        for link in home {
            if !groups.contains(where: { $0.network.matches(link.network) }) {
                groups.append(DetectedLAN(network: link.network))
            }
            guard let i = groups.firstIndex(where: { $0.network.matches(link.network) }) else { continue }
            if wifiInterfaces.contains(link.interface) {
                groups[i].wifi = true
                guard let raw = ssids[link.interface] else { continue }
                let name = raw.components(separatedBy: .controlCharacters).joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty && !groups[i].names.contains(name) { groups[i].names.append(name) }
            } else {
                groups[i].ethernet = true
            }
        }
        return groups
    }

    var home: [MetalRoute] = []
    var tunnels: [String: String] = [:]
    var routes: [String: String] = [:]

    /// True when no LAN gateway is reachable (e.g. Wi-Fi disassociated during
    /// sleep/wake or DHCP/ARP still settling) rather than attached to an
    /// untrusted LAN gateway.
    var isOffline: Bool { home.isEmpty }

    func profileForTrust(_ selection: DetectedLAN, saved: [TrustedNetwork]) -> TrustedNetwork? {
        guard networks.contains(selection),
              !saved.contains(where: { $0.matches(selection.network) }) else { return nil }
        return selection.profile
    }

    func select(_ saved: [TrustedNetwork]) -> MetalRoute? {
        for link in home {
            if let known = saved.first(where: { $0.matches(link.network) }) {
                var extras: [String] = []
                for other in home where other.network.matches(known) && other.source != link.source {
                    if !extras.contains(other.source) { extras.append(other.source) }
                }
                return MetalRoute(
                    network: known,
                    source: link.source,
                    interface: link.interface,
                    additionalSources: extras
                )
            }
        }
        for known in saved {
            guard let pool = known.vpn, known.acceptsVPN(pool), let vpn = TrustedNetwork.vpnRange(pool),
                  let name = routes[known.gateway], name.hasPrefix("utun"),
                  let ip = tunnels[name], vpn.contains(ip) else { continue }
            return MetalRoute(network: known, source: ip, interface: name)
        }
        return nil
    }

    static func gateways(table: String) -> [(String, String, String)] {
        let routes = GatewayDetection.RouteTable(table)
        return routes.defaults.compactMap { name, gateway in
            routes.mac(for: gateway, on: name).map { (name, gateway, $0) }
        }
    }

    static func read(_ saved: [TrustedNetwork], routingTable: String? = nil) -> Self {
        var result = Self()
        let addresses = LocalLink.addresses()
        let table = GatewayDetection.RouteTable(routingTable ?? GatewayDetection.routingTable())
        let routers = routingTable == nil ? GatewayDetection.systemRouters(addresses: addresses) : [:]
        let candidates = GatewayDetection.candidates(addresses: addresses, routers: routers, table: table)
        result.home = GatewayDetection.routes(
            candidates: candidates, table: table,
            resolve: { if routingTable == nil { GatewayDetection.resolve($0) } },
            recheck: { routingTable == nil ? GatewayDetection.RouteTable(GatewayDetection.routingTable()) : table }
        )
        for wifi in CWWiFiClient.shared().interfaces() ?? [] {
            guard let name = wifi.interfaceName, addresses[name] != nil else { continue }
            result.wifiInterfaces.insert(name)
            result.ssids[name] = wifi.ssid()
        }
        result.tunnels = addresses.filter { $0.key.hasPrefix("utun") }.mapValues(\.address)
        for network in saved where network.vpn != nil && !result.tunnels.isEmpty {
            guard NetworkUtils.isLocalNetworkAddress(network.gateway) else { continue }
            let output = ShellExecutor.execute(executable: "/sbin/route", arguments: ["-n", "get", network.gateway], timeout: 2).output
            for row in output.split(separator: "\n") {
                let fields = row.split(whereSeparator: \.isWhitespace)
                if fields.count == 2 && fields[0] == "interface:" {
                    result.routes[network.gateway] = String(fields[1])
                }
            }
        }
        return result
    }
}

final class MetalTrust {
    static let shared = MetalTrust()
    private let lock = NSLock()
    private var route: MetalRoute?
    var current: MetalRoute? { lock.withLock { route } }

    func update(_ value: MetalRoute?) {
        // Transport consumers compare entire snapshots. A display label is not
        // part of routing trust; retain it only in the observable UI model.
        var snapshot = value
        snapshot?.network.name = nil
        lock.withLock { route = snapshot }
    }
}

@MainActor
final class TrustedNetworks: ObservableObject {
    enum TrustChange: Equatable {
        case unchanged
        case interfacesChanged
        case temporarilyOffline
        case trustedRestored
        case trustRevoked
    }

    static let shared = TrustedNetworks()
    private let key = "trustedMetalNetworks.v1"
    private let defaults: UserDefaults
    private let monitorChanges: Bool
    private let updateGlobalTrust: Bool
    private let onTrustChange: (TrustChange) -> Void
    @Published private(set) var checking = false
    @Published private(set) var saved: [TrustedNetwork] = []
    @Published private(set) var inventory = NetworkInventory()
    @Published private(set) var active: MetalRoute?
    /// Last active trusted route when the link transiently went offline (no LAN
    /// gateway during sleep/wake). Cleared on restore, untrusted network, or
    /// explicit revocation.
    private(set) var suspendedRoute: MetalRoute?
    private let monitor = NWPathMonitor()
    private var revision = 0
    private var polling: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        monitorChanges: Bool = true,
        updateGlobalTrust: Bool = true,
        onTrustChange: ((TrustChange) -> Void)? = nil
    ) {
        self.defaults = defaults
        self.monitorChanges = monitorChanges
        self.updateGlobalTrust = updateGlobalTrust
        self.onTrustChange = onTrustChange ?? { change in
            switch change {
            case .unchanged:
                break
            case .interfacesChanged:
                LocalCastService.shared.trustedInterfacesChanged()
            case .temporarilyOffline:
                LocalCastService.shared.trustSuspendedOffline()
            case .trustedRestored:
                LocalCastService.shared.trustedNetworkRestored()
            case .trustRevoked:
                LocalCastService.shared.trustChanged()
            }
        }
        if let data = defaults.data(forKey: key) {
            saved = (try? JSONDecoder().decode([TrustedNetwork].self, from: data)) ?? []
        }
        guard monitorChanges else { return }
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
        monitor.start(queue: DispatchQueue(label: "TidalDrift.trust"))
    }

    func save(_ network: TrustedNetwork, remove: Bool = false) {
        saved.removeAll { $0.matches(network) }
        if !remove { saved.append(network) }
        defaults.set(try? JSONEncoder().encode(saved), forKey: key)
        revision += 1
        if let active, active.network.matches(network) {
            apply(nil, inventory: inventory, explicitRevocation: true)
        } else if let suspendedRoute, suspendedRoute.network.matches(network) {
            apply(nil, inventory: inventory, explicitRevocation: true)
        }
        if monitorChanges { Task { await refresh() } }
    }

    /// A rename is cosmetic. Mutate the latest matching saved profile rather
    /// than writing settings from the row's possibly stale copy.
    func rename(_ network: TrustedNetwork, to name: String) {
        guard let index = saved.firstIndex(where: { $0.matches(network) }) else { return }
        let label = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        let newName = label.isEmpty ? nil : label
        guard saved[index].name != newName else { return }
        saved[index].name = newName
        let renamed = saved[index]
        defaults.set(try? JSONEncoder().encode(saved), forKey: key)
        if var active, active.network.matches(renamed) {
            active.network.name = newName
            setActiveRoute(active)
        }
        if suspendedRoute?.network.matches(renamed) == true {
            suspendedRoute?.network.name = newName
        }
    }

    func trust(_ selected: DetectedLAN) {
        guard !checking else { return }
        checking = true
        Task {
            await refresh()
            guard let profile = inventory.profileForTrust(selected, saved: saved) else { return }
            save(profile)
        }
    }

    func refreshForMenu() {
        checking = true
        Task { await refresh() }
    }

    func refresh() async {
        let version = revision
        let profiles = saved
        let next = await Task.detached { NetworkInventory.read(profiles) }.value
        guard version == revision else { return }
        revision += 1
        checking = false
        inventory = next
        apply(next.select(saved), inventory: next)
    }

    @discardableResult
    func apply(inventory next: NetworkInventory, explicitRevocation: Bool = false) -> TrustChange {
        inventory = next
        let route = explicitRevocation ? nil : next.select(saved)
        return apply(route, inventory: next, explicitRevocation: explicitRevocation)
    }

    private func setActiveRoute(_ route: MetalRoute?) {
        guard route != active else { return }
        if updateGlobalTrust { MetalTrust.shared.update(route) }
        active = route
    }

    private func classifyActiveTransition(previous: MetalRoute?, next: MetalRoute) -> TrustChange {
        if let previous {
            suspendedRoute = nil
            let same = next.network.matches(previous.network) && next.tunnel == previous.tunnel
            return same ? .interfacesChanged : .trustRevoked
        }
        guard let suspended = suspendedRoute else { return .unchanged }
        suspendedRoute = nil
        let same = next.network.matches(suspended.network) && next.tunnel == suspended.tunnel
        return same ? .trustedRestored : .trustRevoked
    }

    private func classifyNilTransition(previous: MetalRoute?, inventory currentInventory: NetworkInventory) -> TrustChange {
        if let previous {
            if currentInventory.isOffline {
                suspendedRoute = previous
                return .temporarilyOffline
            }
            suspendedRoute = nil
            return .trustRevoked
        }
        guard suspendedRoute != nil, !currentInventory.isOffline else { return .unchanged }
        suspendedRoute = nil
        return .trustRevoked
    }

    @discardableResult
    private func apply(
        _ route: MetalRoute?,
        inventory currentInventory: NetworkInventory,
        explicitRevocation: Bool = false
    ) -> TrustChange {
        let previous = active
        let change: TrustChange

        if explicitRevocation {
            let hadTrust = previous != nil || suspendedRoute != nil
            suspendedRoute = nil
            setActiveRoute(route)
            change = hadTrust ? .trustRevoked : .unchanged
        } else if let route {
            if route == previous {
                suspendedRoute = nil
                change = .unchanged
            } else {
                setActiveRoute(route)
                change = classifyActiveTransition(previous: previous, next: route)
            }
        } else {
            setActiveRoute(nil)
            change = classifyNilTransition(previous: previous, inventory: currentInventory)
        }

        if change != .unchanged {
            onTrustChange(change)
        }
        return change
    }

    func requireTrust() async throws {
        await refresh()
        try requireCurrentTrust()
    }

    func requireCurrentTrust() throws {
        guard active != nil else {
            throw LocalCastError.connectionFailed("LocalCast is blocked on this network. Trust this network in the menu bar or Settings → Security.")
        }
        if polling == nil {
            polling = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(10))
                    guard LocalCastService.shared.hasMetalActivity else { break }
                    await refresh()
                }
                polling = nil
            }
        }
    }
}

/// Request permission only on a direct click. No location updates are started.
@MainActor
final class WiFiNamePermission: NSObject, CLLocationManagerDelegate, ObservableObject {
    private let manager = CLLocationManager()
    @Published private(set) var denied = false

    override init() {
        super.init()
        manager.delegate = self
    }

    func request() {
        manager.requestWhenInUseAuthorization()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            let status = self.manager.authorizationStatus
            self.denied = status == .denied || status == .restricted
            if status != .notDetermined { await TrustedNetworks.shared.refresh() }
        }
    }
}
