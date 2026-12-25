import AppKit
import XCTest
@testable import TidalDrift

private final class LockedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ event: String) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class AppWindowPresentationTests: XCTestCase {
    @MainActor
    private func makeTitledWindow(level: NSWindow.Level = .normal) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.level = level
        return window
    }

    @MainActor
    private func makeStatusPanel(level: NSWindow.Level = .statusBar) -> NSPanel {
        _ = NSApplication.shared
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isReleasedWhenClosed = false
        panel.level = level
        return panel
    }

    @MainActor
    func test_configureStandardWindow_usesNormalLevelAndMoveToActiveSpace() {
        let wizardWindow = makeTitledWindow(level: .floating)

        AppWindowPresentation.configureStandardWindow(wizardWindow)

        XCTAssertEqual(wizardWindow.level, .normal)
        XCTAssertLessThan(wizardWindow.level.rawValue, NSWindow.Level.floating.rawValue)
        XCTAssertTrue(wizardWindow.collectionBehavior.contains(.moveToActiveSpace))
    }

    @MainActor
    func test_prepareForExternalPrompt_demotesElevatedTitledWindowsButPreservesPanels() {
        let elevatedWizard = makeTitledWindow(level: .floating)
        let normalSettings = makeTitledWindow(level: .normal)
        let menuPanel = makeStatusPanel(level: .statusBar)
        let floatingHudPanel = makeStatusPanel(level: .floating)

        var yieldedBundleIDs: [String] = []
        let demotedCount = AppWindowPresentation.prepareForExternalPrompt(
            windows: [elevatedWizard, normalSettings, menuPanel, floatingHudPanel],
            yieldActivation: { yieldedBundleIDs.append($0) }
        )

        XCTAssertEqual(demotedCount, 1)
        XCTAssertEqual(elevatedWizard.level, .normal)
        XCTAssertEqual(normalSettings.level, .normal)
        XCTAssertEqual(menuPanel.level, .statusBar)
        XCTAssertEqual(floatingHudPanel.level, .floating)
        XCTAssertEqual(yieldedBundleIDs, [AppWindowPresentation.systemSettingsBundleIdentifier])
    }

    @MainActor
    func test_openSystemSettings_demotesAndYieldsBeforeOpeningWithActivatesEnabled() {
        let elevatedWizard = makeTitledWindow(level: .floating)
        var events: [String] = []
        var openedURL: URL?
        var activatesFlag: Bool?
        var activatedApps: [NSRunningApplication] = []
        let currentApp = NSRunningApplication.current

        let env = AppWindowPresentation.SystemSettingsEnvironment(
            windows: { [elevatedWizard] },
            yieldActivation: { bundleID in
                XCTAssertEqual(elevatedWizard.level, .normal)
                events.append("yield:\(bundleID)")
            },
            openURL: { url, config, completion in
                XCTAssertEqual(elevatedWizard.level, .normal)
                events.append("open")
                openedURL = url
                activatesFlag = config.activates
                completion(nil)
            },
            lookupRunningApp: { bundleID in
                events.append("lookup:\(bundleID)")
                return currentApp
            },
            activateRunningApp: { app in
                events.append("activate")
                activatedApps.append(app)
            }
        )

        AppWindowPresentation.openSystemSettings(
            urlString: AppWindowPresentation.screenRecordingSettingsURL,
            environment: env
        )

        XCTAssertEqual(openedURL?.absoluteString, AppWindowPresentation.screenRecordingSettingsURL)
        XCTAssertEqual(activatesFlag, true)
        XCTAssertEqual(
            events,
            [
                "yield:\(AppWindowPresentation.systemSettingsBundleIdentifier)",
                "open",
                "lookup:\(AppWindowPresentation.systemSettingsBundleIdentifier)",
                "activate"
            ]
        )
        XCTAssertEqual(activatedApps.count, 1)
    }

    @MainActor
    func test_requestScreenRecordingAndOpenSettings_skipsPromptAndSettingsWhenAlreadyGranted() async {
        let events = LockedEvents()

        let granted = await AppWindowPresentation.requestScreenRecordingAndOpenSettings(
            preflight: { true },
            requestAccess: {
                events.append("request")
                return true
            },
            preparePrompt: { events.append("prepare") },
            openSettings: { events.append("openSettings") }
        )

        XCTAssertTrue(granted)
        XCTAssertEqual(events.values, [])
    }

    @MainActor
    func test_requestScreenRecordingAndOpenSettings_preparesBeforeRequestAndOpensSettingsWhenDenied() async {
        let events = LockedEvents()

        let granted = await AppWindowPresentation.requestScreenRecordingAndOpenSettings(
            preflight: { false },
            requestAccess: {
                events.append("request")
                return false
            },
            preparePrompt: { events.append("prepare") },
            openSettings: { events.append("openSettings") }
        )

        XCTAssertFalse(granted)
        XCTAssertEqual(events.values, ["prepare", "request", "openSettings"])
    }

    @MainActor
    func test_requestScreenRecordingAndOpenSettings_doesNotOpenSettingsWhenRequestGrants() async {
        let events = LockedEvents()

        let granted = await AppWindowPresentation.requestScreenRecordingAndOpenSettings(
            preflight: { false },
            requestAccess: {
                events.append("request")
                return true
            },
            preparePrompt: { events.append("prepare") },
            openSettings: { events.append("openSettings") }
        )

        XCTAssertTrue(granted)
        XCTAssertEqual(events.values, ["prepare", "request"])
    }

    @MainActor
    func test_requestAccessibilityAndOpenSettings_preparesBeforePromptAndOpensSettingsWhenUntrusted() {
        var events: [String] = []

        let trusted = AppWindowPresentation.requestAccessibilityAndOpenSettings(
            promptAccess: {
                events.append("prompt")
                return false
            },
            preparePrompt: { events.append("prepare") },
            openSettings: { events.append("openSettings") }
        )

        XCTAssertFalse(trusted)
        XCTAssertEqual(events, ["prepare", "prompt", "openSettings"])
    }

    @MainActor
    func test_requestAccessibilityAndOpenSettings_skipsSettingsWhenAlreadyTrusted() {
        var didOpenSettings = false

        let trusted = AppWindowPresentation.requestAccessibilityAndOpenSettings(
            promptAccess: { true },
            preparePrompt: {},
            openSettings: { didOpenSettings = true }
        )

        XCTAssertTrue(trusted)
        XCTAssertFalse(didOpenSettings)
    }
}
