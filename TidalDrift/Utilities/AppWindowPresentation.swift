import AppKit
import ApplicationServices
import CoreGraphics

/// Window z-order and external-prompt handoff policy for TidalDrift's standard
/// interactive windows (Setup Wizard, Settings, Permissions, Add Device).
///
/// Keeping these windows at `.normal` level prevents them from pinning on top
/// of System Settings and macOS TCC/SecurityAgent dialogs while still letting
/// `presentStandardWindow(_:)` surface them reliably from an accessory app.
@MainActor
enum AppWindowPresentation {
    nonisolated static let standardWindowLevel: NSWindow.Level = .normal
    nonisolated static let systemSettingsBundleIdentifier = "com.apple.systempreferences"

    nonisolated static let screenRecordingSettingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    nonisolated static let accessibilitySettingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"

    struct SystemSettingsEnvironment {
        var windows: @MainActor () -> [NSWindow]
        var yieldActivation: @MainActor (String) -> Void
        var openURL: @MainActor (URL, NSWorkspace.OpenConfiguration, @escaping @MainActor (NSRunningApplication?) -> Void) -> Void
        var lookupRunningApp: @MainActor (String) -> NSRunningApplication?
        var activateRunningApp: @MainActor (NSRunningApplication) -> Void

        static var live: Self {
            Self(
                windows: { NSApp?.windows ?? [] },
                yieldActivation: defaultYieldActivation,
                openURL: defaultOpenURL,
                lookupRunningApp: defaultLookupRunningApplication,
                activateRunningApp: defaultActivateRunningApplication
            )
        }
    }

    /// Applies the non-floating level and active-space policy for standard
    /// interactive windows so system prompts and System Settings can appear
    /// above them.
    static func configureStandardWindow(_ window: NSWindow) {
        window.level = standardWindowLevel
        window.collectionBehavior.insert(.moveToActiveSpace)
    }

    /// Surfaces a standard interactive window in front of other normal windows
    /// without elevating its window level above `.normal`.
    static func presentStandardWindow(
        _ window: NSWindow,
        activateApp: (@MainActor () -> Void)? = nil
    ) {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        configureStandardWindow(window)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        if let activateApp {
            activateApp()
        } else {
            NSApp?.activate(ignoringOtherApps: true)
        }
    }

    /// Returns true for titled non-panel windows whose level is currently
    /// above `.normal` (excluding transient HUD/menu `NSPanel` overlays).
    static func shouldDemoteForExternalPrompt(_ window: NSWindow) -> Bool {
        !(window is NSPanel)
            && window.styleMask.contains(.titled)
            && window.level.rawValue > standardWindowLevel.rawValue
    }

    /// Ensures no standard titled window sits above `.normal` level and yields
    /// macOS cooperative activation to the target system app before a permission
    /// dialog or System Settings pane is presented.
    @discardableResult
    static func prepareForExternalPrompt(
        windows: [NSWindow],
        targetBundleIdentifier: String? = systemSettingsBundleIdentifier,
        yieldActivation: (@MainActor (String) -> Void)? = nil
    ) -> Int {
        var demotedCount = 0
        for window in windows where shouldDemoteForExternalPrompt(window) {
            window.level = standardWindowLevel
            demotedCount += 1
        }
        if let targetBundleIdentifier, !targetBundleIdentifier.isEmpty {
            if let yieldActivation {
                yieldActivation(targetBundleIdentifier)
            } else {
                defaultYieldActivation(targetBundleIdentifier)
            }
        }
        return demotedCount
    }

    /// Builds the `NSWorkspace.OpenConfiguration` used when handing off to
    /// System Settings so it always activates in front of TidalDrift windows.
    static func makeSystemSettingsOpenConfiguration() -> NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        return configuration
    }

    /// Opens a System Settings deep link (`x-apple.systempreferences:...`)
    /// after ensuring TidalDrift's standard windows are at `.normal` level and
    /// yielding activation so System Settings surfaces in front.
    static func openSystemSettings(
        urlString: String,
        environment: SystemSettingsEnvironment? = nil
    ) {
        guard let url = URL(string: urlString) else { return }
        openSystemSettings(url: url, environment: environment)
    }

    static func openSystemSettings(
        url: URL,
        environment: SystemSettingsEnvironment? = nil
    ) {
        let resolvedEnvironment = environment ?? .live
        prepareForExternalPrompt(
            windows: resolvedEnvironment.windows(),
            targetBundleIdentifier: systemSettingsBundleIdentifier,
            yieldActivation: resolvedEnvironment.yieldActivation
        )

        let configuration = makeSystemSettingsOpenConfiguration()
        resolvedEnvironment.openURL(url, configuration) { runningApp in
            if let app = runningApp ?? resolvedEnvironment.lookupRunningApp(systemSettingsBundleIdentifier) {
                resolvedEnvironment.activateRunningApp(app)
            }
        }
    }

    /// Triggers Screen Recording registration/prompt off the main thread and
    /// opens System Settings in front of the wizard if permission is not yet
    /// granted.
    @discardableResult
    static func requestScreenRecordingAndOpenSettings(
        preflight: (@MainActor () -> Bool)? = nil,
        requestAccess: (@Sendable () -> Bool)? = nil,
        preparePrompt: (@MainActor () -> Void)? = nil,
        openSettings: (@MainActor () -> Void)? = nil
    ) async -> Bool {
        let alreadyGranted = preflight?() ?? CGPreflightScreenCaptureAccess()
        if alreadyGranted {
            return true
        }

        if let preparePrompt {
            preparePrompt()
        } else {
            prepareForExternalPrompt(windows: NSApp?.windows ?? [])
        }

        let performRequest = requestAccess ?? { CGRequestScreenCaptureAccess() }
        let granted = await Task.detached(priority: .userInitiated) {
            performRequest()
        }.value

        if !granted {
            if let openSettings {
                openSettings()
            } else {
                openSystemSettings(urlString: screenRecordingSettingsURL)
            }
        }
        return granted
    }

    /// Triggers the macOS Accessibility prompt and, if not yet trusted, opens
    /// System Settings → Accessibility in front of the wizard.
    @discardableResult
    static func requestAccessibilityAndOpenSettings(
        promptAccess: (@MainActor () -> Bool)? = nil,
        preparePrompt: (@MainActor () -> Void)? = nil,
        openSettings: (@MainActor () -> Void)? = nil
    ) -> Bool {
        if let preparePrompt {
            preparePrompt()
        } else {
            prepareForExternalPrompt(windows: NSApp?.windows ?? [])
        }

        let trusted: Bool
        if let promptAccess {
            trusted = promptAccess()
        } else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(options)
        }

        if !trusted {
            if let openSettings {
                openSettings()
            } else {
                openSystemSettings(urlString: accessibilitySettingsURL)
            }
        }
        return trusted
    }

    private static func defaultYieldActivation(_ bundleIdentifier: String) {
        if #available(macOS 14.0, *) {
            NSApp?.yieldActivation(toApplicationWithBundleIdentifier: bundleIdentifier)
        }
    }

    private static func defaultOpenURL(
        _ url: URL,
        configuration: NSWorkspace.OpenConfiguration,
        completion: @escaping @MainActor (NSRunningApplication?) -> Void
    ) {
        NSWorkspace.shared.open(url, configuration: configuration) { app, _ in
            Task { @MainActor in
                completion(app)
            }
        }
    }

    private static func defaultLookupRunningApplication(_ bundleIdentifier: String) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first
    }

    private static func defaultActivateRunningApplication(_ app: NSRunningApplication) {
        if #available(macOS 14.0, *) {
            app.activate()
        } else {
            app.activate(options: [.activateIgnoringOtherApps])
        }
    }
}
