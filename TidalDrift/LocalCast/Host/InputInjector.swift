import Foundation
import CoreGraphics
import ApplicationServices
import AppKit
import OSLog

/// Virtual key codes of the modifier keys, paired with the `CGEventFlags` bit
/// each one contributes.
///
/// A `flagsChanged` event says which modifier changed but not whether it went
/// down or up, so the client recovers the direction by testing the key's own
/// bit against the new flag set, and the host uses the same table to know which
/// modifiers are still latched.
enum ModifierKey {
    static let flagsByKeyCode: [UInt16: CGEventFlags] = [
        54: .maskCommand,     // right command
        55: .maskCommand,     // left command
        56: .maskShift,       // left shift
        60: .maskShift,       // right shift
        58: .maskAlternate,   // left option
        61: .maskAlternate,   // right option
        59: .maskControl,     // left control
        62: .maskControl,     // right control
        57: .maskAlphaShift,  // caps lock
        63: .maskSecondaryFn  // fn
    ]

    static func isModifier(_ keyCode: UInt16) -> Bool {
        flagsByKeyCode[keyCode] != nil
    }

    /// Whether a `flagsChanged` event for `keyCode` is a press rather than a
    /// release, judged by whether the key's own bit is still set in the flags
    /// the event carries. Returns nil when `keyCode` is not a modifier.
    static func isPress(keyCode: UInt16, flags: CGEventFlags) -> Bool? {
        guard let bit = flagsByKeyCode[keyCode] else { return nil }
        return flags.contains(bit)
    }
}

class InputInjector {
    private let logger = Logger(subsystem: "com.tidaldrift", category: "InputInjector")
    private var inputCount = 0
    private var hasLoggedPermissionWarning = false

    // Cached HID event source, main display bounds, and Accessibility trust
    // status to avoid per-event CoreGraphics/tccd IPC on the UDP receive queue.
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private let cacheLock = NSLock()
    private var cachedDisplayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var cachedAccessibilityTrusted: Bool?
    private var cachedAccessibilityUpdatedAt: TimeInterval = -.infinity
    private static let accessibilityCacheTTL: TimeInterval = 5.0
    typealias WindowActivationHandler = (
        _ point: CGPoint,
        _ button: Int,
        _ modifiers: CGEventFlags,
        _ hasHeldButtons: Bool
    ) -> Bool

    private var displayChangeObserver: NSObjectProtocol?
    private let windowActivator: WindowActivationHandler?

    init(windowActivator: WindowActivationHandler? = nil) {
        self.windowActivator = windowActivator
        displayChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.refreshMainDisplayBounds()
        }
    }

    deinit {
        if let observer = displayChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func refreshMainDisplayBounds() {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        cacheLock.lock()
        cachedDisplayBounds = bounds
        cacheLock.unlock()
    }

    private var mainDisplayBounds: CGRect {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cachedDisplayBounds
    }

    private func cachedHasAccessibilityPermission() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        cacheLock.lock()
        if let cached = cachedAccessibilityTrusted,
           now - cachedAccessibilityUpdatedAt < Self.accessibilityCacheTTL {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
        let trusted = AXIsProcessTrusted()
        cacheLock.lock()
        cachedAccessibilityTrusted = trusted
        cachedAccessibilityUpdatedAt = now
        cacheLock.unlock()
        return trusted
    }

    /// Modifier keys the client pressed but has not released. Injected modifier
    /// key-downs latch at the HID level, so a release that never arrives leaves
    /// every later keystroke reading as a shortcut, which presents as a dead
    /// keyboard on the host. Tracked so the latch can be cleared on departure.
    /// `inject(_:)` runs on the transport queue but `releaseHeldInput()` is
    /// called from the capture callback and the idle timer, so the held state
    /// is guarded.
    private var heldModifierKeyCodes: Set<UInt16> = []
    private let heldStateLock = NSLock()
    
    /// The capture bounds for input mapping (defaults to full screen)
    /// When capturing a window/app, this should be set to the window's frame.
    /// Written by the capture transition tasks and by the window tracker as the
    /// streamed window moves, read on the input path, hence the lock.
    private var _captureBounds: CGRect?
    private let captureBoundsLock = NSLock()
    var captureBounds: CGRect? {
        get { captureBoundsLock.lock(); defer { captureBoundsLock.unlock() }; return _captureBounds }
        set { captureBoundsLock.lock(); _captureBounds = newValue; captureBoundsLock.unlock() }
    }

    /// Pointer click/drag/delta/button state shares the held-input lock and resets on departure.
    private var pointerEventBuilder = RemotePointerEventBuilder()
    /// Fractional scroll state shares the held-input lock and resets on departure.
    private var scrollEventBuilder = RemoteScrollEventBuilder()

    /// Limits the release-visible click-mapping diagnostic to the first few clicks.
    private var mouseDownLogCount = 0

    enum MouseEventPhase {
        case down
        case up
        case drag
    }

    enum RemoteInput: Equatable {
        case mouseMove(x: Double, y: Double, modifiers: UInt64 = 0)
        case mouseDragged(button: Int, x: Double, y: Double, modifiers: UInt64 = 0)
        case mouseDown(button: Int, x: Double, y: Double, clickCount: Int = 1, modifiers: UInt64 = 0)
        case mouseUp(button: Int, x: Double, y: Double, clickCount: Int = 1, modifiers: UInt64 = 0)
        case keyDown(keyCode: UInt16, modifiers: UInt64)
        case keyUp(keyCode: UInt16, modifiers: UInt64)
        /// `precise` mirrors NSEvent.hasPreciseScrollingDeltas: true for
        /// trackpads/Magic Mouse (deltas are pixels), false for a physical
        /// scroll wheel (deltas are lines). The host must inject with the
        /// matching CGScrollEventUnit or wheel scrolling is ~20x too slow.
        /// Position is normalized within the video; nil supports older viewers.
        /// `phase` and `momentumPhase` carry `RemoteScrollPhase` wire codes.
        case scroll(
            deltaX: Double,
            deltaY: Double,
            precise: Bool,
            position: CGPoint? = nil,
            phase: UInt8 = 0,
            momentumPhase: UInt8 = 0
        )
    }
    
    /// Check if we have Accessibility permission (required for input injection)
    var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }
    
    /// Request accessibility permission (opens System Settings)
    func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }
    
    // MARK: - Remote App Focus
    
    /// Bring the application with the given PID to the foreground.
    /// Uses NSRunningApplication.activate which does not require Accessibility permission.
    func focusApp(pid: pid_t) {
        DispatchQueue.main.async { [logger] in
            guard let app = NSRunningApplication(processIdentifier: pid) else {
                logger.warning("Cannot focus app — PID \(pid) not found")
                return
            }
            let ok = app.activate(options: [.activateIgnoringOtherApps])
            if ok {
                logger.info("✅ Focused app '\(app.localizedName ?? "PID \(pid)")' (PID \(pid))")
            } else {
                logger.warning("Failed to activate app PID \(pid)")
            }
        }
    }
    
    // MARK: - App Isolation (for VNC single-app view)
    //
    // NSWorkspace and NSRunningApplication are main-thread API; the requests
    // arrive on the transport queue and departure cleanup on the capture
    // queue, so every entry point hops to main, which also serializes the
    // hidden-PID bookkeeping.
    
    /// PIDs of apps we hid during isolation, so we can restore them later.
    /// Main thread only.
    private var isolatedHiddenPIDs: [pid_t] = []
    
    /// The PID of the currently isolated app, if any. Main thread only.
    private(set) var isolatedAppPID: pid_t?
    
    /// Hide every regular (non-target, non-TidalDrift) app and activate the target.
    /// Designed for use with System Screen Sharing (VNC) so only one app is visible.
    func isolateApp(pid: pid_t) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let targetApp = NSRunningApplication(processIdentifier: pid) else {
                self.logger.warning("Cannot isolate — PID \(pid) not found")
                return
            }
            
            self.restoreAppsOnMain()
            
            var hidden: [pid_t] = []
            let ownBundleID = Bundle.main.bundleIdentifier ?? ""
            
            for app in NSWorkspace.shared.runningApplications {
                guard app.activationPolicy == .regular,
                      app.processIdentifier != pid,
                      app.bundleIdentifier != ownBundleID,
                      !app.isHidden else { continue }
                
                if app.hide() {
                    hidden.append(app.processIdentifier)
                }
            }
            
            self.isolatedHiddenPIDs = hidden
            self.isolatedAppPID = pid
            targetApp.activate(options: [.activateIgnoringOtherApps])
            
            self.logger.info("🔒 Isolated '\(targetApp.localizedName ?? "PID \(pid)")' — hid \(hidden.count) other apps")
        }
    }
    
    /// Unhide all apps that were hidden by `isolateApp(pid:)`. Safe from any
    /// queue; a no-op when nothing is isolated.
    func restoreApps() {
        if Thread.isMainThread {
            restoreAppsOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in self?.restoreAppsOnMain() }
        }
    }

    private func restoreAppsOnMain() {
        guard !isolatedHiddenPIDs.isEmpty else { return }
        
        var restored = 0
        for pid in isolatedHiddenPIDs {
            if let app = NSRunningApplication(processIdentifier: pid) {
                if app.unhide() { restored += 1 }
            }
        }
        
        logger.info("🔓 Restored \(restored)/\(self.isolatedHiddenPIDs.count) apps")
        isolatedHiddenPIDs.removeAll()
        isolatedAppPID = nil
    }
    
    // MARK: - Remote Window Resize
    
    /// Resize a window belonging to the given process using the Accessibility API.
    /// For apps with multiple windows the focused (frontmost) window is resized.
    func resizeWindow(pid: pid_t, to size: CGSize) {
        guard hasAccessibilityPermission else {
            logger.warning("📐 Cannot resize window — Accessibility permission not granted")
            return
        }
        
        let appElement = AXUIElementCreateApplication(pid)
        
        // Try the focused window first (most intuitive target)
        var targetWindow: AXUIElement?
        var focusedRef: AnyObject?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success {
            targetWindow = (focusedRef as! AXUIElement)
        }
        
        // Fallback: first window in the list
        if targetWindow == nil {
            var windowsRef: AnyObject?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement],
               let first = windows.first {
                targetWindow = first
            }
        }
        
        guard let window = targetWindow else {
            logger.error("📐 No windows found for PID \(pid)")
            return
        }
        
        var newSize = size
        guard let sizeValue = AXValueCreate(.cgSize, &newSize) else {
            logger.error("📐 Failed to create AXValue for size \(Int(size.width))x\(Int(size.height))")
            return
        }
        
        let result = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        if result == .success {
            logger.info("📐 ✅ Resized window (PID \(pid)) to \(Int(size.width))x\(Int(size.height))")
        } else {
            logger.error("📐 ❌ Failed to resize window (PID \(pid)): AXError \(result.rawValue)")
        }
    }
    
    /// Convert normalized coordinates (0...1) to Quartz screen coordinates.
    ///
    /// CGEvent uses Quartz display coordinates where (0,0) is the TOP-LEFT of
    /// the primary display and Y increases downward.
    ///
    /// ScreenCaptureKit's `SCWindow.frame` (and `captureBounds`) uses the same
    /// Quartz coordinate system — origin at top-left, Y increases downward
    /// (matching CGWindowListCopyWindowInfo / kCGWindowBounds).
    ///
    /// The client sends normalized coordinates where x=0,y=0 is the top-left of
    /// the captured content and (1,1) is the bottom-right.
    /// The modifier bits a remote keystroke may carry. Everything else in the
    /// 64-bit flag word (device-dependent and reserved bits) is stripped.
    static let allowedModifierMask: UInt64 = CGEventFlags([
        .maskShift, .maskControl, .maskAlternate, .maskCommand,
        .maskAlphaShift, .maskSecondaryFn, .maskNumericPad, .maskHelp,
    ]).rawValue

    /// Command chords that still make sense when a single window or app is
    /// shared: select all, save, find, undo/redo, cut, copy, paste, close, and
    /// Command+arrow navigation. Anything else with Command held (Cmd+Q,
    /// Cmd+Tab, Cmd+Space, Ctrl+Cmd+Q, Cmd+Shift+Q, Cmd+Option+Esc, the
    /// screenshot chords) acts on the host as a whole, not the shared window.
    static let scopedCommandAllowlist: Set<UInt16> = [
        0, 1, 3, 6, 7, 8, 9, 13,  // A S F Z X C V W
        123, 124, 125, 126,       // left right down up
    ]

    /// Flags to inject for a remote keystroke, or nil when the keystroke must
    /// be dropped. In scoped (window/app) mode Command chords are limited to
    /// `scopedCommandAllowlist`; bare modifier presses always pass so the
    /// allowed chords can be formed. Full-display mode only masks the flags.
    static func keystrokeFlags(keyCode: UInt16, modifiers: UInt64, scoped: Bool) -> CGEventFlags? {
        let flags = CGEventFlags(rawValue: modifiers & allowedModifierMask)
        guard scoped, !ModifierKey.isModifier(keyCode), flags.contains(.maskCommand) else { return flags }
        return scopedCommandAllowlist.contains(keyCode) ? flags : nil
    }

    /// Clamp a wire coordinate into the unit interval. NaN and infinities
    /// (raw bit patterns off the network) map to 0.
    static func clampNormalized(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }

    static func mapNormalized(_ rawX: Double, _ rawY: Double, into bounds: CGRect) -> CGPoint {
        let x = clampNormalized(rawX)
        let y = clampNormalized(rawY)
        let maxX = bounds.width > 0.5 ? bounds.maxX - 0.5 : bounds.minX
        let maxY = bounds.height > 0.5 ? bounds.maxY - 0.5 : bounds.minY
        let screenX = min(maxX, bounds.origin.x + CGFloat(x) * bounds.width)
        let screenY = min(maxY, bounds.origin.y + CGFloat(y) * bounds.height)
        return CGPoint(x: screenX, y: screenY)
    }

    private func normalizedToScreenCoordinates(x rawX: Double, y rawY: Double) -> CGPoint {
        // Clamp so a single-window viewer can only ever click inside the
        // shared window, never on the rest of the host desktop or an adjacent display.
        if let bounds = captureBounds {
            // Window/app capture — captureBounds is already in Quartz coordinates
            // (origin = top-left of the captured area on screen).
            return Self.mapNormalized(rawX, rawY, into: bounds)
        } else {
            // Full display mode — normalized coords map to the full display
            // in Quartz space (y=0 is top, y=1 is bottom).
            // Use cached CGDisplayBounds refreshed on screen parameter changes.
            return Self.mapNormalized(rawX, rawY, into: mainDisplayBounds)
        }
    }

    /// Caller holds `heldStateLock`.
    private func heldModifierFlagsLocked() -> CGEventFlags {
        heldModifierKeyCodes.reduce(into: CGEventFlags()) { flags, keyCode in
            if let bit = ModifierKey.flagsByKeyCode[keyCode] {
                flags.formUnion(bit)
            }
        }
    }

    /// Caller holds `heldStateLock`. Combines per-event wire modifiers with
    /// remote modifier keys currently held (supporting legacy/mobile viewers).
    private func effectiveMouseModifiersLocked(packetModifiers: UInt64) -> CGEventFlags {
        var flags = CGEventFlags(rawValue: packetModifiers & Self.allowedModifierMask)
        flags.formUnion(heldModifierFlagsLocked())
        return CGEventFlags(rawValue: flags.rawValue & Self.allowedModifierMask)
    }

    private func activateWindowIfNeeded(
        at point: CGPoint,
        button: Int,
        modifiers: CGEventFlags,
        hasHeldButtons: Bool
    ) -> Bool {
        if let windowActivator {
            return windowActivator(point, button, modifiers, hasHeldButtons)
        }
        return RemoteWindowActivator.activateWindowIfNeeded(
            at: point,
            button: button,
            modifiers: modifiers,
            hasHeldButtons: hasHeldButtons,
            hasAccessibility: cachedHasAccessibilityPermission()
        )
    }
    
    static func mouseEventType(for button: Int, phase: MouseEventPhase) -> CGEventType {
        switch (button, phase) {
        case (0, .down): .leftMouseDown
        case (0, .up): .leftMouseUp
        case (0, .drag): .leftMouseDragged
        case (1, .down): .rightMouseDown
        case (1, .up): .rightMouseUp
        case (1, .drag): .rightMouseDragged
        case (_, .down): .otherMouseDown
        case (_, .up): .otherMouseUp
        case (_, .drag): .otherMouseDragged
        }
    }

    /// Build a CoreGraphics mouse `CGEvent` without posting it so live
    /// injection and unit tests share identical button-number, click-state,
    /// and modifier-flag behavior (including Back/Forward buttons >= 3 where
    /// `CGMouseButton(rawValue:)` is nil and `.mouseEventButtonNumber` must be
    /// populated explicitly).
    static func makeMouseEvent(
        type: CGEventType,
        button: Int,
        location: CGPoint,
        clickCount: Int? = nil,
        modifiers: UInt64 = 0,
        source: CGEventSource? = nil
    ) -> CGEvent? {
        guard button >= 0, button <= RemoteInput.maxMouseButton else { return nil }
        let cgButton: CGMouseButton = button == 0 ? .left : (button == 1 ? .right : .center)
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: location,
            mouseButton: cgButton
        ) else {
            return nil
        }
        if type != .mouseMoved {
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        }
        if let clickCount {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        }
        // Always stamp flags explicitly (including `[]` when `modifiers == 0`)
        // so stray HID modifier state from `CGEventSource` never leaks onto clicks.
        event.flags = CGEventFlags(rawValue: modifiers & allowedModifierMask)
        return event
    }

    /// Build all `CGEvent`s for a mouse `RemoteInput` (including synthesized
    /// pre-click `.mouseMoved` and closing drag events) while updating pointer
    /// gesture state, without posting them.
    func makeMouseEvents(
        for input: RemoteInput,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime,
        activateWindow: Bool = false,
        source: CGEventSource? = nil
    ) -> [CGEvent] {
        switch input {
        case .mouseMove(let x, let y, let packetModifiers):
            let point = normalizedToScreenCoordinates(x: x, y: y)
            return heldStateLock.withLock {
                pointerEventBuilder.makeMoveEvents(
                    to: point,
                    modifiers: effectiveMouseModifiersLocked(packetModifiers: packetModifiers),
                    source: source
                )
            }
        case .mouseDragged(let button, let x, let y, let packetModifiers):
            let point = normalizedToScreenCoordinates(x: x, y: y)
            return heldStateLock.withLock {
                pointerEventBuilder.makeDragEvents(
                    button: button,
                    to: point,
                    modifiers: effectiveMouseModifiersLocked(packetModifiers: packetModifiers),
                    source: source
                )
            }
        case .mouseDown(let button, let x, let y, let clickCount, let packetModifiers):
            let point = normalizedToScreenCoordinates(x: x, y: y)
            var didActivate = false
            if activateWindow {
                let (effectiveModifiers, hasHeldButtons): (CGEventFlags, Bool) = heldStateLock.withLock {
                    (
                        effectiveMouseModifiersLocked(packetModifiers: packetModifiers),
                        !pointerEventBuilder.heldButtons.isEmpty
                    )
                }
                didActivate = activateWindowIfNeeded(
                    at: point,
                    button: button,
                    modifiers: effectiveModifiers,
                    hasHeldButtons: hasHeldButtons
                )
            }
            return heldStateLock.withLock {
                if didActivate {
                    pointerEventBuilder.resetClickChain()
                }
                return pointerEventBuilder.makeMouseDownEvents(
                    button: button,
                    at: point,
                    timestamp: timestamp,
                    clickCount: didActivate ? 1 : clickCount,
                    modifiers: effectiveMouseModifiersLocked(packetModifiers: packetModifiers),
                    source: source
                )
            }
        case .mouseUp(let button, let x, let y, let clickCount, let packetModifiers):
            let point = normalizedToScreenCoordinates(x: x, y: y)
            return heldStateLock.withLock {
                pointerEventBuilder.makeMouseUpEvents(
                    button: button,
                    at: point,
                    clickCount: clickCount,
                    modifiers: effectiveMouseModifiersLocked(packetModifiers: packetModifiers),
                    source: source
                )
            }
        case .keyDown, .keyUp, .scroll:
            return []
        }
    }

    /// Build the primary `CGEvent` for a mouse `RemoteInput` while updating
    /// held-button state, without posting it. Returns nil for keyboard/scroll
    /// inputs or invalid button numbers.
    func makeMouseEvent(for input: RemoteInput, source: CGEventSource? = nil) -> CGEvent? {
        makeMouseEvents(for: input, source: source).last
    }

    func inject(_ input: RemoteInput) {
        inputCount += 1
        
        // Check and log permission status periodically using the 5s cache.
        if inputCount == 1 || inputCount % 100 == 0 {
            let hasPermission = cachedHasAccessibilityPermission()
            if !hasPermission && !hasLoggedPermissionWarning {
                lcDebug("🚨 InputInjector: Accessibility permission DENIED - input will not work!")
                lcDebug("🚨 InputInjector: Go to System Settings > Privacy & Security > Accessibility and enable TidalDrift")
                logger.error("🚨 InputInjector: Accessibility permission DENIED - input will not work!")
                hasLoggedPermissionWarning = true
            } else if hasPermission && inputCount == 1 {
                lcDebug("✅ InputInjector: Accessibility permission granted")
                logger.info("✅ InputInjector: Accessibility permission granted")
            }
        }
        
        // Log first few inputs and then periodically to verify receipt and coordinate mapping
        if inputCount <= 10 || inputCount % 200 == 0 {
            if let bounds = captureBounds {
                lcDebug("🎮 InputInjector: captureBounds: origin=(\(Int(bounds.origin.x)),\(Int(bounds.origin.y))) size=(\(Int(bounds.width))x\(Int(bounds.height)))")
            } else {
                let db = mainDisplayBounds
                lcDebug("🎮 InputInjector: Full display mode, displayBounds=(\(Int(db.origin.x)),\(Int(db.origin.y)),\(Int(db.width))x\(Int(db.height)))")
            }
        }
        
        switch input {
        case .mouseMove, .mouseDragged:
            let events = makeMouseEvents(for: input, source: eventSource)
            if events.isEmpty, inputCount <= 5 {
                logger.error("❌ Failed to create mouseMove/drag event")
                return
            }
            for event in events {
                event.post(tap: .cghidEventTap)
            }

        case .mouseDown(let button, let x, let y, _, _):
            let events = makeMouseEvents(for: input, activateWindow: true, source: eventSource)
            guard let primary = events.last else {
                lcDebug("[INPUT-DIAG] ❌ INJECT FAILED: could not create mouseDown CGEvent button=\(button) at norm(\(x), \(y))")
                return
            }
            let point = primary.location
            // Release-visible mapping log for the first few clicks so a coordinate
            // offset (esp. single-window/app streaming) can be diagnosed from a
            // normal build via Console: filter subsystem com.tidaldrift.
            if mouseDownLogCount < 4 {
                mouseDownLogCount += 1
                let b = captureBounds.map { "(\(Int($0.origin.x)),\(Int($0.origin.y)) \(Int($0.width))x\(Int($0.height)))" } ?? "fullDisplay"
                logger.info("🖱️ map norm(\(String(format: "%.3f", x)), \(String(format: "%.3f", y))) -> screen(\(Int(point.x)), \(Int(point.y))) bounds=\(b)")
            }
            lcDebug("[INPUT-DIAG] 💉 INJECTING mouseDown button=\(button) at screen(\(Int(point.x)), \(Int(point.y))) from norm(\(String(format: "%.3f", x)), \(String(format: "%.3f", y))) bounds=\(String(describing: captureBounds))")
            for event in events {
                event.post(tap: .cghidEventTap)
            }

        case .mouseUp(let button, let x, let y, _, _):
            let events = makeMouseEvents(for: input, source: eventSource)
            guard let primary = events.last else {
                lcDebug("[INPUT-DIAG] ❌ INJECT FAILED: could not create mouseUp CGEvent button=\(button) at norm(\(x), \(y))")
                return
            }
            let point = primary.location
            lcDebug("[INPUT-DIAG] 💉 INJECTING mouseUp button=\(button) at screen(\(Int(point.x)), \(Int(point.y)))")
            for event in events {
                event.post(tap: .cghidEventTap)
            }
            
        case .keyDown(let keyCode, let modifiers):
            guard let flags = Self.keystrokeFlags(keyCode: keyCode, modifiers: modifiers, scoped: captureBounds != nil) else {
                return
            }
            guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true) else {
                return
            }
            event.flags = flags
            if ModifierKey.isModifier(keyCode) {
                heldStateLock.lock()
                heldModifierKeyCodes.insert(keyCode)
                heldStateLock.unlock()
            }
            event.post(tap: .cghidEventTap)
            
        case .keyUp(let keyCode, let modifiers):
            guard let flags = Self.keystrokeFlags(keyCode: keyCode, modifiers: modifiers, scoped: captureBounds != nil) else {
                return
            }
            guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) else {
                return
            }
            event.flags = flags
            heldStateLock.lock()
            heldModifierKeyCodes.remove(keyCode)
            heldStateLock.unlock()
            event.post(tap: .cghidEventTap)
            
        case .scroll(let deltaX, let deltaY, let precise, let position, let phase, let momentumPhase):
            let location = position.map { normalizedToScreenCoordinates(x: $0.x, y: $0.y) }
            let event: CGEvent? = heldStateLock.withLock {
                let built = scrollEventBuilder.makeEvent(
                    deltaX: deltaX, deltaY: deltaY, precise: precise, location: location,
                    phase: phase, momentumPhase: momentumPhase, source: eventSource
                )
                built?.flags = heldModifierFlagsLocked()
                return built
            }
            guard let event else { return }
            event.post(tap: .cghidEventTap)
        }
    }

    /// Release every modifier key still latched from injected input, and any
    /// held mouse buttons. Call this when the client goes away: UDP gives no
    /// disconnect guarantee, so a release can be lost in flight, and a latched
    /// Command key makes the host keyboard appear broken to whoever is sitting
    /// in front of it.
    func releaseHeldInput() {
        heldStateLock.lock()
        let stuckKeys = heldModifierKeyCodes
        heldModifierKeyCodes.removeAll()
        let stuckButtons = pointerEventBuilder.heldButtons
        let lastPoint = pointerEventBuilder.lastPointerPoint
        let location = lastPoint ?? CGEvent(source: nil)?.location ?? .zero
        var upEvents: [CGEvent] = []
        for button in stuckButtons {
            upEvents.append(contentsOf: pointerEventBuilder.makeMouseUpEvents(
                button: button,
                at: location,
                modifiers: [],
                source: nil
            ))
        }
        pointerEventBuilder.reset()
        scrollEventBuilder = RemoteScrollEventBuilder()
        heldStateLock.unlock()

        for keyCode in stuckKeys {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else { continue }
            event.flags = []
            event.post(tap: .cghidEventTap)
        }

        for event in upEvents {
            event.post(tap: .cghidEventTap)
        }

        if !stuckKeys.isEmpty {
            logger.info("⌨️ Released \(stuckKeys.count) latched modifier key(s) after client departure")
        }
    }
}

extension InputInjector.RemoteInput {
    /// Highest mouse button index the wire format accepts (macOS HID/CGEvent
    /// supports 32 mouse buttons: 0 = left, 1 = right, 2 = middle, 3 = back,
    /// 4 = forward, 5...31 = extra buttons).
    static let maxMouseButton = 31

    /// Sentinel byte in Tag 1 extended payloads indicating a plain `.mouseMove`
    /// carrying modifiers (rather than a `.mouseDragged` for a specific button).
    private static let noDragButtonSentinel: UInt8 = 0xFF

    private static func appendDouble(_ value: Double, to data: inout Data) {
        var bits = value.bitPattern.bigEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64(_ value: UInt64, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }

    private static func appendMouseButton(
        tag: UInt8,
        button: Int,
        point: (x: Double, y: Double),
        clickCount: Int,
        modifiers: UInt64,
        to data: inout Data
    ) {
        data.append(tag)
        data.append(UInt8(clamping: button))
        appendDouble(point.x, to: &data)
        appendDouble(point.y, to: &data)
        let normalizedClicks = max(1, clickCount)
        if normalizedClicks != 1 || modifiers != 0 {
            appendUInt16(UInt16(clamping: normalizedClicks), to: &data)
            appendUInt64(modifiers, to: &data)
        }
    }

    func serialize() -> Data {
        var data = Data()
        switch self {
        case .mouseMove(let x, let y, let modifiers):
            data.append(1)
            Self.appendDouble(x, to: &data)
            Self.appendDouble(y, to: &data)
            // Append-only extension: older hosts ignore trailing bytes and read (x, y).
            if modifiers != 0 {
                data.append(Self.noDragButtonSentinel)
                Self.appendUInt64(modifiers, to: &data)
            }
        case .mouseDragged(let button, let x, let y, let modifiers):
            data.append(1)
            Self.appendDouble(x, to: &data)
            Self.appendDouble(y, to: &data)
            // Append-only extension on Tag 1 so older hosts still treat left/right drags as moves.
            data.append(UInt8(clamping: button))
            Self.appendUInt64(modifiers, to: &data)
        case .mouseDown(let button, let x, let y, let clickCount, let modifiers):
            Self.appendMouseButton(
                tag: 2, button: button, point: (x, y),
                clickCount: clickCount, modifiers: modifiers, to: &data
            )
        case .mouseUp(let button, let x, let y, let clickCount, let modifiers):
            Self.appendMouseButton(
                tag: 3, button: button, point: (x, y),
                clickCount: clickCount, modifiers: modifiers, to: &data
            )
        case .keyDown(let keyCode, let modifiers):
            data.append(4)
            Self.appendUInt16(keyCode, to: &data)
            Self.appendUInt64(modifiers, to: &data)
        case .keyUp(let keyCode, let modifiers):
            data.append(5)
            Self.appendUInt16(keyCode, to: &data)
            Self.appendUInt64(modifiers, to: &data)
        case .scroll(let deltaX, let deltaY, let precise, let position, let phase, let momentumPhase):
            data.append(6)
            Self.appendDouble(deltaX, to: &data)
            Self.appendDouble(deltaY, to: &data)
            data.append(precise ? 1 : 0)
            // Append-only extension: older hosts still read the original deltas.
            if let position {
                Self.appendDouble(Double(position.x), to: &data)
                Self.appendDouble(Double(position.y), to: &data)
                if phase != 0 || momentumPhase != 0 {
                    data.append(phase)
                    data.append(momentumPhase)
                }
            }
        }
        return data
    }

    private static func readUInt64(_ data: Data, _ range: Range<Int>) -> UInt64 {
        data.subdata(in: range).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
    }

    private static func readUInt16(_ data: Data, _ range: Range<Int>) -> UInt16 {
        data.subdata(in: range).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).bigEndian }
    }

    private static func deserializePointerMove(_ data: Data) -> InputInjector.RemoteInput? {
        guard data.count >= 17 else { return nil }
        let x = Double(bitPattern: readUInt64(data, 1..<9))
        let y = Double(bitPattern: readUInt64(data, 9..<17))
        guard data.count > 17 else { return .mouseMove(x: x, y: y) }
        guard data.count >= 26 else { return nil }
        let buttonByte = data[17]
        let modifiers = readUInt64(data, 18..<26)
        if buttonByte == noDragButtonSentinel {
            return .mouseMove(x: x, y: y, modifiers: modifiers)
        }
        guard buttonByte <= maxMouseButton else { return nil }
        return .mouseDragged(button: Int(buttonByte), x: x, y: y, modifiers: modifiers)
    }

    private static func deserializeMouseButton(_ data: Data, isDown: Bool) -> InputInjector.RemoteInput? {
        guard data.count >= 18, data[1] <= maxMouseButton else { return nil }
        let button = Int(data[1])
        let x = Double(bitPattern: readUInt64(data, 2..<10))
        let y = Double(bitPattern: readUInt64(data, 10..<18))
        var clickCount = 1
        var modifiers: UInt64 = 0
        if data.count > 18 {
            guard data.count >= 28 else { return nil }
            clickCount = max(1, Int(readUInt16(data, 18..<20)))
            modifiers = readUInt64(data, 20..<28)
        }
        return isDown
            ? .mouseDown(button: button, x: x, y: y, clickCount: clickCount, modifiers: modifiers)
            : .mouseUp(button: button, x: x, y: y, clickCount: clickCount, modifiers: modifiers)
    }

    private static func deserializeScroll(_ data: Data) -> InputInjector.RemoteInput? {
        guard data.count >= 17 else { return nil }
        let dx = Double(bitPattern: readUInt64(data, 1..<9))
        let dy = Double(bitPattern: readUInt64(data, 9..<17))
        // 17-byte payloads come from builds that predate the precise flag;
        // they always injected as pixels, so keep that reading for them.
        let precise = data.count >= 18 ? data[17] == 1 : true
        guard dx.isFinite, dy.isFinite else { return nil }
        var position: CGPoint?
        var phase: UInt8 = 0
        var momentumPhase: UInt8 = 0
        if data.count > 18 {
            guard data.count >= 34 else { return nil }
            let x = Double(bitPattern: readUInt64(data, 18..<26))
            let y = Double(bitPattern: readUInt64(data, 26..<34))
            guard x.isFinite, y.isFinite else { return nil }
            position = CGPoint(x: x, y: y)
            if data.count > 34 {
                guard data.count >= 36 else { return nil }
                phase = data[34]
                momentumPhase = data[35]
            }
        }
        return .scroll(
            deltaX: dx, deltaY: dy, precise: precise,
            position: position, phase: phase, momentumPhase: momentumPhase
        )
    }

    static func deserialize(_ raw: Data) -> InputInjector.RemoteInput? {
        // Re-base so absolute offsets below are correct even for a slice.
        let data = raw.startIndex == 0 ? raw : Data(raw)
        guard !data.isEmpty else { return nil }

        switch data[0] {
        case 1:
            return deserializePointerMove(data)
        case 2, 3:
            return deserializeMouseButton(data, isDown: data[0] == 2)
        case 4, 5:
            guard data.count >= 11 else { return nil }
            let keyCode = readUInt16(data, 1..<3)
            let modifiers = readUInt64(data, 3..<11)
            return data[0] == 4 ? .keyDown(keyCode: keyCode, modifiers: modifiers) : .keyUp(keyCode: keyCode, modifiers: modifiers)
        case 6:
            return deserializeScroll(data)
        default:
            return nil
        }
    }
}
