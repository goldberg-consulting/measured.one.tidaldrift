import Foundation
import ServiceManagement
import AppKit

class SettingsService {
    /// Coordinates `TidalDriftPeerService` startup and shutdown across cold launch
    /// and runtime Settings updates so enabling Peer Discovery after launching with
    /// it off starts advertising and discovery immediately without a relaunch.
    @MainActor
    final class PeerDiscoveryLifecycle {
        struct Actions {
            let startAdvertising: @MainActor () -> Void
            let startDiscovery: @MainActor () -> Void
            let stopAdvertising: @MainActor () -> Void
            let stopDiscovery: @MainActor () -> Void

            static let live = Actions(
                startAdvertising: { TidalDriftPeerService.shared.startAdvertising() },
                startDiscovery: { TidalDriftPeerService.shared.startDiscovery() },
                stopAdvertising: { TidalDriftPeerService.shared.stopAdvertising() },
                stopDiscovery: { TidalDriftPeerService.shared.stopDiscovery() }
            )
        }

        static let shared = PeerDiscoveryLifecycle()

        private let actions: Actions
        private(set) var isActive = false

        init(actions: Actions = .live) {
            self.actions = actions
        }

        func apply(enabled: Bool) {
            if enabled {
                guard !isActive else { return }
                isActive = true
                actions.startAdvertising()
                actions.startDiscovery()
            } else if isActive {
                isActive = false
                actions.stopAdvertising()
                actions.stopDiscovery()
            }
        }
    }

    static let shared = SettingsService()
    
    private let settingsKey = "appSettings"
    
    private init() {}
    
    func loadSettings() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return .default
        }
        return settings
    }
    
    func saveSettings(_ settings: AppSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
        
        applySettings(settings)
    }
    
    private func applySettings(_ settings: AppSettings) {
        _ = setLaunchAtLogin(settings.launchAtLogin)
        applyTheme(settings.theme)
        Task { @MainActor in
            NetworkDiscoveryService.shared.applySettings(settings)
            GlobalHotKeyService.shared.apply(settings: settings)
            Self.applyPeerDiscovery(from: settings)
        }
    }

    @MainActor
    static func applyPeerDiscovery(
        from settings: AppSettings,
        lifecycle: PeerDiscoveryLifecycle = .shared
    ) {
        lifecycle.apply(enabled: settings.peerDiscoveryEnabled)
    }
    
    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> Bool {
        if #available(macOS 13.0, *) {
            let status = SMAppService.mainApp.status
            if enabled && (status == .enabled || status == .requiresApproval) { return true }
            if !enabled && status == .notRegistered { return true }
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                return true
            } catch {
                // Failed to set launch at login - requires app to be in Applications folder
                return false
            }
        }
        return false
    }
    
    func isLaunchAtLoginEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }
    
    func resetToDefaults() {
        saveSettings(.default)
    }

    func applyTheme(_ theme: AppSettings.AppTheme) {
        DispatchQueue.main.async {
            switch theme {
            case .system:
                NSApp.appearance = nil
            case .light:
                NSApp.appearance = NSAppearance(named: .aqua)
            case .dark:
                NSApp.appearance = NSAppearance(named: .darkAqua)
            }
        }
    }
    
    func exportSettings() -> Data? {
        let settings = loadSettings()
        return try? JSONEncoder().encode(settings)
    }
    
    func importSettings(from data: Data) -> Bool {
        guard let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return false
        }
        saveSettings(settings)
        return true
    }
}
