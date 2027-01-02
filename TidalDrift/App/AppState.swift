import SwiftUI
import Combine
import ApplicationServices

class AppState: ObservableObject {
    static let shared = AppState()
    
    @Published var hasCompletedOnboarding: Bool {
        didSet {
            UserDefaults.standard.set(hasCompletedOnboarding, forKey: "hasCompletedOnboarding")
        }
    }
    
    @Published var discoveredDevices: [DiscoveredDevice] = []
    @Published var trustedDevices: [UUID] = []
    @Published var connectionHistory: [ConnectionRecord] = []
    @Published var settings: AppSettings
    
    @Published var screenSharingEnabled: Bool = false
    @Published var fileSharingEnabled: Bool = false
    @Published var remoteLoginEnabled: Bool = false
    @Published var accessibilityGranted: Bool = false
    @Published var localIPAddress: String = "Unknown"
    @Published var computerName: String = NetworkUtils.computerName
    
    // TidalDrop listening status
    @Published var tidalDropListening: Bool = false
    
    private var cancellables = Set<AnyCancellable>()
    private var menuOpenObserver: NetworkCheckMenuOpenObserver?
    
    private init() {
        self.hasCompletedOnboarding = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
        self.settings = SettingsService.shared.loadSettings()
        SettingsService.shared.applyTheme(self.settings.theme)
        
        setupBindings()
        refreshLocalInfo()
        
        // Defer TidalDrop initialization to next run loop cycle
        // to avoid circular dependency deadlock during AppState.shared init
        DispatchQueue.main.async {
            self.initializeTidalDrop()
            MainActor.assumeIsolated {
                self.menuOpenObserver = NetworkCheckMenuOpenObserver { [weak self] in self?.refreshForMenu() }
            }
        }
    }
    
    private func initializeTidalDrop() {
        // Access the singleton to trigger init() which starts the listener
        let dropService = TidalDropService.shared
        
        // Observe listening status
        dropService.$isListening
            .receive(on: DispatchQueue.main)
            .assign(to: &$tidalDropListening)
        
        print("🌊 TidalDrop: Service initialized, isListening: \(dropService.isListening)")
    }
    
    private func setupBindings() {
        NetworkDiscoveryService.shared.$discoveredDevices
            .receive(on: DispatchQueue.main)
            .assign(to: &$discoveredDevices)
        
        $settings
            .debounce(for: .seconds(0.5), scheduler: DispatchQueue.main)
            .sink { _ in
                SettingsService.shared.saveSettings(AppState.shared.settings)
            }
            .store(in: &cancellables)
    }
    
    func refreshLocalInfo() {
        refreshLocalAddress()
        let custom = settings.tidalDriftDisplayName
        computerName = custom.isEmpty ? NetworkUtils.computerName : custom
        
        // Defer sharing status check to avoid blocking UI
        Task.detached(priority: .background) { [weak self] in
            // Small delay to let UI render first
            try? await Task.sleep(nanoseconds: 500_000_000)
            await self?.checkSharingStatus()
        }
    }
    
    /// Cheap enough to run on every menu open.
    func refreshLocalAddress() {
        let address = NetworkCheckAddress.preferred(
            trusted: MetalTrust.shared.current?.source,
            available: NetworkUtils.localNetworkAddresses()
        )
        if address != localIPAddress { localIPAddress = address }
    }

    @MainActor
    func refreshForMenu() {
        refreshLocalAddress()
        NetworkCheckModel.shared.menuWillOpen()
    }

    @MainActor
    func checkSharingStatus() async {
        screenSharingEnabled = await SharingConfigurationService.shared.isScreenSharingEnabled()
        fileSharingEnabled = await SharingConfigurationService.shared.isFileSharingEnabled()
        remoteLoginEnabled = await SharingConfigurationService.shared.isRemoteLoginEnabled()
        accessibilityGranted = AXIsProcessTrusted()
    }
    
    func toggleDeviceTrust(_ deviceId: UUID) {
        if trustedDevices.contains(deviceId) {
            trustedDevices.removeAll { $0 == deviceId }
        } else {
            trustedDevices.append(deviceId)
        }
        saveTrustedDevices()
    }
    
    func isDeviceTrusted(_ deviceId: UUID) -> Bool {
        trustedDevices.contains(deviceId)
    }
    
    private func saveTrustedDevices() {
        let uuidStrings = trustedDevices.map { $0.uuidString }
        UserDefaults.standard.set(uuidStrings, forKey: "trustedDevices")
    }
    
    func loadTrustedDevices() {
        if let uuidStrings = UserDefaults.standard.stringArray(forKey: "trustedDevices") {
            trustedDevices = uuidStrings.compactMap { UUID(uuidString: $0) }
        }
    }
    
    @discardableResult
    static func appendConnectionRecord(
        _ record: ConnectionRecord,
        to history: inout [ConnectionRecord],
        settings: AppSettings,
        maxEntries: Int = 100
    ) -> Bool {
        guard settings.enableConnectionLogging else { return false }
        history.insert(record, at: 0)
        if history.count > maxEntries {
            history = Array(history.prefix(maxEntries))
        }
        return true
    }

    func addConnectionRecord(_ record: ConnectionRecord) {
        guard Self.appendConnectionRecord(record, to: &connectionHistory, settings: settings) else {
            return
        }
        saveConnectionHistory()
    }
    
    private func saveConnectionHistory() {
        if let encoded = try? JSONEncoder().encode(connectionHistory) {
            UserDefaults.standard.set(encoded, forKey: "connectionHistory")
        }
    }
    
    func loadConnectionHistory() {
        if let data = UserDefaults.standard.data(forKey: "connectionHistory"),
           let history = try? JSONDecoder().decode([ConnectionRecord].self, from: data) {
            connectionHistory = history
        }
    }
    
    func clearTrustedDevices() {
        trustedDevices.removeAll()
        saveTrustedDevices()
    }

    func clearConnectionHistory() {
        connectionHistory.removeAll()
        UserDefaults.standard.removeObject(forKey: "connectionHistory")
    }

    @MainActor
    func resetAllSettingsAndShowOnboarding() {
        settings = .default
        trustedDevices.removeAll()
        connectionHistory.removeAll()
        hasCompletedOnboarding = false
        saveTrustedDevices()
        UserDefaults.standard.removeObject(forKey: "connectionHistory")
        LocalCastConfiguration.resetDefaults()
        ClipboardSyncPreferences.shared.resetToDefault()
        SettingsService.shared.resetToDefaults()
        Task { @MainActor in
            KeepAwakeService.shared.reset()
        }
        refreshLocalInfo()
        (NSApp.delegate as? AppDelegate)?.showOnboarding()
    }
}
