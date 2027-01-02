import SwiftUI
import AppKit
import Combine
import OSLog
import QuartzCore
import UserNotifications

private let menuBarLogger = Logger(subsystem: "com.tidaldrift", category: "MenuBar")

private struct MenuContentHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

private final class MenuStatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Content view for the menu panel that forwards the first click in the
/// panel directly to the SwiftUI control under the cursor.
///
/// Background: the panel uses `.nonactivatingPanel` so opening it does not
/// pull TidalDrift to the foreground (an accessory app activating itself
/// reorders everyone else's windows). The trade-off is that the first click
/// inside the panel after another app was frontmost is normally absorbed
/// by AppKit just to make our panel key. Overriding `acceptsFirstMouse(_:)`
/// to return `true` here tells AppKit "deliver that click to the view
/// hierarchy on the first try" — so the user's first tap on a Button or
/// Toggle inside the menu actually fires, instead of looking like a freeze.
private final class FirstMouseHostingView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// Manual entry point. We used to launch via `@main struct TidalDriftApp: App`
// with a SwiftUI `MenuBarExtra`, but `MenuBarExtra(.window)` has a bug on
// macOS 14+/15+/26+ where the status item renders, is accessibility-enabled,
// and reports `enabled: true`, yet clicks (both synthetic `AXPress` and real
// CGEvent mouse-downs on the pixel coordinates of the item) never open the
// popover. Reproduced on 26.3.1 and reported in the wild across 14.x/15.x.
// Owning the NSStatusItem + NSPopover directly in AppDelegate bypasses the
// broken SwiftUI path while keeping the rest of the UI (MenuBarView) fully
// SwiftUI via NSHostingController.
@main
class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSWindowDelegate {

    /// Traditional AppKit entry point. Equivalent to Info.plist
    /// `LSUIElement=true` via `setActivationPolicy(.accessory)`, which keeps
    /// the app out of the Dock and the global menu bar but allows NSStatusItem
    /// registration. Invoked because of the `@main` attribute on the class.
    static func main() {
        let delegate = AppDelegate()
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    // MARK: - Status item + panel (manual, replaces SwiftUI MenuBarExtra)
    //
    // We went through a few iterations here:
    //   1. SwiftUI `MenuBarExtra(.window)` — broken on macOS 14+, clicks
    //      never opened the popover.
    //   2. Manual NSStatusItem + NSPopover — clicks worked, but NSPopover's
    //      preferredEdge is a preference, not a mandate. On multi-monitor
    //      setups and occasionally when NSHostingController reports a bogus
    //      fitting size on first render, AppKit falls back to `.maxY` and
    //      the popover appears *above* the status item — off-screen, since
    //      the status item is at the top of the screen. The symptom the
    //      user sees is "the top of the dropdown is above the menu bar and
    //      I can't see it."
    //   3. Manual NSStatusItem + borderless NSPanel (current). Full control
    //      over positioning; the window never flips to above the anchor.

    private var statusItem: NSStatusItem?
    private var menuPanel: NSPanel?
    private var menuPanelHostingController: NSHostingController<AnyView>?
    private var menuKeyboard: MenuBarKeyboardController?
    private var currentMenuScreenHeight: CGFloat = 900
    private var targetMenuPanelHeight: CGFloat = 0
    private var localMenuPanelMonitor: Any?
    private var globalMenuPanelMonitor: Any?

    private var onboardingWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var addDeviceWindow: NSWindow?
    private var permissionRepairWindow: NSWindow?
    private var wakeProgressWindow: NSWindow?
    private var wakeProgressCancellable: AnyCancellable?
    private var statusBadgeCancellable: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBarLogger.info("applicationDidFinishLaunching")
        configureAppearance()
        setupStatusItem()
        // TidalDrift is an accessory-only menu bar app with no Dock icon;
        // always keep the status item visible so a stale preference can never
        // lock the user out of the app.
        setMenuBarIconVisible(true)

        UNUserNotificationCenter.current().delegate = self

        // Load initial data
        AppState.shared.loadTrustedDevices()
        AppState.shared.loadConnectionHistory()
        DispatchQueue.global(qos: .utility).async {
            ClipboardStagingCleanup.sweepStaleDirectories()
        }

        // Start network services right away. We intentionally do NOT reset TCC
        // permissions or run shell commands on launch — those used to block
        // the main thread for ~1-2s per launch and revoke Screen Recording on
        // every version upgrade. Permission repair is now an explicit action
        // surfaced in Settings > Troubleshooting.
        startNetworkServices()
        KeepAwakeService.shared.restoreIfNeeded()
        observeWakeProgress()
        observeLiveStatusBadge()
        configureGlobalHotKey()

        // Show onboarding on first launch
        if !AppState.shared.hasCompletedOnboarding {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                Task { @MainActor in
                    self.showOnboarding()
                }
            }
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(handleShowOnboarding),
            name: .showOnboarding, object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        hideMenuPanel()
        MainActor.assumeIsolated {
            GlobalHotKeyService.shared.unregister()
        }
        tearDownStatusItem()
        NotificationCenter.default.removeObserver(self)
        NetworkDiscoveryService.shared.stopBrowsing()
        TidalDriftPeerService.shared.stopAdvertising()
        TidalDriftPeerService.shared.stopDiscovery()
        LocalCastService.shared.closeViewers()
        LocalCastService.shared.stopHosting()
        SpeedTestService.shared.stopResponder()
        KeepAwakeService.shared.releaseAssertionsForTermination()
        DeviceDetailWindowManager.shared.closeAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    /// Dock icon clicked -- no main window to show, just activate the app.
    /// The menu bar popover is the primary UI.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return false
    }

    // MARK: - Dock Drop (files dragged onto Dock icon)

    func application(_ sender: NSApplication, open urls: [URL]) {
        let fileURLs = urls.filter { $0.isFileURL }
        guard !fileURLs.isEmpty else { return }
        DropPickerWindowManager.shared.show(fileURLs: fileURLs)
    }

    // MARK: - Onboarding

    @MainActor
    @objc private func handleShowOnboarding() {
        showOnboarding()
    }

    @MainActor
    func showOnboarding() {
        if let existing = onboardingWindow {
            AppWindowPresentation.presentStandardWindow(existing)
            return
        }

        let onboardingView = OnboardingContainerView()
            .environmentObject(AppState.shared)

        let hostingView = NSHostingView(rootView: onboardingView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "TidalDrift Setup v\(Bundle.main.fullVersion)"
        window.contentView = hostingView
        window.minSize = NSSize(width: 700, height: 620)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        AppWindowPresentation.presentStandardWindow(window)

        onboardingWindow = window
    }

    func closeOnboardingWindow() {
        onboardingWindow?.orderOut(nil)
        onboardingWindow?.close()
        onboardingWindow = nil
    }

    func finishOnboarding() {
        AppState.shared.hasCompletedOnboarding = true
        NetworkDiscoveryService.shared.startBrowsing()
        closeOnboardingWindow()
    }

    // MARK: - Settings Window

    /// Entry point for the in-app Settings button and the Cmd+, menu item.
    /// Dispatched directly (MenuBarView calls `(NSApp.delegate as? AppDelegate)?.showSettingsWindow(nil)`)
    /// rather than via `NSApp.sendAction` so SwiftUI can't intercept
    /// `showSettingsWindow:` and open a phantom Settings scene on macOS
    /// Sonoma+ — that phantom window becomes key and silently blocks all
    /// subsequent menu-bar clicks, making the app appear frozen.
    @MainActor
    @objc func showSettingsWindow(_ sender: Any?) {
        showSettings()
    }

    /// Legacy alias kept for older macOS selector dispatch (Cmd+, on macOS
    /// versions that still look up `showPreferencesWindow:` first).
    @MainActor
    @objc func showPreferencesWindow(_ sender: Any?) {
        showSettings()
    }

    @MainActor
    private func showSettings() {
        if let existing = settingsWindow {
            AppWindowPresentation.presentStandardWindow(existing)
            return
        }

        let settingsView = SettingsView()
            .environmentObject(AppState.shared)

        let hostingView = NSHostingView(rootView: settingsView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Settings"
        window.contentView = hostingView
        window.contentMinSize = NSSize(width: 720, height: 480)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        AppWindowPresentation.presentStandardWindow(window)

        settingsWindow = window
    }

    func windowWillClose(_ notification: Notification) {
        // The menu panel uses `orderOut`, not `close`, so it never posts
        // willCloseNotification. Monitor cleanup happens in `hideMenuPanel`.
        if let window = notification.object as? NSWindow {
            if window === onboardingWindow {
                onboardingWindow = nil
            } else if window === settingsWindow {
                settingsWindow = nil
            } else if window === addDeviceWindow {
                addDeviceWindow = nil
            } else if window === permissionRepairWindow {
                permissionRepairWindow = nil
            }
        }
    }

    private func configureAppearance() {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    // MARK: - Status item + panel

    /// Width of the menu panel. Height is computed from current content so
    /// we do not leave a giant blank tail when there are no nearby devices.
    private static let menuPanelWidth: CGFloat = 360
    private static let maxMenuPanelHeight: CGFloat = MenuBarDeviceListPolicy.default.maxPanelHeightCap

    /// Creates the menu-bar status item (the "TD" icon) and the panel that
    /// hosts `MenuBarView`. Called once from `applicationDidFinishLaunching`.
    private func setupStatusItem() {
        if statusItem != nil {
            menuBarLogger.warning("setupStatusItem: already configured, skipping duplicate")
            return
        }
        menuBarLogger.info("setupStatusItem: starting")
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = TidalDriftMenuBarIcon.image()
            button.setAccessibilityLabel("TidalDrift")
            button.toolTip = "TidalDrift"
            button.target = self
            button.action = #selector(toggleMenu(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            menuBarLogger.info("setupStatusItem: button configured")
        } else {
            menuBarLogger.warning("setupStatusItem: no button on status item")
        }
        self.statusItem = item

        // Borderless floating panel to host MenuBarView. We deliberately
        // build this up front (not lazily on first click) so the SwiftUI
        // content view has time to layout before the first show.
        let panel = MenuStatusPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: Self.menuPanelWidth, height: Self.maxMenuPanelHeight)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.animationBehavior = .utilityWindow
        panel.acceptsMouseMovedEvents = true
        panel.delegate = self

        let host = NSHostingController(rootView: makeMenuRootView())
        host.view.frame = NSRect(
            origin: .zero,
            size: NSSize(width: Self.menuPanelWidth, height: Self.maxMenuPanelHeight)
        )
        host.view.autoresizingMask = [.width, .height]
        self.menuPanelHostingController = host

        // Wrap the SwiftUI hosting view in an NSView that accepts first mouse.
        // Without this, the panel's nonactivating style causes the first click
        // after switching from another app to be swallowed by AppKit, reading
        // to the user as "the menu is frozen."
        let firstMouseContainer = FirstMouseHostingView(
            frame: NSRect(
                origin: .zero,
                size: NSSize(width: Self.menuPanelWidth, height: Self.maxMenuPanelHeight)
            )
        )
        firstMouseContainer.autoresizingMask = [.width, .height]
        firstMouseContainer.addSubview(host.view)
        panel.contentView = firstMouseContainer

        self.menuPanel = panel
        menuBarLogger.info("setupStatusItem: done")
    }

    private func tearDownStatusItem() {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            menuBarLogger.info("tearDownStatusItem: removed menu bar icon")
        }
    }

    /// The menu content at its natural size. Used both as the scroll-view
    /// content for display and, unwrapped, for measuring the panel height.
    @MainActor
    private func ensureMenuKeyboard() -> MenuBarKeyboardController {
        if let menuKeyboard {
            return menuKeyboard
        }
        let controller = MenuBarKeyboardController()
        menuKeyboard = controller
        return controller
    }

    private func menuContentView() -> some View {
        let keyboard = MainActor.assumeIsolated { ensureMenuKeyboard() }
        return MenuBarView(
            availableScreenHeight: currentMenuScreenHeight,
            keyboard: keyboard
        )
        .environmentObject(AppState.shared)
        .frame(width: Self.menuPanelWidth, alignment: .topLeading)
    }

    private func makeMenuRootView() -> AnyView {
        AnyView(
            ScrollView(.vertical, showsIndicators: false) {
                menuContentView()
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: MenuContentHeightPreferenceKey.self,
                                value: proxy.size.height
                            )
                        }
                    )
            }
            .frame(width: Self.menuPanelWidth)
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .onPreferenceChange(MenuContentHeightPreferenceKey.self) { [weak self] height in
                guard height > 0 else { return }
                DispatchQueue.main.async {
                    self?.resizeMenuPanel(toContentHeight: height)
                }
            }
        )
    }

    /// Primary click handler for the status item. Acts as an on/off toggle
    /// for the menu panel. Dismissal when the user clicks outside is handled
    /// by a local/global event monitor installed while the panel is visible.
    ///
    /// We intentionally do NOT call `NSApp.activate(ignoringOtherApps:)` here.
    /// For a menu-bar accessory app, activating the whole app causes the
    /// previously-key window in another app to relinquish key state, which
    /// triggers AppKit deactivation cascades and reorders windows behind the
    /// scenes. Combined with our outside-click monitor, that produced the
    /// "menu opens but controls don't respond / app appears frozen" behavior.
    @MainActor
    @objc func toggleMenu(_ sender: Any?) {
        menuBarLogger.info("toggleMenu fired")
        guard let panel = menuPanel, let button = statusItem?.button else {
            menuBarLogger.warning("toggleMenu: missing panel or button")
            return
        }
        if NSApp.currentEvent?.type == .rightMouseUp {
            showStatusContextMenu()
            return
        }
        if panel.isVisible {
            menuBarLogger.info("toggleMenu: closing panel")
            hideMenuPanel()
            return
        }
        menuBarLogger.info("toggleMenu: opening panel")
        Task { @MainActor in TrustedNetworks.shared.refreshForMenu() }
        positionMenuPanel(panel, below: button)
        panel.alphaValue = 1
        panel.makeKeyAndOrderFront(nil)
        ensureMenuKeyboard().markPanelOpened()
        installOutsideClickMonitor()
    }

    @MainActor
    private func configureGlobalHotKey() {
        GlobalHotKeyService.shared.onTrigger = { [weak self] in
            self?.toggleMenuFromHotKey()
        }
        GlobalHotKeyService.shared.apply(settings: AppState.shared.settings)
    }

    @MainActor
    func toggleMenuFromHotKey() {
        guard let panel = menuPanel, let button = statusItem?.button else { return }
        if panel.isVisible {
            hideMenuPanel()
            return
        }
        Task { @MainActor in TrustedNetworks.shared.refreshForMenu() }
        positionMenuPanel(panel, below: button)
        panel.alphaValue = 1
        panel.makeKeyAndOrderFront(nil)
        ensureMenuKeyboard().markPanelOpened()
        installOutsideClickMonitor()
    }

    @MainActor
    private func showStatusContextMenu() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Open TidalDrift", action: #selector(openMenuFromContextMenu(_:)), keyEquivalent: ""))
        let keepAwakeItem = NSMenuItem(title: "Keep Mac Awake", action: #selector(toggleKeepAwakeFromContextMenu(_:)), keyEquivalent: "")
        keepAwakeItem.state = KeepAwakeService.shared.isEnabled ? .on : .off
        menu.addItem(keepAwakeItem)
        menu.addItem(NSMenuItem(title: "Rescan Nearby Devices", action: #selector(rescanNearbyDevices(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Add Device by IP…", action: #selector(showAddDeviceWindow(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Receive iPhone or iPad Screen…", action: #selector(showMobileReceiver(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(showSettingsWindow(_:)), keyEquivalent: ","))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit TidalDrift", action: #selector(requestQuit(_:)), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        if let button = statusItem?.button {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button)
        }
    }

    @MainActor
    @objc func showMobileReceiver(_ sender: Any?) {
        runAfterMenuDismissed {
            Task { @MainActor in
                MobileReceiver.shared.show()
            }
        }
    }

    @MainActor
    @objc func showAddDeviceWindow(_ sender: Any?) {
        hideMenuPanel()
        if let existing = addDeviceWindow {
            AppWindowPresentation.presentStandardWindow(existing)
            return
        }

        let sheet = AddDeviceSheet { [weak self] in
            self?.addDeviceWindow?.close()
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Add Device by IP"
        window.contentView = NSHostingView(rootView: sheet)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        AppWindowPresentation.presentStandardWindow(window)
        addDeviceWindow = window
    }

    @objc func rescanNearbyDevices(_ sender: Any?) {
        let discovery = NetworkDiscoveryService.shared
        discovery.refreshScan()
        Task {
            guard let ip = NetworkUtils.getLocalIPAddress() else { return }
            await discovery.scanSubnet(baseIP: ip)
        }
    }

    @MainActor
    @objc private func openMenuFromContextMenu(_ sender: Any?) {
        guard let panel = menuPanel, let button = statusItem?.button else { return }
        Task { @MainActor in TrustedNetworks.shared.refreshForMenu() }
        positionMenuPanel(panel, below: button)
        panel.alphaValue = 1
        panel.makeKeyAndOrderFront(nil)
        ensureMenuKeyboard().markPanelOpened()
        installOutsideClickMonitor()
    }

    @MainActor
    @objc private func toggleKeepAwakeFromContextMenu(_ sender: Any?) {
        KeepAwakeService.shared.toggle()
    }

    @objc func requestQuit(_ sender: Any?) {
        hideMenuPanel()
        DispatchQueue.main.async {
            NSApp.terminate(sender)
        }
    }

    func setMenuBarIconVisible(_ visible: Bool) {
        statusItem?.isVisible = visible
        if !visible {
            hideMenuPanel()
        }
    }

    /// Position the panel directly below the status item, horizontally
    /// centered under it, clamped to the screen's visible frame so the
    /// right edge never falls off-screen. This is the whole point of
    /// going from NSPopover → NSPanel: AppKit will never flip us above.
    private func positionMenuPanel(_ panel: NSWindow, below button: NSStatusBarButton) {
        // Headless Macs (a common screen-sharing target) can report no
        // screens at all; there is nowhere to position the panel then.
        guard let buttonWindow = button.window,
              let screen = buttonWindow.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let buttonFrameInScreen = buttonWindow.convertToScreen(button.frame)
        let screenFrame = screen.visibleFrame
        currentMenuScreenHeight = screenFrame.height

        let desiredHeight = currentMenuPanelHeight(screenVisibleHeight: screenFrame.height)
        targetMenuPanelHeight = desiredHeight
        let targetFrame = MenuBarDeviceListPolicy.default.panelFrame(
            width: Self.menuPanelWidth,
            height: desiredHeight,
            below: buttonFrameInScreen,
            in: screenFrame
        )
        panel.setFrame(targetFrame, display: false)
        updateMenuPanelContentFrame(size: targetFrame.size)
    }

    private func resizeMenuPanel(toContentHeight contentHeight: CGFloat) {
        guard let panel = menuPanel, panel.isVisible,
              let button = statusItem?.button,
              let buttonWindow = button.window,
              let screen = buttonWindow.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }

        let screenFrame = screen.visibleFrame
        let targetHeight = MenuBarDeviceListPolicy.default.clampedPanelHeight(
            contentHeight: contentHeight,
            screenVisibleHeight: screenFrame.height
        )
        guard abs(targetMenuPanelHeight - targetHeight) >= 1 else { return }
        targetMenuPanelHeight = targetHeight

        let buttonFrameInScreen = buttonWindow.convertToScreen(button.frame)
        let targetFrame = MenuBarDeviceListPolicy.default.panelFrame(
            width: Self.menuPanelWidth,
            height: targetHeight,
            below: buttonFrameInScreen,
            in: screenFrame
        )

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(targetFrame, display: true)
        }
    }

    private func updateMenuPanelContentFrame(size: NSSize) {
        let frame = NSRect(origin: .zero, size: size)
        menuPanelHostingController?.rootView = makeMenuRootView()
        menuPanelHostingController?.view.frame = frame
        menuPanel?.contentView?.frame = frame
    }

    private func currentMenuPanelHeight(screenVisibleHeight: CGFloat) -> CGFloat {
        // Measure the natural height of the unscrolled menu content. The panel
        // displays this wrapped in a ScrollView, so when the content is taller
        // than the cap (or the screen) the panel scrolls instead of clipping.
        let measuring = NSHostingController(rootView: menuContentView())
        let fitting = measuring.sizeThatFits(
            in: NSSize(width: Self.menuPanelWidth, height: CGFloat.greatestFiniteMagnitude)
        )
        return MenuBarDeviceListPolicy.default.clampedPanelHeight(
            contentHeight: fitting.height,
            screenVisibleHeight: screenVisibleHeight
        )
    }

    @objc func hideMenuPanel() {
        menuPanel?.orderOut(nil)
        MainActor.assumeIsolated {
            menuKeyboard?.markPanelClosed()
        }
        removeOutsideClickMonitor()
    }

    /// Hides the menu panel, then runs `action` on the next main-queue turn.
    /// Does not call `NSApp.activate` — activating the accessory app from menu
    /// actions was leaving the TD status item unclickable after Metal stream
    /// and permission flows.
    func runAfterMenuDismissed(_ action: @escaping () -> Void) {
        hideMenuPanel()
        DispatchQueue.main.async(execute: action)
    }

    /// Run a modal `NSAlert` after activating TidalDrift. Without activation,
    /// the alert window appears behind whatever app was last in front and the
    /// `runModal()` call blocks the main thread on a dialog the user cannot
    /// see — the canonical "menu bar froze" symptom.
    private func presentModalAlert(_ configure: (NSAlert) -> Void) -> NSApplication.ModalResponse {
        hideMenuPanel()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        configure(alert)
        alert.window.level = .modalPanel
        return alert.runModal()
    }

    func showMetalStreamUnavailableAlert() {
        DispatchQueue.main.async { [weak self] in
            _ = self?.presentModalAlert { alert in
                alert.messageText = "LocalCast Unavailable"
                alert.informativeText = "Could not connect to the remote LocalCast host. "
                    + "Make sure TidalDrift is running on the remote Mac with LocalCast Host enabled."
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
            }
        }
    }

    func showMetalStreamingPermissionAlert(message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let response = self.presentModalAlert { alert in
                alert.messageText = "LocalCast Permission Required"
                alert.informativeText = message
                    + "\n\nGrant Screen Recording to host LocalCast streams, "
                    + "and Accessibility to accept remote input control from viewers."
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Open Screen Recording Settings")
                alert.addButton(withTitle: "Open Accessibility Settings")
                alert.addButton(withTitle: "Cancel")
            }
            switch response {
            case .alertFirstButtonReturn:
                AppWindowPresentation.openSystemSettings(
                    urlString: AppWindowPresentation.screenRecordingSettingsURL
                )
            case .alertSecondButtonReturn:
                AppWindowPresentation.openSystemSettings(
                    urlString: AppWindowPresentation.accessibilitySettingsURL
                )
            default:
                break
            }
        }
    }

    /// Close the panel when the user clicks anywhere outside it.
    ///
    /// We keep the monitor surface area as small as possible. The local
    /// monitor only handles the Escape key — never mouse events — because a
    /// local monitor that decides whether to swallow a mouse event has to
    /// run before AppKit dispatches that event to the SwiftUI control under
    /// the cursor, and any bug in our hit-test there blocks button clicks.
    /// Outside-clicks (in other apps or on our status item) are handled by
    /// the global monitor.
    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()

        localMenuPanelMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown]
        ) { [weak self] event in
            guard let self, let panel = self.menuPanel, panel.isVisible else {
                return event
            }
            if let window = event.window, window !== panel {
                return event
            }
            let action = MainActor.assumeIsolated {
                self.ensureMenuKeyboard().handleKeyDown(
                    keyCode: event.keyCode,
                    modifierFlags: event.modifierFlags
                )
            }
            switch action {
            case .closePanel:
                self.scheduleHideMenuPanel()
                return nil
            case .handled:
                return nil
            case .passthrough:
                return event
            }
        }

        globalMenuPanelMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self else { return }
            // Status-item clicks are handled only by `toggleMenu`. If we also
            // hide here and set a "ignore next click" flag, a missed action
            // delivery leaves TD stuck until the user clicks twice.
            if self.eventIsInsideStatusItem(event) {
                return
            }
            self.scheduleHideMenuPanel()
        }
    }

    /// Hide the panel on the next run-loop tick to avoid closing the window
    /// synchronously inside an AppKit event handler — that re-entry was a
    /// likely cause of the apparent freeze where the panel would open and
    /// SwiftUI controls would stop responding.
    private func scheduleHideMenuPanel() {
        DispatchQueue.main.async { [weak self] in
            self?.hideMenuPanel()
        }
    }

    private func eventIsInsideStatusItem(_ event: NSEvent) -> Bool {
        guard let button = statusItem?.button, let buttonWindow = button.window else { return false }
        let screenPoint = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
        let buttonFrame = buttonWindow.convertToScreen(button.frame)
        return buttonFrame.contains(screenPoint)
    }

    private func removeOutsideClickMonitor() {
        if let monitor = localMenuPanelMonitor {
            NSEvent.removeMonitor(monitor)
            localMenuPanelMonitor = nil
        }
        if let monitor = globalMenuPanelMonitor {
            NSEvent.removeMonitor(monitor)
            globalMenuPanelMonitor = nil
        }
    }

    /// Show a small HUD whenever a Wake-on-LAN connect is pending. Without
    /// this, the user clicks Metal Stream / Screen Share on a sleeping Mac,
    /// the menu dismisses, and nothing visible happens for up to 30 seconds
    /// while we wait for the host to come up — which reads as a freeze.
    @MainActor
    private func observeWakeProgress() {
        wakeProgressCancellable = WakeProgressTracker.shared.$current
            .receive(on: DispatchQueue.main)
            .sink { [weak self] wake in
                guard let self else { return }
                if wake == nil {
                    self.hideWakeProgressHUD()
                } else if self.wakeProgressWindow == nil {
                    self.showWakeProgressHUD()
                }
            }
    }

    private func showWakeProgressHUD() {
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 110),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.contentView = NSHostingView(rootView: WakeProgressHUDView())

        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let origin = NSPoint(
                x: visible.maxX - 320 - 16,
                y: visible.maxY - 110 - 16
            )
            window.setFrameOrigin(origin)
        }

        window.orderFrontRegardless()
        wakeProgressWindow = window
    }

    @MainActor
    private func observeLiveStatusBadge() {
        statusBadgeCancellable = Publishers.CombineLatest4(
            LocalCastService.shared.$isHosting,
            LocalCastService.shared.$viewerState,
            TidalTransferInbox.shared.$enabled,
            KeepAwakeService.shared.$isEnabled
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] isHosting, viewerState, transferReceiving, keepAwakeEnabled in
            guard let button = self?.statusItem?.button else { return }
            let isActive = isHosting || transferReceiving || keepAwakeEnabled
            button.image = TidalDriftMenuBarIcon.image(active: isActive)

            var states: [String] = []
            if isHosting {
                states.append(viewerState == .streaming ? "Sharing via LocalCast" : "Hosting LocalCast")
            }
            if transferReceiving {
                states.append("Receiving Tidal Transfer")
            }
            if keepAwakeEnabled {
                states.append("Keeping Mac Awake")
            }
            button.toolTip = states.isEmpty ? "TidalDrift" : "TidalDrift · " + states.joined(separator: " · ")
        }
    }

    private func hideWakeProgressHUD() {
        wakeProgressWindow?.orderOut(nil)
        wakeProgressWindow = nil
    }

    static func startPeerServicesIfEnabled(
        settings: AppSettings,
        startAdvertising: () -> Void,
        startDiscovery: () -> Void
    ) {
        guard settings.peerDiscoveryEnabled else { return }
        startAdvertising()
        startDiscovery()
    }

    private func startNetworkServices() {
        // Keep service ownership on the main actor/runloop. Moving the whole
        // bring-up to a background queue broke assumptions in the discovery
        // services (published state, timers, settings bindings). Expensive
        // probes/fallbacks run on their own queues inside those services.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NetworkDiscoveryService.shared.startPeriodicScanning(
                interval: AppState.shared.settings.scanInterval
            )
            Self.startPeerServicesIfEnabled(
                settings: AppState.shared.settings,
                startAdvertising: { TidalDriftPeerService.shared.startAdvertising() },
                startDiscovery: { TidalDriftPeerService.shared.startDiscovery() }
            )
            SpeedTestService.shared.startResponder()
            _ = TidalDropService.shared

            if LocalCastConfiguration.autoHostEnabled() {
                Task {
                    do {
                        try await LocalCastService.shared.startHosting()
                    } catch {
                        print("LocalCast: Auto-host failed: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    /// Public entry point for the Troubleshooting view's "Repair Permissions"
    /// button. Shows the same window the previous build opened on launch, but
    /// only on explicit user request.
    @MainActor
    @objc func showPermissionRepairFromMenu(_ sender: Any?) {
        showPermissionRepairWindow(message: nil)
    }

    @MainActor
    func showPermissionRepairWindow(message: String? = nil) {
        if let existing = permissionRepairWindow {
            AppWindowPresentation.presentStandardWindow(existing)
            return
        }

        let view = VStack(alignment: .leading, spacing: 12) {
            Text("TidalDrift Permissions")
                .font(.title2)
                .fontWeight(.bold)
            Text("Review and repair macOS permissions for Screen Recording, Local Network, Accessibility, and Input Monitoring.")
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            PermissionDiagnosticView()
        }
        .padding(20)
        .frame(width: 620, height: 680)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 680),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "TidalDrift Permissions"
        window.contentView = NSHostingView(rootView: view)
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        AppWindowPresentation.presentStandardWindow(window)
        permissionRepairWindow = window
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(
            NotificationGate.foregroundPresentationOptions(settings: AppState.shared.settings)
        )
    }
}
