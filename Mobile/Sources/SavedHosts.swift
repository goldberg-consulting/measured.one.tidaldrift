import Foundation

struct SavedHost: Codable, Equatable {
    let name: String
    let address: String
    var mode: ConnectionMode? = nil
    var port: UInt16? = nil
}

enum SavedHosts {
    private static let key = "recentMetalHosts.v1"
    private static let limit = 5

    static func load(defaults: UserDefaults = .standard, legacyLast: String = "") -> [SavedHost] {
        var result: [SavedHost] = []
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([SavedHost].self, from: data) {
            result = decoded
        }
        let trimmedLast = legacyLast.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLast.isEmpty && !result.contains(where: { $0.address == trimmedLast }) {
            result.append(SavedHost(name: "Last connection", address: trimmedLast))
        }
        return result
    }

    static func record(
        name: String,
        address: String,
        mode: ConnectionMode = .metal,
        port: UInt16? = nil,
        defaults: UserDefaults = .standard
    ) {
        let cleanAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MobileLAN.isValidIPv4(cleanAddress) else { return }
        let existing = load(defaults: defaults)
        let priorName = existing.first(where: { $0.address == cleanAddress })?.name
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic = trimmedName.isEmpty || trimmedName == "Mac" || trimmedName == "Last connection"
        let chosenName: String
        if !generic {
            chosenName = trimmedName
        } else if let priorName, priorName != "Mac" && priorName != "Last connection" {
            chosenName = priorName
        } else {
            chosenName = "Recent Mac"
        }
        var updated = existing.filter { $0.address != cleanAddress }
        let savedPort = mode == .screenSharing ? (port ?? ConnectionMode.screenSharing.defaultPort) : nil
        updated.insert(SavedHost(name: chosenName, address: cleanAddress, mode: mode, port: savedPort), at: 0)
        if updated.count > limit { updated = Array(updated.prefix(limit)) }
        if let data = try? JSONEncoder().encode(updated) {
            defaults.set(data, forKey: key)
        }
    }
}
