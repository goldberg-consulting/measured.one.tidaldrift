import AppKit
import CoreGraphics
import OSLog

/// Captures keyboard events at the session level so system shortcuts
/// (Cmd+Space for Spotlight, Cmd+Tab, Mission Control, screenshot combos, etc.)
/// can be forwarded to the remote host instead of being consumed locally.
///
/// A plain `NSEvent` local monitor never sees system hotkeys: the window server
/// dispatches them before the responder chain. A `CGEventTap` sits ahead of that
/// dispatch, so it can both observe and swallow them. The tap only acts while
/// `shouldCapture` returns true (viewer is key + remote input enabled); the rest
/// of the time every event passes through untouched.
///
/// Requires Accessibility permission (the same grant the host uses to inject
/// input). If the tap can't be created, the caller should fall back to an
/// `NSEvent` monitor, which still handles ordinary keys.
final class RemoteKeyboardTap {
    enum SpacesShortcutAction: Equatable {
        case passThroughLocal
        case forwardRemoteSpaceSwitch(modifiers: UInt64)
        case none
    }

    private enum TapDecision {
        case passThrough
        case swallow
        case unhandled
    }

    /// Virtual key codes for Left, Right, and Up arrows used by macOS Spaces
    /// (`Control + Left/Right`) and Mission Control (`Control + Up`).
    static let spaceSwitchKeyCodes: Set<UInt16> = [123, 124, 126]

    /// Forward a key event to the host. `down` is true for key-down.
    var onKey: ((_ keyCode: UInt16, _ modifiers: UInt64, _ down: Bool) -> Void)?

    /// The user's release hotkey fired (Cmd+Shift+I), so capture can be toggled
    /// off and the user is never trapped while system shortcuts are swallowed.
    var onToggleCapture: (() -> Void)?

    /// Whether events should be captured and forwarded right now.
    var shouldCapture: (() -> Bool)?

    /// Whether `Control + Left/Right/Up` should pass through locally and
    /// `Control + Shift + Left/Right/Up` should forward clean
    /// `Control + Left/Right/Up` to the remote host. Defaults to true when unset.
    var shouldKeepSpacesShortcutsLocal: (() -> Bool)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let logger = Logger(subsystem: "com.tidaldrift", category: "RemoteKeyboardTap")

    /// Modifier keys forwarded as pressed and not yet forwarded as released.
    /// Capture can disengage while a modifier is held (pressing Cmd, then
    /// Cmd+Tabbing away), in which case the release arrives while we are passing
    /// events through and would never reach the host.
    private var heldModifierKeyCodes: Set<UInt16> = []

    /// Arrow keys whose key-down passed through locally for Space switching, so
    /// their matching key-up also passes through even if Control is released first.
    private var localPassThroughSpaceKeys: Set<UInt16> = []

    /// Arrow keys whose key-down was remapped from `Control + Shift + Arrow` to
    /// remote `Control + Arrow`, so their matching key-up finishes on the host
    /// even if Shift is released first.
    private var remappedRemoteSpaceKeys: Set<UInt16> = []

    /// Only the device-independent modifier bits. These line up with
    /// `NSEvent.ModifierFlags` and the host's `CGEventFlags(rawValue:)`, so the
    /// remote sees the same modifier state we do.
    private static let modifierMask: UInt64 = UInt64(
        CGEventFlags.maskAlphaShift.rawValue |
        CGEventFlags.maskShift.rawValue |
        CGEventFlags.maskControl.rawValue |
        CGEventFlags.maskAlternate.rawValue |
        CGEventFlags.maskCommand.rawValue |
        CGEventFlags.maskSecondaryFn.rawValue
    )

    /// User chord modifiers tested for Spaces shortcuts. Arrow keys automatically
    /// carry `.maskNumericPad` and `.maskSecondaryFn` on macOS, so those bits
    /// must not interfere with matching bare Control or Control + Shift.
    private static let chordModifierMask: CGEventFlags = [
        .maskCommand, .maskShift, .maskAlternate, .maskControl
    ]

    static func classifySpacesShortcut(
        keyCode: UInt16,
        flags: CGEventFlags,
        keepLocal: Bool
    ) -> SpacesShortcutAction {
        guard keepLocal, spaceSwitchKeyCodes.contains(keyCode) else { return .none }
        let chordMods = flags.intersection(chordModifierMask)
        if chordMods == .maskControl {
            return .passThroughLocal
        }
        if chordMods == [.maskControl, .maskShift] {
            return .forwardRemoteSpaceSwitch(modifiers: stripShift(from: flags))
        }
        return .none
    }

    private static func stripShift(from flags: CGEventFlags) -> UInt64 {
        (UInt64(flags.rawValue) & modifierMask) & ~UInt64(CGEventFlags.maskShift.rawValue)
    }

    /// Install the tap. Returns false if creation failed (e.g. permission), so
    /// the caller can fall back to an NSEvent monitor.
    @discardableResult
    func start() -> Bool {
        guard eventTap == nil else { return true }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<RemoteKeyboardTap>.fromOpaque(refcon).takeUnretainedValue()
            return tap.handle(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            logger.error("Could not create keyboard event tap (Accessibility permission?)")
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        logger.info("Remote keyboard tap installed (system shortcuts will forward)")
        return true
    }

    /// Enable or disable the installed tap without tearing it down. A disabled
    /// tap costs nothing per keystroke; an enabled one adds a round trip
    /// through this process to every key event on the system, so the owner
    /// disables it whenever the viewer is not the key window. Disabling also
    /// releases anything reported as held, since no release could follow.
    func setEnabled(_ enabled: Bool) {
        guard let tap = eventTap else { return }
        if !enabled {
            clearSpaceShortcutTracking()
            releaseHeldModifiers()
        }
        CGEvent.tapEnable(tap: tap, enable: enabled)
    }

    func stop() {
        clearSpaceShortcutTracking()
        releaseHeldModifiers()
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil
    }

    /// Tell the host to let go of every modifier we reported as pressed.
    func releaseHeldModifiers() {
        guard !heldModifierKeyCodes.isEmpty else { return }
        let stuck = heldModifierKeyCodes
        heldModifierKeyCodes.removeAll()
        for keyCode in stuck {
            onKey?(keyCode, 0, false)
        }
    }

    private func releaseHeldModifiers(matching flag: CGEventFlags, remainingModifiers: UInt64) {
        let matching = heldModifierKeyCodes.filter { ModifierKey.flagsByKeyCode[$0] == flag }
        guard !matching.isEmpty else { return }
        for keyCode in matching.sorted() {
            heldModifierKeyCodes.remove(keyCode)
            onKey?(keyCode, remainingModifiers, false)
        }
    }

    private func clearSpaceShortcutTracking() {
        localPassThroughSpaceKeys.removeAll()
        remappedRemoteSpaceKeys.removeAll()
    }

    deinit { stop() }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // The OS disables a tap that takes too long or after some user input;
        // re-enable and pass the event through.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        guard shouldCapture?() == true else {
            // Capture just disengaged. Anything still held would never see its
            // release forwarded, so hand the host a clean slate on the way out.
            clearSpaceShortcutTracking()
            releaseHeldModifiers()
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        switch handleLocalOrSpacesShortcut(type: type, keyCode: keyCode, flags: flags) {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .swallow:
            return nil
        case .unhandled:
            break
        }

        let modifiers = UInt64(flags.rawValue) & Self.modifierMask
        switch type {
        case .keyDown:
            onKey?(keyCode, modifiers, true)
            return nil
        case .keyUp:
            onKey?(keyCode, modifiers, false)
            return nil
        case .flagsChanged:
            return handleModifierChange(keyCode: keyCode, flags: flags, modifiers: modifiers)
                ? nil
                : Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleLocalOrSpacesShortcut(type: CGEventType, keyCode: UInt16, flags: CGEventFlags) -> TapDecision {
        // Keep local app switching and Force Quit available even during capture.
        if flags.contains(.maskCommand),
           keyCode == 48 || (keyCode == 53 && flags.contains(.maskAlternate)) {
            releaseHeldModifiers()
            return .passThrough
        }

        // Release hotkey: Cmd+Shift+I toggles capture so the user can always get
        // local control back even while we're swallowing Cmd+Tab/Cmd+Q/etc.
        if type == .keyDown,
           flags.contains(.maskCommand), flags.contains(.maskShift),
           keyCode == 34 {
            onToggleCapture?()
            return .swallow
        }

        return handleSpacesShortcut(type: type, keyCode: keyCode, flags: flags)
    }

    private func handleModifierChange(keyCode: UInt16, flags: CGEventFlags, modifiers: UInt64) -> Bool {
        // Modifier press or release: the event type is the same for both, so
        // the direction comes from whether this key's own bit survives in
        // the new flag set. Forwarding every one as a key-down left the
        // modifier latched on the host, which swallowed all later typing as
        // shortcuts.
        guard let isDown = ModifierKey.isPress(keyCode: keyCode, flags: flags) else {
            return false
        }
        if isDown {
            heldModifierKeyCodes.insert(keyCode)
        } else {
            heldModifierKeyCodes.remove(keyCode)
        }
        onKey?(keyCode, modifiers, isDown)
        return true
    }

    private func handleSpacesShortcut(type: CGEventType, keyCode: UInt16, flags: CGEventFlags) -> TapDecision {
        guard type == .keyDown || type == .keyUp else { return .unhandled }

        if type == .keyUp {
            if remappedRemoteSpaceKeys.remove(keyCode) != nil {
                onKey?(keyCode, Self.stripShift(from: flags), false)
                return .swallow
            }
            if localPassThroughSpaceKeys.remove(keyCode) != nil {
                return .passThrough
            }
        }

        let keepLocal = shouldKeepSpacesShortcutsLocal?() ?? true
        switch Self.classifySpacesShortcut(keyCode: keyCode, flags: flags, keepLocal: keepLocal) {
        case .none:
            return .unhandled
        case .passThroughLocal:
            releaseHeldModifiers()
            if type == .keyDown { localPassThroughSpaceKeys.insert(keyCode) }
            return .passThrough
        case .forwardRemoteSpaceSwitch(let modifiers):
            if type == .keyDown {
                releaseHeldModifiers(matching: .maskShift, remainingModifiers: modifiers)
                remappedRemoteSpaceKeys.insert(keyCode)
                onKey?(keyCode, modifiers, true)
            } else {
                onKey?(keyCode, modifiers, false)
            }
            return .swallow
        }
    }
}
