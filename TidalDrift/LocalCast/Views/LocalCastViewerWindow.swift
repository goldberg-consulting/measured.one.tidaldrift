import SwiftUI
import MetalKit
import Combine
import VideoToolbox

/// Non-interactive render-surface fallback so AppKit `hitTest(_:)` never
/// swallows clicks intended for SwiftUI overlay controls layered above it.
final class LocalCastPassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private final class LocalCastDropView<Content: View>: NSHostingView<Content> {
    var acceptsDrop: ((NSDraggingInfo) -> Bool)?
    var receiveDrop: ((NSDraggingInfo) -> Bool)?
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptsDrop?(sender) == true ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard acceptsDrop?(sender) == true else { return false }
        return receiveDrop?(sender) ?? false
    }
}

/// Drops must land on visible video, rather than a letterbox or local control.
/// Coordinates use the same top-left normalized space as remote pointer input.
enum LocalCastDropCoordinates {
    static func normalized(_ point: CGPoint, videoRect: CGRect, flipped: Bool) -> ClipboardDropPoint? {
        guard videoRect.width > 0, videoRect.height > 0,
              point.x.isFinite, point.y.isFinite,
              videoRect.contains(point) else { return nil }
        let x = (point.x - videoRect.minX) / videoRect.width
        let y = (point.y - videoRect.minY) / videoRect.height
        return ClipboardDropPoint(x: x, y: flipped ? y : 1 - y)
    }

    /// Clamp an out-of-bounds point (e.g. an active remote drag pulled past a
    /// window/video edge or across overlay chrome) onto the nearest video edge.
    static func clampedNormalized(_ point: CGPoint, videoRect: CGRect, flipped: Bool) -> ClipboardDropPoint? {
        guard videoRect.width > 0, videoRect.height > 0,
              point.x.isFinite, point.y.isFinite else { return nil }
        let clampedX = min(max(point.x, videoRect.minX), videoRect.maxX)
        let clampedY = min(max(point.y, videoRect.minY), videoRect.maxY)
        let x = (clampedX - videoRect.minX) / videoRect.width
        let y = (clampedY - videoRect.minY) / videoRect.height
        return ClipboardDropPoint(x: x, y: flipped ? y : 1 - y)
    }
}

class LocalCastViewerWindowController: NSWindowController, ClientSessionDelegate {
    private static var openViewerCount = 0
    private static var previousActivationPolicy: NSApplication.ActivationPolicy = .accessory
    private var registeredViewer = false
    private let device: DiscoveredDevice
    private let clientSession: ClientSession
    private var appControlPanel: AppControlPanelController?
    var deviceIdentity: String { device.identityKey }
    var canResumeViewing: Bool {
        clientSession.reconnectableCause == nil && Self.canResumeViewing(
            didCleanup: didCleanup,
            connectionPhase: clientSession.connectionPhase,
            authError: clientSession.authError,
            capturePauseMessage: clientSession.capturePauseMessage,
            canRetryPicture: clientSession.canRetryPicture
        )
    }

    static func canResumeViewing(
        didCleanup: Bool,
        connectionPhase: ConnectionPhase,
        authError: String?,
        capturePauseMessage: String?,
        canRetryPicture: Bool
    ) -> Bool {
        guard !didCleanup, authError == nil, capturePauseMessage == nil, !canRetryPicture else {
            return false
        }
        switch connectionPhase {
        case .disconnected, .videoTimeout, .firewallBlocked, .noRoute, .authFailed:
            return false
        default:
            return true
        }
    }
    private var localMonitors: [Any] = []
    private let keyboardTap = RemoteKeyboardTap()
    private var keyboardTapActive = false
    private var inputRouting = ViewerInputRouting()
    private var inputCoalescer: ViewerInputCoalescer?
    private var remoteCursor: NSCursor?
    private var pointerInsideVideo = false
    private var capturesRemoteInput: Bool {
        clientSession.canControl && clientSession.inputCaptureEnabled && !clientSession.isOverlayActive
    }
    private var cancellables = Set<AnyCancellable>()
    private var hasSizedToRemote = false
    private(set) var didCleanup = false
    private var interceptedPasteKey = false
    
    /// Called when the window is closed so the owner can release its strong reference.
    var onClose: ((LocalCastViewerWindowController) -> Void)?
    
    init(device: DiscoveredDevice, session: ClientSession) {
        lcDebug("🎮 LocalCastViewerWindowController: INIT START for \(device.name)")
        
        self.device = device
        self.clientSession = session
        
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        
        window.title = "\(device.name) - LocalCast"
        window.isReleasedWhenClosed = false
        window.center()
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.fullScreenPrimary]
        window.titlebarAppearsTransparent = true
        
        // Set up direct CAMetalLayer view driven off the main thread
        let metalDevice = MTLCreateSystemDefaultDevice()
        let metalView = metalDevice.map { LocalCastMetalView(device: $0, pixelFormat: .bgr10a2Unorm) }
        let fallbackView = LocalCastPassThroughView()
        let renderSurface: NSView = metalView ?? fallbackView
        
        var openPanel: (() -> Void)?
        let reconnect = ViewerReconnectController(device: device)
        // Wrap in hosting view with overlay
        let contentView = LocalCastContentView(
            metalView: renderSurface,
            session: session,
            tuning: LocalCastService.shared.streamingTuning,
            overlayFrames: overlayFrameStore,
            onOpenAppControl: { openPanel?() },
            reconnect: reconnect
        )
        let hostingView = LocalCastDropView(rootView: contentView)
        hostingView.registerForDraggedTypes([.fileURL, .string, .rtf, .html, .png, .tiff])
        window.contentView = hostingView
        
        super.init(window: window)

        openPanel = { [weak self] in self?.showAppControlPanel() }
        reconnect.environment = ViewerReconnectController.liveEnvironment(for: self)

        hostingView.acceptsDrop = { [weak self] sender in
            guard let self, self.capturesRemoteInput,
                  self.clientSession.remoteSupportsDrops,
                  self.videoPoint(for: sender.draggingLocation) != nil else { return false }
            let containsFiles = sender.draggingPasteboard.types?.contains(.fileURL) == true
            return !containsFiles || self.clientSession.remoteSupportsTargetedDrops
        }
        hostingView.receiveDrop = { [weak self] sender in
            guard let self, let point = self.videoPoint(for: sender.draggingLocation) else { return false }
            return self.clientSession.receiveDrop(from: sender.draggingPasteboard, at: point)
        }
        
        window.delegate = self
        guard let metalView, let renderer = MetalRenderer(metalView: metalView) else {
            session.connectionStatus = "Metal video rendering is unavailable on this Mac."
            session.connectionPhase = .disconnected
            window.contentView = NSHostingView(rootView:
                Text("LocalCast requires Metal video rendering, which could not be initialized on this Mac.")
                    .font(.body)
                    .padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("LocalCast unavailable. Metal video rendering could not be initialized."))
            return
        }
        session.renderer = renderer
        session.delegate = self
        session.displayProfileProvider = { [weak self] in
            self?.currentDisplayProfile()
        }
        session.onRemoteCursorChanged = { [weak self] cursor in
            self?.remoteCursor = cursor
            self?.applyEffectiveCursor()
        }
        inputCoalescer = ViewerInputCoalescer(flushIntervalSeconds: 0.002, queue: .main) { [weak session] input in
            session?.sendInput(input)
        }
        
        lcDebug("🎮 LocalCastViewerWindowController: Calling setupInputCapture()...")
        
        // Set up input capture
        setupInputCapture()
        
        lcDebug("🎮 LocalCastViewerWindowController: INIT COMPLETE ✓")
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }
    
    // MARK: - ClientSessionDelegate
    
    func clientSession(_ session: ClientSession, didDisconnectWithReason reason: String) {
        // Handle disconnect if needed
    }
    
    /// Size a new viewer window in logical points so incoming physical pixels
    /// open at 1:1 on Retina displays whenever they fit inside the screen.
    static func initialWindowSize(remotePixels: CGSize, backingScaleFactor: CGFloat, visibleFrame: CGRect) -> CGSize {
        guard remotePixels.width > 0, remotePixels.height > 0 else { return CGSize(width: 1280, height: 720) }
        let density = max(1, backingScaleFactor)
        let logicalWidth = remotePixels.width / density
        let logicalHeight = remotePixels.height / density
        guard visibleFrame.width > 0, visibleFrame.height > 0 else {
            return CGSize(width: logicalWidth, height: logicalHeight)
        }
        let maxWidth = visibleFrame.width * 0.85
        let maxHeight = visibleFrame.height * 0.85
        let scale = min(maxWidth / logicalWidth, maxHeight / logicalHeight, 1.0)
        return CGSize(width: (logicalWidth * scale).rounded(), height: (logicalHeight * scale).rounded())
    }

    func clientSession(_ session: ClientSession, didUpdateResolution size: CGSize) {
        DispatchQueue.main.async {
            guard let window = self.window else { return }
            
            lcDebug("🌊 LocalCast: Remote resolution updated to \(size.width)x\(size.height)")
            
            // Size the viewer to the remote screen once, on the first
            // resolution we learn. Keyed off a flag rather than "is the window
            // still 1280x720": with the host now rebuilding capture whenever
            // the streamed window resizes, a viewer that happened to be at the
            // default size could be resized here, forward that size to the
            // host, and get resized again by the resulting resolution change.
            if !self.hasSizedToRemote {
                self.hasSizedToRemote = true
                let screen = window.screen ?? NSScreen.main
                let targetSize = Self.initialWindowSize(
                    remotePixels: size,
                    backingScaleFactor: screen?.backingScaleFactor ?? 1.0,
                    visibleFrame: screen?.visibleFrame ?? .zero
                )
                let newFrame = NSRect(origin: window.frame.origin, size: targetSize)
                window.setFrame(newFrame, display: true, animate: true)
                self.overlayFrameStore.refreshAnchors()
            }
        }
    }
    
    /// Frames of the viewer's own overlay controls, in content-view
    /// coordinates, tracked by live AppKit frame anchors so the mouse monitor
    /// always passes clicks through to them instead of forwarding to the host.
    let overlayFrameStore = ViewerOverlayFrames()

    private func videoPoint(for windowPoint: CGPoint) -> ClipboardDropPoint? {
        guard let window, let renderer = clientSession.renderer else { return nil }
        return Self.videoPoint(for: windowPoint, in: window, overlayFrames: overlayFrameStore, renderer: renderer)
    }
    
    static let capturedMouseEventMask: NSEvent.EventTypeMask = [
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
        .otherMouseDown, .otherMouseUp,
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .scrollWheel
    ]

    private func setupInputCapture() {
        if Self.openViewerCount == 0 {
            Self.previousActivationPolicy = NSApp.activationPolicy()
            NSApp.setActivationPolicy(.regular)
        }
        Self.openViewerCount += 1
        registeredViewer = true
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(window?.contentView)

        let mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.capturedMouseEventMask) { [weak self] event in
            guard let self, let window = self.window, event.window == window else { return event }
            guard window.isKeyWindow else {
                if event.type == .leftMouseDown, window.contentLayoutRect.contains(event.locationInWindow) {
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                }
                return event
            }
            guard self.capturesRemoteInput else {
                if self.pointerInsideVideo {
                    self.pointerInsideVideo = false
                    NSCursor.arrow.set()
                }
                return event
            }
            let rawVideoPoint = self.videoPoint(for: event.locationInWindow)
            let inside = rawVideoPoint != nil
            if inside != self.pointerInsideVideo || (inside && self.remoteCursor != nil) {
                self.pointerInsideVideo = inside
                self.applyEffectiveCursor()
            }
            if event.type == .scrollWheel {
                guard let rawVideoPoint else { return event }
                let scrollInput = InputInjector.RemoteInput.scroll(
                    deltaX: event.scrollingDeltaX,
                    deltaY: event.scrollingDeltaY,
                    precise: event.hasPreciseScrollingDeltas,
                    position: CGPoint(x: rawVideoPoint.x, y: rawVideoPoint.y),
                    phase: RemoteScrollPhase.encode(event.phase),
                    momentumPhase: RemoteScrollPhase.encode(event.momentumPhase)
                )
                self.sendCoalescedInput(scrollInput)
            } else {
                let point = self.resolvePointerPoint(for: event, rawVideoPoint: rawVideoPoint)
                guard let input = self.inputRouting.pointer(event: event, at: point) else { return event }
                self.sendCoalescedInput(input)
            }
            return nil
        }

        localMonitors.append(mouseMonitor as Any)
        setupKeyboardCapture()
    }

    private func sendCoalescedInput(_ input: InputInjector.RemoteInput) {
        if let inputCoalescer {
            inputCoalescer.enqueue(input)
        } else {
            clientSession.sendInput(input)
        }
    }

    private func applyEffectiveCursor() {
        let target: NSCursor
        if let window, window.isKeyWindow, capturesRemoteInput, pointerInsideVideo {
            target = remoteCursor ?? .arrow
        } else {
            target = .arrow
        }
        if NSCursor.current !== target {
            target.set()
        }
    }

    /// Keyboard: prefer a CGEventTap so system shortcuts (Cmd+Space, Cmd+Tab,
    /// Mission Control, screenshot combos) forward to the host instead of being
    /// swallowed locally. Falls back to an NSEvent monitor (ordinary keys only)
    /// if the tap can't be created (e.g. Accessibility not granted).
    private func setupKeyboardCapture() {
        keyboardTap.shouldCapture = { [weak self] in
            guard let self, let window = self.window else { return false }
            return window.isKeyWindow && self.capturesRemoteInput
        }
        keyboardTap.shouldKeepSpacesShortcutsLocal = { [weak self] in
            guard let self, let window = self.window else { return false }
            let mode = LocalCastConfiguration.spacesShortcutMode()
            return mode.keepsSpacesShortcutsLocal(isFullScreen: window.styleMask.contains(.fullScreen))
        }
        keyboardTap.onToggleCapture = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.clientSession.canControl else { return }
                self.clientSession.inputCaptureEnabled.toggle()
            }
        }
        keyboardTap.onKey = { [weak self] keyCode, modifiers, down in
            self?.forwardKey(keyCode, modifiers: modifiers, down: down)
        }
        keyboardTapActive = keyboardTap.start()

        ViewerInputRouting.observeCaptureLoss(in: clientSession) { [weak self] in
            self?.releaseHeldInput()
        }
        .store(in: &cancellables)

        // Keep local escape/toggle shortcuts installed even when the tap exists.
        // A tap passes events through while capture is off; without this monitor
        // Cmd+Shift+I could disable capture but never re-enable it.
        let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                guard let self = self else { return event }
                guard let window = self.window else { return event }
                guard event.window == window else { return event }
                // Cmd+W belongs to the host during remote capture, just like
                // Copy and Paste. Only close locally after capture is released.
                if !self.clientSession.canControl || !self.clientSession.inputCaptureEnabled,
                   !self.clientSession.isOverlayActive,
                   event.keyCode == 13, event.modifierFlags.contains(.command) {
                    if event.type == .keyDown { window.performClose(nil) }
                    return nil
                }

                // Cmd+Shift+I toggles input capture
                if self.clientSession.canControl, event.type == .keyDown,
                   event.modifierFlags.contains(.command),
                   event.modifierFlags.contains(.shift),
                   event.keyCode == 34 {
                    DispatchQueue.main.async {
                        self.clientSession.inputCaptureEnabled.toggle()
                    }
                    return nil
                }

                guard self.capturesRemoteInput, window.isKeyWindow, !self.keyboardTapActive else { return event }
                self.handleKeyEvent(event)
                return nil
            }
        localMonitors.append(keyMonitor as Any)
    }
    
    private func handleKeyEvent(_ event: NSEvent) {
        let modifiers = UInt64(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
        if event.type == .flagsChanged {
            guard let down = ModifierKey.isPress(keyCode: event.keyCode, flags: CGEventFlags(rawValue: modifiers)) else { return }
            forwardKey(event.keyCode, modifiers: modifiers, down: down)
        } else {
            forwardKey(event.keyCode, modifiers: modifiers, down: event.type == .keyDown)
        }
    }

    private func forwardKey(_ keyCode: UInt16, modifiers: UInt64, down: Bool) {
        if handlePasteKey(keyCode: keyCode, modifiers: modifiers, down: down) { return }
        if down { noteCopyKey(keyCode: keyCode, modifiers: modifiers) }
        if let input = inputRouting.key(keyCode, modifiers: modifiers, down: down) {
            sendCoalescedInput(input)
        }
    }

    /// Send the clipboard and paste intent together. Forwarding Cmd-V as a
    /// separate input datagram races both the poll timer and bulk transfers.
    private func handlePasteKey(keyCode: UInt16, modifiers: UInt64, down: Bool) -> Bool {
        guard keyCode == 9 else { return false }
        if !down, interceptedPasteKey {
            interceptedPasteKey = false
            return true
        }
        guard down, CGEventFlags(rawValue: modifiers).contains(.maskCommand) else { return false }
        // A held V produces key repeats; one physical paste is one action.
        if !interceptedPasteKey {
            interceptedPasteKey = true
            clientSession.sendPaste(modifiers: modifiers)
        }
        return true
    }

    private func noteCopyKey(keyCode: UInt16, modifiers: UInt64) {
        if keyCode == 8 || keyCode == 7, CGEventFlags(rawValue: modifiers).contains(.maskCommand) {
            clientSession.noteRemoteCopy()
        }
    }

    private func releaseHeldInput() {
        interceptedPasteKey = false
        pointerInsideVideo = false
        NSCursor.arrow.set()
        inputCoalescer?.reset()
        keyboardTap.releaseHeldModifiers()
        inputRouting.releaseAll().forEach(clientSession.sendInput)
    }

    deinit {
        cleanup()
    }

    /// The panel borrows the viewer's session. Only the viewer disconnects it.
    func showAppControlPanel() {
        if appControlPanel == nil {
            let panel = AppControlPanelController(device: device, session: clientSession) { [weak self] in
                self?.showWindow(nil)
            }
            panel.onClose = { [weak self] in self?.appControlPanel = nil }
            appControlPanel = panel
        }
        appControlPanel?.showWindow(nil)
        appControlPanel?.window?.makeKeyAndOrderFront(nil)
    }

    private func cleanup() {
        guard !didCleanup else { return }
        didCleanup = true
        appControlPanel?.close()
        appControlPanel = nil
        if registeredViewer {
            registeredViewer = false
            Self.openViewerCount -= 1
            if Self.openViewerCount == 0 { NSApp.setActivationPolicy(Self.previousActivationPolicy) }
        }

        cancellables.removeAll()
        releaseHeldInput()
        remoteCursor = nil
        inputCoalescer = nil
        keyboardTap.stop()
        keyboardTapActive = false
        pendingViewerSizeSend?.cancel()
        pendingViewerSizeSend = nil
        for monitor in localMonitors {
            NSEvent.removeMonitor(monitor)
        }
        localMonitors.removeAll()
        clientSession.disconnect()
        // The renderer owns the MTKView, its CAMetalLayer, the texture cache
        // and the last decoded frames; the session outlives this window.
        clientSession.renderer = nil
        onClose?(self)
        onClose = nil
    }

    override func close() {
        cleanup()
        super.close()
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        // Connecting is asynchronous: another window can become key between
        // construction and presentation. Ordering front alone does not activate.
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(sender)
    }
    
    // MARK: - Viewer → Remote Window Resize
    
    /// Coalesces the resize notifications a full-screen transition or a Stage
    /// Manager tile fires in quick succession. Each one that reaches the host
    /// resizes the remote window and rebuilds its capture, so sending the
    /// intermediate sizes costs a keyframe apiece for geometry that is already
    /// stale by the time it arrives.
    private var pendingViewerSizeSend: DispatchWorkItem?

    private func sendViewerSize() {
        pendingViewerSizeSend?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let contentView = self.window?.contentView else { return }
            let size = contentView.frame.size
            guard size.width > 0 && size.height > 0 else { return }
            lcDebug("📐 Viewer content resized to \(size.width)x\(size.height) — forwarding to host")
            self.clientSession.sendWindowResize(width: size.width, height: size.height)
        }
        pendingViewerSizeSend = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// Recompute the render pause from the window's actual state. This used to
    /// be driven only by occlusion notifications, so a full-screen transition,
    /// a Space switch, or another app covering the viewer could leave the
    /// display link paused after the viewer came back: frames kept arriving and
    /// decoding but nothing was ever presented, and the stream looked frozen.
    /// Every event that can change visibility funnels through here instead.
    private func syncRenderPause() {
        guard let window = self.window else { return }
        let visible = !window.isMiniaturized
            && (window.occlusionState.contains(.visible) || window.isKeyWindow || window.isMainWindow)
        clientSession.renderer?.setPaused(!visible, reason: .notVisible)
    }
}

// MARK: - NSWindowDelegate (resize sync)

extension LocalCastViewerWindowController: NSWindowDelegate {
    /// Mouse and drop input both use the visible Metal surface, excluding the
    /// title bar, letterbox and controls in hosting-view coordinates.
    static func videoPoint(
        for windowPoint: CGPoint,
        in window: NSWindow,
        overlayFrames: ViewerOverlayFrames,
        renderer: MetalRenderer
    ) -> ClipboardDropPoint? {
        guard window.contentLayoutRect.contains(windowPoint),
              let contentView = window.contentView else { return nil }
        let contentPoint = contentView.convert(windowPoint, from: nil)
        guard !overlayFrames.contains(contentPoint) else { return nil }
        return LocalCastDropCoordinates.normalized(
            renderer.viewPoint(fromWindowPoint: windowPoint),
            videoRect: renderer.videoRect, flipped: renderer.isViewFlipped)
    }

    /// Map an active remote drag onto `[0, 1] x [0, 1]` even when the pointer
    /// crosses past a window/video edge or across local overlay chrome.
    static func clampedVideoPoint(
        for windowPoint: CGPoint,
        renderer: MetalRenderer
    ) -> ClipboardDropPoint? {
        LocalCastDropCoordinates.clampedNormalized(
            renderer.viewPoint(fromWindowPoint: windowPoint),
            videoRect: renderer.videoRect,
            flipped: renderer.isViewFlipped
        )
    }

    func resolvePointerPoint(for event: NSEvent, rawVideoPoint: ClipboardDropPoint?) -> CGPoint? {
        let resolved: ClipboardDropPoint?
        if let rawVideoPoint {
            resolved = rawVideoPoint
        } else if inputRouting.continuesRemoteDrag(for: event),
                  let renderer = clientSession.renderer {
            resolved = Self.clampedVideoPoint(for: event.locationInWindow, renderer: renderer)
        } else {
            resolved = nil
        }
        return resolved.map { CGPoint(x: $0.x, y: $0.y) }
    }

    func windowWillClose(_ notification: Notification) {
        cleanup()
    }

    /// Fires at the end of a drag-to-resize.
    func windowDidEndLiveResize(_ notification: Notification) {
        overlayFrameStore.refreshAnchors()
        sendViewerSize()
    }
    
    /// Fires for non-drag resizes (double-click title bar, Stage Manager tile, etc.).
    func windowDidResize(_ notification: Notification) {
        overlayFrameStore.refreshAnchors()
        guard let window = self.window, !window.inLiveResize else { return }
        sendViewerSize()
    }

    /// Pause the Metal display link while the viewer cannot be seen
    /// (miniaturized, fully covered, or on another Space). Rendering an
    /// invisible window burned GPU/CPU at the display refresh rate.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        syncRenderPause()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        syncRenderPause()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        syncRenderPause()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        keyboardTap.setEnabled(true)
        syncRenderPause()
    }

    /// Losing key (Cmd+Tab, clicking another window) means no release for a
    /// held key or mouse button will reach the viewer. Let the host go, and
    /// stop the session-wide tap from touching every keystroke meant for
    /// other apps.
    func windowDidResignKey(_ notification: Notification) {
        releaseHeldInput()
        keyboardTap.setEnabled(false)
    }

    func windowDidBecomeMain(_ notification: Notification) {
        syncRenderPause()
    }

    /// Full screen changes the surface size and can move the window to another
    /// Space, either of which can leave the pause state stale. Ask for a
    /// keyframe too so the first full-screen frame is a clean one rather than a
    /// delta against whatever the drawable held.
    func windowDidEnterFullScreen(_ notification: Notification) {
        overlayFrameStore.fullScreen = true
        overlayFrameStore.refreshAnchors()
        syncRenderPause()
        clientSession.requestKeyFrame()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        overlayFrameStore.fullScreen = false
        overlayFrameStore.refreshAnchors()
        syncRenderPause()
        clientSession.requestKeyFrame()
    }

    /// Snapshot the screen backing pixels, density, refresh rate, and hardware
    /// decode capabilities for the display currently hosting the viewer window.
    private func currentDisplayProfile() -> ViewerDisplayProfile? {
        guard let screen = window?.screen ?? NSScreen.main else { return nil }
        let scale = max(1.0, screen.backingScaleFactor)
        let pixelWidth = Int((screen.frame.width * scale).rounded()) & ~1
        let pixelHeight = Int((screen.frame.height * scale).rounded()) & ~1
        let hz = max(30, min(120, screen.maximumFramesPerSecond))
        let caps = VideoColorCapabilities.current
        return ViewerDisplayProfile(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scaleFactor: Double(scale),
            maxRefreshRate: hz,
            supportsHEVCMain10: caps.decodeMain10,
            supportsHEVCMain42210: caps.decodeMain42210
        ).sanitized
    }

    /// Moving between displays changes the refresh rate the jitter buffer paces
    /// against and may change the backing pixel geometry for virtual-display matching.
    func windowDidChangeScreen(_ notification: Notification) {
        clientSession.renderer?.refreshDisplayLink()
        clientSession.sendCurrentDisplayProfile()
        syncRenderPause()
    }
}

/// Main-thread mailbox for overlay control frames in `window.contentView`
/// coordinates. Live AppKit frame anchors register here so the mouse monitor
/// always reads up-to-date rects across window animations, resizes, fullscreen
/// transitions, and panel toggles.
final class ViewerOverlayFrames: ObservableObject {
    private final class WeakAnchor {
        weak var view: OverlayFrameAnchorView?
        init(_ view: OverlayFrameAnchorView) { self.view = view }
    }

    @Published var fullScreen = false
    var frames: [CGRect] = []
    private var anchors: [UUID: WeakAnchor] = [:]
    private var anchoredFrames: [UUID: CGRect] = [:]

    var resolvedFrames: [CGRect] {
        refreshAnchors()
        return frames + anchoredFrames.values
    }

    func registerAnchor(_ view: OverlayFrameAnchorView, id: UUID) {
        anchors[id] = WeakAnchor(view)
        updateAnchor(view, id: id)
    }

    func unregisterAnchor(id: UUID) {
        anchors.removeValue(forKey: id)
        anchoredFrames.removeValue(forKey: id)
    }

    func updateAnchor(_ view: OverlayFrameAnchorView, id: UUID) {
        if anchors[id]?.view !== view {
            anchors[id] = WeakAnchor(view)
        }
        if let rect = view.contentViewRect() {
            anchoredFrames[id] = rect
        } else {
            anchoredFrames.removeValue(forKey: id)
        }
    }

    func refreshAnchors() {
        guard !anchors.isEmpty else { return }
        var staleIDs: [UUID] = []
        for (id, weakAnchor) in anchors {
            guard let view = weakAnchor.view else {
                staleIDs.append(id)
                continue
            }
            if let rect = view.contentViewRect() {
                anchoredFrames[id] = rect
            } else {
                anchoredFrames.removeValue(forKey: id)
            }
        }
        for id in staleIDs {
            anchors.removeValue(forKey: id)
            anchoredFrames.removeValue(forKey: id)
        }
    }

    func contains(_ point: CGPoint) -> Bool {
        refreshAnchors()
        if frames.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(point) }) {
            return true
        }
        return anchoredFrames.values.contains { $0.insetBy(dx: -4, dy: -4).contains(point) }
    }
}

/// Pass-through `NSView` placed behind SwiftUI overlay controls to report their
/// live `contentView`-space bounds directly from AppKit layout and window events.
final class OverlayFrameAnchorView: NSView {
    let regionID = UUID()
    weak var store: ViewerOverlayFrames?
    private weak var observedWindow: NSWindow?
    private var windowObservers: [NSObjectProtocol] = []

    deinit {
        removeWindowObservers()
        store?.unregisterAnchor(id: regionID)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        reportFrame()
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        reportFrame()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportFrame()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        reportFrame()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            removeWindowObservers()
            store?.unregisterAnchor(id: regionID)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeWindow(window)
        if window != nil {
            store?.registerAnchor(self, id: regionID)
        } else {
            store?.unregisterAnchor(id: regionID)
        }
    }

    func reportFrame() {
        guard window != nil else { return }
        store?.updateAnchor(self, id: regionID)
    }

    func detach() {
        removeWindowObservers()
        store?.unregisterAnchor(id: regionID)
        store = nil
    }

    func contentViewRect() -> CGRect? {
        guard !isHiddenOrHasHiddenAncestor,
              superview != nil,
              let contentView = window?.contentView,
              bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        let rect = convert(bounds, to: contentView)
        guard rect.width > 0, rect.height > 0,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return nil
        }
        return rect
    }

    private func observeWindow(_ newWindow: NSWindow?) {
        guard observedWindow !== newWindow else { return }
        removeWindowObservers()
        observedWindow = newWindow
        guard let newWindow else { return }
        let center = NotificationCenter.default
        let names: [NSNotification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification
        ]
        windowObservers = names.map { name in
            center.addObserver(forName: name, object: newWindow, queue: .main) { [weak self] _ in
                self?.reportFrame()
            }
        }
    }

    private func removeWindowObservers() {
        let center = NotificationCenter.default
        for token in windowObservers {
            center.removeObserver(token)
        }
        windowObservers.removeAll()
        observedWindow = nil
    }
}

private struct OverlayFrameAnchor: NSViewRepresentable {
    let store: ViewerOverlayFrames

    func makeNSView(context: Context) -> OverlayFrameAnchorView {
        let view = OverlayFrameAnchorView()
        view.store = store
        return view
    }

    func updateNSView(_ nsView: OverlayFrameAnchorView, context: Context) {
        if nsView.store !== store {
            nsView.store?.unregisterAnchor(id: nsView.regionID)
            nsView.store = store
            if nsView.window != nil {
                store.registerAnchor(nsView, id: nsView.regionID)
            }
        } else {
            nsView.reportFrame()
        }
    }

    static func dismantleNSView(_ nsView: OverlayFrameAnchorView, coordinator: ()) {
        nsView.detach()
    }
}

private extension View {
    /// Reports this view's live frame (in `window.contentView` coordinates)
    /// as a pass-through region for the viewer's mouse monitor.
    func reportOverlayFrame(to store: ViewerOverlayFrames) -> some View {
        background(
            OverlayFrameAnchor(store: store)
                .allowsHitTesting(false)
        )
    }
}

struct LocalCastContentView: View {
    let metalView: NSView
    @ObservedObject var session: ClientSession
    @ObservedObject var tuning: StreamingTuning
    @ObservedObject var overlayFrames: ViewerOverlayFrames
    var onOpenAppControl: () -> Void = {}
    var reconnect: ViewerReconnectController?
    @State private var showControlsPanel = false
    @State private var isHoveringHandle = false
    @State private var openingScreenSharing = false
    @State private var screenSharingError: String?
    @State private var controlsTab: LocalCastControlsPanel.Tab = .quality
    
    var body: some View {
        ZStack {
            MetalViewRepresentable(metalView: metalView)
                .allowsHitTesting(false)
            
            if let message = session.capturePauseMessage {
                Text(message)
                    .multilineTextAlignment(.center)
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: 380)
            } else if let reconnect, let cause = session.reconnectableCause, cause != .noResponse {
                ViewerReconnectOverlay(reason: cause.message(hostName: session.device.displayName),
                                       controller: reconnect, shortcutsEnabled: !showControlsPanel)
                    .reportOverlayFrame(to: overlayFrames)
            } else if !session.isConnected {
                connectionStatusOverlay
                    .reportOverlayFrame(to: overlayFrames)
            }
            
            // Top edge: the pill opens the tabbed Stream Controls popup
            // directly. Hover reveals the "Controls" label so it is easy to discover.
            VStack(spacing: 0) {
                Button {
                    if !session.authenticated {
                        controlsTab = .info
                    } else if !showControlsPanel, session.remoteApps.isEmpty {
                        session.requestAppList()
                    }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showControlsPanel.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showControlsPanel ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                        if isHoveringHandle || showControlsPanel {
                            Text(showControlsPanel ? "Hide" : "Controls")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, isHoveringHandle || showControlsPanel ? 10 : 0)
                    .frame(minWidth: 48, minHeight: 20)
                    .background(.black.opacity(isHoveringHandle || showControlsPanel ? 0.55 : 0.28), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(.easeInOut(duration: 0.15)) { isHoveringHandle = hovering }
                }
                .reportOverlayFrame(to: overlayFrames)
                .padding(.top, 4)
                .padding(.bottom, 4)
                .help("Stream controls (quality, apps, info)")
                
                Spacer()
            }

            // Unified, tabbed controls panel (Quality / Apps / Info).
            if showControlsPanel {
                LocalCastControlsPanel(
                    session: session,
                    tuning: tuning,
                    selectedTab: $controlsTab,
                    isPresented: $showControlsPanel,
                    onPopOutAppControl: {
                        showControlsPanel = false
                        onOpenAppControl()
                    }
                )
            }

            // Bottom status bar
            VStack {
                Spacer()
                if session.isConnected && !session.authenticated {
                    Label("View only · Unencrypted · Enable a host password to control this Mac", systemImage: "lock.open")
                        .font(.caption).padding(8).background(.black.opacity(0.8))
                        .foregroundStyle(.yellow).allowsHitTesting(false)
                } else if session.remoteAccessibilityGranted == false {
                    Text("View only: enable TidalDrift in Accessibility settings on the host Mac")
                        .font(.caption).padding(8).background(.black.opacity(0.8))
                        .foregroundStyle(.yellow).allowsHitTesting(false)
                }
                if let status = session.dropStatus {
                    VStack(spacing: 4) {
                        Text(status)
                            .font(.caption)
                        if let progress = session.dropProgress {
                            ProgressView(value: min(max(progress, 0), 1))
                                .progressViewStyle(.linear)
                                .frame(width: 220)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(.white)
                    .allowsHitTesting(false)
                }
                bottomStatusBar
            }
        }
        .onChange(of: session.isConnected) { connected in
            // Do not leave Stream Controls covering Retry Video after a stall.
            if !connected { showControlsPanel = false }
        }
        .onChange(of: showControlsPanel) { _ in syncOverlayState() }
        .onReceive(tuning.objectWillChange.debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)) { _ in
            DispatchQueue.main.async {
                session.sendQualityUpdate(tuning)
            }
        }
    }
    
    private func syncOverlayState() {
        session.isOverlayActive = showControlsPanel
    }
    
    @ViewBuilder
    private var bottomStatusBar: some View {
        HStack(spacing: 10) {
            Button {
                if session.remoteApps.isEmpty {
                    session.requestAppList()
                }
                controlsTab = .apps
                withAnimation(.easeInOut(duration: 0.2)) { showControlsPanel = true }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: session.streamingTargetName == "Full Display" ? "display" : "app.fill")
                        .font(.caption)
                    Text(session.streamingTargetName)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.9))
            }
            .buttonStyle(.plain)
            .disabled(!session.authenticated)

            Rectangle()
                .fill(.white.opacity(0.3))
                .frame(width: 1, height: 12)
            
            Button {
                session.inputCaptureEnabled.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: session.canControl && session.inputCaptureEnabled ? "keyboard.fill" : "keyboard")
                        .font(.caption)
                    Text(session.canControl && session.inputCaptureEnabled ? "Remote Control" : "View Only")
                        .font(.system(size: 11))
                }
                .foregroundStyle(session.canControl && session.inputCaptureEnabled ? .white : .white.opacity(0.5))
            }
            .buttonStyle(.plain)
            .disabled(!session.canControl)

            if session.isolatedAppPID != nil {
                Rectangle()
                    .fill(.white.opacity(0.3))
                    .frame(width: 1, height: 12)

                Button {
                    session.requestRestoreApps()
                } label: {
                    Label("Restore All", systemImage: "lock.open.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .help("Restore all hidden apps on the host Mac")
            }

            if (session.stats?.droppedPerSec ?? 0) > 0 {
                Button {
                    controlsTab = .info
                    withAnimation(.easeInOut(duration: 0.2)) { showControlsPanel = true }
                } label: {
                    Circle()
                        .fill(.orange)
                        .frame(width: 7, height: 7)
                }
                .buttonStyle(.plain)
                .help("Packet loss detected — click to view Stream Controls → Info")
            }

            if overlayFrames.fullScreen {
                Button {
                    guard let window = metalView.window, window.styleMask.contains(.fullScreen) else { return }
                    window.toggleFullScreen(nil)
                } label: {
                    Label("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 12, weight: .semibold))
                        .fixedSize()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.white.opacity(0.18), in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Return to a window and keep streaming")
            } else {
                Text("⌘⇧I")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.black.opacity(0.55), in: Capsule())
        .reportOverlayFrame(to: overlayFrames)
        .padding(.bottom, 8)
    }
}

// Unified, tabbed controls panel for the LocalCast viewer. Replaces the
// separate floating quality and app-picker menus so all stream controls live
// behind one button: Quality, Apps, and Info (stats + shortcuts).

struct LocalCastControlsPanel: View {
    enum Tab: Hashable { case quality, apps, info }

    @ObservedObject var session: ClientSession
    @ObservedObject var tuning: StreamingTuning
    @Binding var selectedTab: Tab
    @Binding var isPresented: Bool
    var onPopOutAppControl: (() -> Void)?
    @State private var expandedAppID: Int32?
    @AppStorage(LocalCastConfiguration.PreferenceKey.spacesShortcutMode)
    private var spacesShortcutMode = LocalCastConfiguration.defaultSpacesShortcutMode

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Stream Controls")
                    .font(.headline)
                Spacer()
                if selectedTab == .apps {
                    if let onPopOutAppControl {
                        Button {
                            onPopOutAppControl()
                        } label: {
                            Image(systemName: "rectangle.portrait.and.arrow.right")
                        }
                        .buttonStyle(.borderless)
                        .help("Pop out floating App Control panel")
                    }
                    Button {
                        session.requestAppList()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(session.isLoadingApps)
                    .help("Refresh remote app list")
                }
                Button {
                    withAnimation { isPresented = false }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding([.horizontal, .top])
            .padding(.bottom, 8)

            Picker("", selection: $selectedTab) {
                Text("Quality").tag(Tab.quality)
                Text("Apps").tag(Tab.apps)
                Text("Info").tag(Tab.info)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal)
            .padding(.bottom, 8)

            Divider()

            Group {
                switch selectedTab {
                case .quality: qualityTab.disabled(!session.authenticated)
                case .apps: appsTab.disabled(!session.authenticated)
                case .info: infoTab
                }
            }
        }
        .frame(width: 360, height: 460)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 20)
        .padding(40)
    }

    private var qualityTab: some View {
        ScrollView {
            StreamingQualityControlView(tuning: tuning, isLive: true)
                .padding()
        }
    }

    private var infoTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                LocalCastStatsOverlay(stats: session.stats)
                VStack(alignment: .leading, spacing: 6) {
                    Label("⌘⇧I toggles remote control", systemImage: "keyboard")
                    Label("⌘Tab and ⌘⌥Esc always stay on this Mac", systemImage: "command")
                    Label(spacesShortcutSummary, systemImage: "rectangle.3.group")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Picker("Spaces shortcuts", selection: $spacesShortcutMode) {
                    ForEach(LocalCastConfiguration.SpacesShortcutMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .controlSize(.small)
                .help("Controls whether ⌃← ⌃→ ⌃↑ switches Spaces on this Mac or on the remote Mac.")
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }

    private var spacesShortcutSummary: String {
        switch spacesShortcutMode {
        case .localAlways:
            return "⌃← ⌃→ ⌃↑ switch Spaces on this Mac · ⌃⇧← ⌃⇧→ ⌃⇧↑ on remote Mac"
        case .localInFullScreen:
            return "Full Screen: ⌃← ⌃→ ⌃↑ on this Mac · ⌃⇧← ⌃⇧→ ⌃⇧↑ on remote Mac"
        case .remoteAlways:
            return "⌃← ⌃→ ⌃↑ switch Spaces on the remote Mac"
        }
    }

    @ViewBuilder
    private var appsTab: some View {
        if session.isLoadingApps {
            VStack {
                ProgressView()
                Text("Loading apps...")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if session.remoteApps.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "app.dashed")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("No apps available")
                    .foregroundStyle(.secondary)
                Button("Refresh") {
                    session.requestAppList()
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    if let isolatedPID = session.isolatedAppPID {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.orange)
                            Text("Isolated: \(session.remoteApps.first(where: { $0.processID == isolatedPID })?.name ?? "App")")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Button("Restore All") {
                                session.requestRestoreApps()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .tint(.orange)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.1))
                    }

                    Button {
                        session.requestStreamFullDisplay()
                        isPresented = false
                    } label: {
                        HStack {
                            Image(systemName: "display")
                                .frame(width: 32, height: 32)
                                .foregroundStyle(.blue)
                            Text("Full Display")
                                .fontWeight(.medium)
                            Spacer()
                            Image(systemName: "play.circle")
                                .foregroundStyle(.green)
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(Color.blue.opacity(0.1))

                    Divider()
                        .padding(.vertical, 4)

                    ForEach(session.remoteApps, id: \.processID) { app in
                        RemoteAppRowView(
                            app: app,
                            isExpanded: expandedAppID == app.processID,
                            isIsolated: session.isolatedAppPID == app.processID,
                            onTap: {
                                withAnimation {
                                    expandedAppID = (expandedAppID == app.processID) ? nil : app.processID
                                }
                            },
                            onFocusApp: {
                                session.requestFocusApp(processID: app.processID, appName: app.name)
                            },
                            onToggleIsolate: {
                                if session.isolatedAppPID == app.processID {
                                    session.requestRestoreApps()
                                } else {
                                    session.requestIsolateApp(processID: app.processID, appName: app.name)
                                }
                            },
                            onStreamApp: {
                                session.requestStreamApp(processID: app.processID, appName: app.name)
                                isPresented = false
                            },
                            onStreamWindow: { window in
                                session.requestStreamWindow(windowID: window.windowID, windowTitle: "\(app.name) - \(window.title)")
                                isPresented = false
                            }
                        )
                    }
                }
                .padding(.vertical, 8)
            }
        }
    }
}

struct RemoteAppRowView: View {
    let app: RemoteAppInfo
    let isExpanded: Bool
    var isIsolated: Bool = false
    let onTap: () -> Void
    let onFocusApp: (() -> Void)?
    var onToggleIsolate: (() -> Void)?
    let onStreamApp: () -> Void
    let onStreamWindow: (RemoteWindowInfo) -> Void
    
    var body: some View {
        VStack(spacing: 0) {
            // App row
            Button(action: onTap) {
                HStack {
                    // App icon placeholder
                    Image(systemName: "app.fill")
                        .frame(width: 32, height: 32)
                        .foregroundStyle(.secondary)
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                            .fontWeight(.medium)
                        Text("\(app.windows.count) window\(app.windows.count == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    
                    Spacer()
                    
                    // Focus button (bring to front on host)
                    if let onFocus = onFocusApp {
                        Button {
                            onFocus()
                        } label: {
                            Image(systemName: "arrow.up.forward.app")
                                .foregroundStyle(.blue)
                        }
                        .buttonStyle(.borderless)
                        .help("Bring to front on remote Mac")
                    }

                    // Isolate / Restore button
                    if let onToggleIsolate {
                        Button {
                            onToggleIsolate()
                        } label: {
                            Image(systemName: isIsolated ? "lock.open.fill" : "lock.fill")
                                .foregroundStyle(isIsolated ? .orange : .secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(isIsolated ? "Restore all hidden apps" : "Isolate app (hide other apps on host)")
                    }
                    
                    // Stream whole app button
                    Button {
                        onStreamApp()
                    } label: {
                        Image(systemName: "play.circle")
                            .foregroundStyle(.green)
                    }
                    .buttonStyle(.borderless)
                    .help("Stream entire app")
                    
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            
            // Expanded window list
            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(app.windows, id: \.windowID) { window in
                        Button {
                            onStreamWindow(window)
                        } label: {
                            HStack {
                                Image(systemName: window.isOnScreen ? "macwindow" : "macwindow.badge.plus")
                                    .frame(width: 24)
                                    .foregroundStyle(window.isOnScreen ? .primary : .secondary)
                                
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(window.title)
                                        .lineLimit(1)
                                    Text("\(window.width) × \(window.height)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                
                                Spacer()
                                
                                Image(systemName: "play.circle")
                                    .foregroundStyle(.green)
                            }
                            .padding(.horizontal)
                            .padding(.leading, 24)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(Color.primary.opacity(0.05))
                    }
                }
            }
        }
    }
}

extension LocalCastContentView {
    @ViewBuilder
    var connectionStatusOverlay: some View {
        VStack(spacing: 16) {
            // Phase icon
            Group {
                switch session.connectionPhase {
                case .resolving, .connecting:
                    ProgressView()
                        .scaleEffect(1.5)
                case .authenticating:
                    Image(systemName: "lock.shield")
                        .font(.system(size: 36))
                        .foregroundStyle(.yellow)
                case .waking:
                    Image(systemName: "moon.zzz")
                        .font(.system(size: 36))
                        .foregroundStyle(.teal)
                case .waitingForVideo:
                    ProgressView()
                        .scaleEffect(1.5)
                case .firewallBlocked:
                    Image(systemName: "flame.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(.orange)
                case .videoTimeout:
                    Image(systemName: "video.slash")
                        .font(.system(size: 36))
                        .foregroundStyle(.yellow)
                case .noRoute:
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 36))
                        .foregroundStyle(.red)
                default:
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                }
            }
            
            Text(session.reconnectableCause?.message(hostName: session.device.displayName)
                 ?? session.pictureIssue ?? session.authError ?? session.connectionPhase.rawValue)
                .font(.system(.body, design: .rounded))
                .multilineTextAlignment(.center)
                .foregroundStyle(.primary)

            if let reconnect, session.reconnectableCause != nil {
                ViewerReconnectActions(controller: reconnect, shortcutsEnabled: !showControlsPanel)
            }
            
            if session.canRetryPicture || session.connectionPhase == .videoTimeout {
                Button("Retry Video") { session.retryPicture() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(showControlsPanel)
            }
            if session.connectionPhase == .videoTimeout || session.connectionPhase == .firewallBlocked {
                Button(openingScreenSharing ? "Opening Screen Sharing…" : "Open macOS Screen Sharing") {
                    openingScreenSharing = true
                    screenSharingError = nil
                    Task { @MainActor in
                        defer { openingScreenSharing = false }
                        do {
                            try await ScreenShareConnectionService.shared.connect(to: session.device)
                        } catch {
                            screenSharingError = error.localizedDescription
                        }
                    }
                }
                .disabled(openingScreenSharing)
                if let screenSharingError {
                    Text(screenSharingError).font(.caption).foregroundStyle(.secondary)
                }
            }
            // Extra guidance for firewall issues
            if session.connectionPhase == .firewallBlocked {
                VStack(spacing: 8) {
                    Text("On the host Mac, open:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("System Settings → Network → Firewall")
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)
                    Text("Allow incoming connections for TidalDrift.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Open Network Check") { NetworkCheckWindow.shared.show() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
                .padding(.top, 4)
            }
        }
        .padding(32)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .frame(maxWidth: 400)
    }
}

struct MetalViewRepresentable: NSViewRepresentable {
    let metalView: NSView
    
    func makeNSView(context: Context) -> NSView {
        metalView
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct LocalCastStatsOverlay: View {
    let stats: LocalCastStats?

    var body: some View {
        if let stats = stats {
            VStack(alignment: .leading, spacing: 2) {
                row("Resolution", stats.resolution.width > 0
                    ? "\(Int(stats.resolution.width))×\(Int(stats.resolution.height))" : "—")
                row("Codec", stats.codec)
                row("Mode", stats.mode)
                row("Received", "\(stats.fps) updates/s")
                row("Decoded", "\(stats.decodedFPS) frames/s")
                row("Displayed", "\(stats.displayedFPS) frames/s")
                row("Bitrate", String(format: "%.1f Mbps", stats.bitrateMbps))
                row("Network RTT", "\(Int(stats.latencyMs)) ms")
                row("Incomplete", "\(stats.droppedPerSec)/s")
                row("Recovered", "\(stats.fecRecoveredPerSec)/s")
                row("Buffer", "\(stats.bufferDepth)")
                if let decode = stats.decodeP95Ms { row("Decode p95", String(format: "%.2f ms", decode)) }
                if let interval = stats.displayIntervalP95Ms { row("Display Δ p95", String(format: "%.2f ms", interval)) }
                if let tiles = stats.refinementCount { row("Sharpened", "\(tiles) tiles") }
                if let overloads = stats.decodeOverloads { row("Queue skips", "\(overloads)") }
                if let failures = stats.decodeFailuresPerSec { row("Decode retries", "\(failures)/s") }
                if let skips = stats.presentationSkipsPerSec { row("Playback skips", "\(skips)/s") }
            }
            .padding(8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func row(_ label: String, _ value: String, warn: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(warn ? .orange : .primary)
            Spacer(minLength: 0)
        }
    }
}
