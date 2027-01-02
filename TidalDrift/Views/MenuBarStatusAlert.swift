import AppKit

enum MenuBarStatusAlertContext {
    case localCast, hosting, otherService
}

enum MenuBarStatusAlertAction: Equatable {
    case networkCheck
    case settings(SettingsTab)
    case deviceDetails
    case permissions

    var title: String {
        switch self {
        case .networkCheck: return "Open Network Check"
        case .settings: return "Open Settings"
        case .deviceDetails: return "Open Device Details"
        case .permissions: return "Open Permissions"
        }
    }
}

enum MenuBarStatusAlertPolicy {
    /// The most useful follow-up first.
    static func actions(for error: Error, context: MenuBarStatusAlertContext) -> [MenuBarStatusAlertAction] {
        if error is KeychainError { return [.settings(.security)] }
        if let error = error as? ConnectionError { return actions(for: error) }
        if let error = error as? LocalCastError { return actions(for: error, context: context) }
        return [.networkCheck]
    }

    private static func actions(for error: ConnectionError) -> [MenuBarStatusAlertAction] {
        switch error {
        case .authenticationFailed, .invalidAddress, .remoteServiceDown, .screenSharingNotPermitted:
            return [.deviceDetails]
        case .connectionFailed, .timeout, .resolutionFailed, .unknown:
            return [.networkCheck]
        }
    }

    private static func actions(for error: LocalCastError, context: MenuBarStatusAlertContext) -> [MenuBarStatusAlertAction] {
        switch error {
        case .permissionDenied:
            return [.permissions]
        case .encoderInitializationFailed, .decoderInitializationFailed:
            return [.settings(.streaming)]
        case .noDisplayAvailable, .hostNotReady:
            return context == .hosting ? [.settings(.streaming)] : [.networkCheck]
        case .clipboardActionFailed:
            return [.settings(.general)]
        case .connectionFailed(let reason):
            return actions(forReason: reason.lowercased(), context: context)
        }
    }

    private static func actions(forReason reason: String, context: MenuBarStatusAlertContext) -> [MenuBarStatusAlertAction] {
        func mentions(_ words: String...) -> Bool { words.contains { reason.contains($0) } }
        if NetworkCheckStatus.isTrustBlock(reason) || mentions("trusted network", "security settings", "network scope") {
            return [.settings(.security), .networkCheck]
        }
        if mentions("password") {
            return context == .hosting ? [.settings(.security)] : [.deviceDetails]
        }
        if mentions("encoder", "streaming settings", "capture", "display") {
            return [.settings(.streaming)]
        }
        if mentions("rendering is unavailable") { return [.deviceDetails] }
        return [.networkCheck]
    }
}

@MainActor
enum MenuBarStatusAlert {
    static func present(title: String, error: Error, context: MenuBarStatusAlertContext, device: DiscoveredDevice? = nil) {
        let actions = MenuBarStatusAlertPolicy.actions(for: error, context: context)
            .filter { $0 != .deviceDetails || device != nil }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.window.level = .modalPanel
        for action in actions { alert.addButton(withTitle: action.title) }
        let dismiss = alert.addButton(withTitle: actions.isEmpty ? "OK" : "Cancel")
        if !actions.isEmpty { dismiss.keyEquivalent = "\u{1b}" }

        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard actions.indices.contains(index) else { return }
        switch actions[index] {
        case .networkCheck: NetworkCheckWindow.shared.show()
        case .settings(let tab): MenuBarStatusActions.openSettings(tab)
        case .deviceDetails: if let device { DeviceDetailWindowManager.shared.showDetail(for: device) }
        case .permissions: (NSApp.delegate as? AppDelegate)?.showPermissionRepairWindow()
        }
    }
}
