import SwiftUI
import Combine

class DeviceDetailViewModel: ObservableObject {
    @Published var device: DiscoveredDevice
    @Published var isConnecting: Bool = false
    @Published var connectionError: String?
    @Published var username: String = ""
    @Published private(set) var savedLogin: DeviceUsernameStore.Login = .none
    @Published private(set) var updatingLogin = false
    @Published var connectionMode: ScreenShareMode = .control
    @Published var isTestingConnection: Bool = false
    @Published var connectionTestResult: Bool?
    @Published var credentialError: String?

    init(device: DiscoveredDevice) {
        self.device = device
    }

    var isTrusted: Bool {
        AppState.shared.isDeviceTrusted(device.id)
    }

    var connectionHistory: [ConnectionRecord] {
        AppState.shared.connectionHistory.filter { $0.deviceId == device.id }
    }

    func toggleTrust() {
        AppState.shared.toggleDeviceTrust(device.id)
        objectWillChange.send()
    }

    enum LoginAction { case load, unlock, save, forget }

    @MainActor
    func updateLogin(_ action: LoginAction) async {
        guard !updatingLogin else { return }
        updatingLogin = true
        defer { updatingLogin = false }
        let store = DeviceUsernameStore(device: device)
        let draft = username
        do {
            savedLogin = try await Task.detached(priority: .userInitiated) { () -> DeviceUsernameStore.Login in
                switch action {
                case .load: return try store.load(unlock: false)
                case .unlock: return try store.load(unlock: true)
                case .save:
                    try store.save(draft)
                    return .remembered(draft)
                case .forget:
                    try store.forget()
                    return .none
                }
            }.value
            switch savedLogin {
            case .remembered(let hint): username = hint
            case .none, .locked: username = ""
            }
            credentialError = nil
        } catch {
            credentialError = error.localizedDescription
        }
    }

    func connect(to service: DiscoveredDevice.ServiceType) async {
        let usernameToUse = await MainActor.run {
            isConnecting = true
            connectionError = nil
            return DeviceUsernameStore.hint(username)
        }

        do {
            // ScreenShareConnectionService owns its wake wait for every caller.
            if service != .screenSharing && service != .tidalDrift {
                await WakeOnLANService.shared.prepareForConnection(to: device, service: service)
            }

            switch service {
            case .screenSharing, .tidalDrift:
                try await ScreenShareConnectionService.shared.connect(
                    to: device,
                    mode: connectionMode,
                    username: usernameToUse
                )
            case .fileSharing:
                try await ScreenShareConnectionService.shared.connectToFileShare(
                    device: device,
                    username: usernameToUse
                )
            case .afp:
                try await ScreenShareConnectionService.shared.connectToAFP(
                    device: device,
                    username: usernameToUse
                )
            case .ssh:
                ScreenShareConnectionService.shared.connectToSSH(
                    device: device,
                    username: usernameToUse
                )
            case .tidalDrop:
                if device.services.contains(.fileSharing) {
                    try await ScreenShareConnectionService.shared.connectToFileShare(device: device, username: usernameToUse)
                } else if device.services.contains(.afp) {
                    try await ScreenShareConnectionService.shared.connectToAFP(device: device, username: usernameToUse)
                }
            case .localCast:
                let viewer = try await LocalCastService.shared.connect(to: device)
                await MainActor.run {
                    viewer.showWindow(nil)
                    isConnecting = false
                }
                return
            }

            let record = ConnectionRecord(
                deviceId: device.id,
                deviceName: device.name,
                deviceIP: device.ipAddress,
                connectionType: service == .screenSharing ? .screenShare : .fileShare,
                wasSuccessful: true
            )

            await MainActor.run {
                AppState.shared.addConnectionRecord(record)
                isConnecting = false
            }
        } catch is CancellationError {
            await MainActor.run { isConnecting = false }
        } catch {
            if service == .localCast {
                await MainActor.run {
                    connectionError = error.localizedDescription
                    isConnecting = false
                }
                return
            }
            let record = ConnectionRecord(
                deviceId: device.id,
                deviceName: device.name,
                deviceIP: device.ipAddress,
                connectionType: service == .screenSharing ? .screenShare : .fileShare,
                wasSuccessful: false
            )

            await MainActor.run {
                AppState.shared.addConnectionRecord(record)
                connectionError = error.localizedDescription
                isConnecting = false
            }
        }
    }

    func testConnection() async {
        await MainActor.run {
            isTestingConnection = true
            connectionTestResult = nil
        }

        // Use smart resolution-based connection test (handles stale IPs)
        let result = await ScreenShareConnectionService.shared.testConnectionToDevice(device)

        await MainActor.run {
            connectionTestResult = result
            isTestingConnection = false
        }
    }

    func quickConnect() async {
        if device.services.contains(.screenSharing) {
            await connect(to: .screenSharing)
        } else if device.services.contains(.fileSharing) {
            await connect(to: .fileSharing)
        }
    }
}
