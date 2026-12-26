import Foundation

/// Opt-in sender tuning. Stored separately from quality: a pacing limit controls
/// delivery, not the encoder's requested bitrate. Old configuration files omit it.
struct NetworkTuning: Codable, Equatable {
    enum PreferenceKey {
        static let enabled = "localCastNetworkTuning"
        static let adaptive = "localCastNetworkAdaptive"
        static let rateMbps = "localCastNetworkRate"
        static let burstKB = "localCastNetworkBurst"
        static let queueMilliseconds = "localCastNetworkQueue"
        static let diagnostics = "localCastNetworkDiagnostics"
    }

    static let `default` = Self()

    var enabled = false
    var adaptive = true
    var rateMbps = 500
    var burstKB = 16
    var diagnostics = true
    var queueMilliseconds = 100

    var validated: Self {
        var value = self
        value.rateMbps = min(10_000, max(25, rateMbps))
        value.burstKB = min(64, max(4, burstKB))
        value.queueMilliseconds = min(500, max(50, queueMilliseconds))
        return value
    }

    static func collectDiagnostics(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: PreferenceKey.diagnostics) as? Bool ?? Self.default.diagnostics
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        let base = Self.default
        return Self(
            enabled: defaults.object(forKey: PreferenceKey.enabled) as? Bool ?? base.enabled,
            adaptive: defaults.object(forKey: PreferenceKey.adaptive) as? Bool ?? base.adaptive,
            rateMbps: defaults.object(forKey: PreferenceKey.rateMbps) as? Int ?? base.rateMbps,
            burstKB: defaults.object(forKey: PreferenceKey.burstKB) as? Int ?? base.burstKB,
            diagnostics: collectDiagnostics(in: defaults),
            queueMilliseconds: defaults.object(forKey: PreferenceKey.queueMilliseconds) as? Int ?? base.queueMilliseconds
        ).validated
    }

    static func resetDefaults(in defaults: UserDefaults = .standard) {
        let keys = [
            PreferenceKey.enabled,
            PreferenceKey.adaptive,
            PreferenceKey.rateMbps,
            PreferenceKey.burstKB,
            PreferenceKey.queueMilliseconds,
            PreferenceKey.diagnostics
        ]
        for key in keys {
            defaults.removeObject(forKey: key)
        }
    }
}

/// Pure pacing policy, shared by every frame on a connection. No accumulated
/// credits after a stall: waking late must never trigger a catch-up flood.
struct MediaPacingBudget {
    let settings: NetworkTuning
    private(set) var scale = 1.0
    private(set) var nextSendTime = 0.0
    private var cleanTicks = 0

    init(settings: NetworkTuning) { self.settings = settings.validated }
    var rateMbps: Double { Double(settings.rateMbps) * scale }
    var burstBytes: Int { settings.burstKB * 1000 }
    func delay(at now: Double) -> Double { max(0, nextSendTime - now) }

    mutating func sent(bytes: Int, at now: Double) {
        nextSendTime = max(now, nextSendTime) + Double(bytes) * 8 / (rateMbps * 1_000_000)
    }

    mutating func feedback(incompleteFrames: Int) {
        guard settings.adaptive else { return }
        if incompleteFrames > 0 {
            cleanTicks = 0
            scale = max(0.25, scale * 0.85)
        } else {
            cleanTicks += 1
            if cleanTicks >= 3 {
                scale = min(1, scale + 0.05)
                cleanTicks = 0
            }
        }
    }
}
