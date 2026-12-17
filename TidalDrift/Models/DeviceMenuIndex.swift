import Foundation

/// Menu preferences change ordering only. They never affect trust, route
/// selection or credential lookup, even if a peer changes its address.
struct DeviceMenuIndex {
    private var pinned: Set<String>

    init(data: Data = Data()) {
        pinned = (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    var data: Data { (try? JSONEncoder().encode(pinned.sorted())) ?? Data() }

    func isPinned(_ device: DiscoveredDevice) -> Bool {
        pinned.contains(device.identityKey)
    }

    mutating func toggle(_ device: DiscoveredDevice) {
        if !pinned.insert(device.identityKey).inserted { pinned.remove(device.identityKey) }
    }

    func devices(_ devices: [DiscoveredDevice], matching search: String) -> [DiscoveredDevice] {
        let words = search.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var favorites: [DiscoveredDevice] = []
        var others: [DiscoveredDevice] = []
        for device in devices {
            if !words.isEmpty {
                let services = device.services.map { $0.displayName + " " + $0.rawValue }
                var fields = [device.displayName, device.name, device.hostname, device.ipAddress] + services
                if device.services.contains(.localCast) { fields.append("Metal Streaming") }
                if device.services.contains(.screenSharing) { fields.append("VNC") }
                guard words.allSatisfy({ word in fields.contains { $0.localizedStandardContains(word) } }) else { continue }
            }
            if isPinned(device) { favorites.append(device) } else { others.append(device) }
        }
        return favorites + others
    }
}
