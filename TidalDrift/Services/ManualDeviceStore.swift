import Foundation

/// A saved IP is a user-selected destination, not a discovery identity. Never
/// inherit a peer ID, credentials, trust, hostname or adapters from Bonjour.
struct ManualDevice: Codable {
    static let choices: [DiscoveredDevice.ServiceType] = [.screenSharing, .localCast, .fileSharing, .ssh]

    let id: UUID
    let name: String
    let address: String
    let port: Int
    let services: Set<DiscoveredDevice.ServiceType>
    var lastSeen: Date?

    var valid: Bool {
        !name.isEmpty && NetworkUtils.isValidIPAddress(address) && (1...65535).contains(port) &&
            !services.isEmpty && services.isSubset(of: Self.choices)
    }

    var device: DiscoveredDevice {
        DiscoveredDevice(id: id, name: name, hostname: address, ipAddress: address, services: services,
                         lastSeen: lastSeen ?? .distantPast, savedCredentialRef: "ip-\(address)", port: port)
    }

    /// TCP readiness is evidence of an awake computer, never a successful
    /// LocalCast handshake. Like Wake on LAN, use an optional VNC response
    /// for a LocalCast-only device. Never open a viewer or send credentials.
    func statusPorts(sshEnabled: Bool) -> [Int] {
        var ports: [Int] = []
        if services.contains(.screenSharing) { ports.append(port) }
        if services.contains(.fileSharing) { ports.append(445) }
        if sshEnabled && services.contains(.ssh) { ports.append(22) }
        if ports.isEmpty && services.contains(.localCast) { ports.append(5900) }
        return ports
    }
}

/// Main-thread owned alongside the published list. Changes to the discovery
/// cache (including a full rescan) cannot delete or retarget a manual record.
struct ManualDeviceStore {
    private static let key = "com.tidaldrift.manualDevices.v1"
    private let defaults: UserDefaults
    private(set) var entries: [String: ManualDevice] = [:]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode([ManualDevice].self, from: data) else { return }
        for entry in saved where entry.valid { entries[entry.address] = entry }
    }

    mutating func migrate(_ device: DiscoveredDevice) {
        guard device.isManualDevice, entries[device.ipAddress] == nil else { return }
        // Older releases saved a manual IP in the transient cache. Keep
        // its UUID and address-based credential reference across migration.
        let services = device.services.intersection(ManualDevice.choices)
        save(ManualDevice(id: device.id, name: device.name, address: device.ipAddress, port: device.port,
                          services: services.isEmpty ? [.screenSharing] : services, lastSeen: device.lastSeen))
    }

    mutating func save(_ entry: ManualDevice) {
        guard entry.valid else { return }
        entries[entry.address] = entry
        persist()
    }

    mutating func remove(_ address: String) {
        entries[address] = nil
        persist()
    }

    mutating func removeAll() {
        entries.removeAll()
        defaults.removeObject(forKey: Self.key)
    }

    mutating func confirm(_ entry: ManualDevice) {
        guard entries[entry.address]?.id == entry.id else { return }
        entries[entry.address]?.lastSeen = Date()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(Array(entries.values)) {
            defaults.set(data, forKey: Self.key)
        }
    }

    func presenting(_ discovered: [DiscoveredDevice]) -> [DiscoveredDevice] {
        // Hide duplicate anonymous scan results, not named identities whose
        // credentials and authentication state must remain independent.
        let visible = discovered.filter {
            entries[$0.ipAddress] == nil || $0.isTidalDriftPeer || !$0.name.hasPrefix("Mac at ")
        }
        return (visible + entries.values.map(\.device)).sorted { first, second in
            if first.isTidalDriftPeer != second.isTidalDriftPeer { return first.isTidalDriftPeer }
            return first.displayName.localizedCaseInsensitiveCompare(second.displayName) == .orderedAscending
        }
    }
}
