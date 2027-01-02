import AppKit
import Carbon.HIToolbox
import Foundation

/// A system-wide keyboard shortcut backed by Carbon `RegisterEventHotKey`,
/// which requires no Accessibility or Input Monitoring permission.
struct GlobalHotKeyShortcut: Codable, Equatable, Hashable, Sendable {
    let keyCode: UInt32
    let modifiers: UInt32

    static let allowedModifierMask: UInt32 = UInt32(cmdKey | optionKey | controlKey | shiftKey)
    static let primaryModifierMask: UInt32 = UInt32(cmdKey | optionKey | controlKey)

    /// Default shortcut used when the user turns on the global shortcut: ⌃⌥T.
    static let defaultShortcut = GlobalHotKeyShortcut(
        keyCode: UInt32(kVK_ANSI_T),
        modifiers: UInt32(controlKey | optionKey)
    )

    private static let modifierOnlyKeyCodes: Set<UInt32> = [
        UInt32(kVK_Command),
        UInt32(kVK_RightCommand),
        UInt32(kVK_Shift),
        UInt32(kVK_RightShift),
        UInt32(kVK_Option),
        UInt32(kVK_RightOption),
        UInt32(kVK_Control),
        UInt32(kVK_RightControl),
        UInt32(kVK_CapsLock),
        UInt32(kVK_Function)
    ]

    private static let keyDisplayNames: [UInt32: String] = [
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C",
        UInt32(kVK_ANSI_D): "D", UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F",
        UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H", UInt32(kVK_ANSI_I): "I",
        UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O",
        UInt32(kVK_ANSI_P): "P", UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R",
        UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T", UInt32(kVK_ANSI_U): "U",
        UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2",
        UInt32(kVK_ANSI_3): "3", UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5",
        UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7", UInt32(kVK_ANSI_8): "8",
        UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Backslash): "\\", UInt32(kVK_ANSI_Semicolon): ";",
        UInt32(kVK_ANSI_Quote): "'", UInt32(kVK_ANSI_Comma): ",",
        UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Grave): "`",
        UInt32(kVK_Space): "Space", UInt32(kVK_Return): "↩", UInt32(kVK_Tab): "⇥",
        UInt32(kVK_Delete): "⌫", UInt32(kVK_ForwardDelete): "⌦",
        UInt32(kVK_LeftArrow): "←", UInt32(kVK_RightArrow): "→",
        UInt32(kVK_UpArrow): "↑", UInt32(kVK_DownArrow): "↓",
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3",
        UInt32(kVK_F4): "F4", UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6",
        UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8", UInt32(kVK_F9): "F9",
        UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12"
    ]

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers & Self.allowedModifierMask
    }

    /// Requires at least one primary modifier (⌘, ⌥, or ⌃) and a non-modifier key.
    var isValid: Bool {
        (modifiers & Self.primaryModifierMask) != 0
            && !Self.modifierOnlyKeyCodes.contains(keyCode)
            && keyCode != UInt32(kVK_Escape)
    }

    /// Human-readable representation in standard macOS modifier order (⌃⌥⇧⌘).
    var displayString: String {
        var result = ""
        if (modifiers & UInt32(controlKey)) != 0 { result.append("⌃") }
        if (modifiers & UInt32(optionKey)) != 0 { result.append("⌥") }
        if (modifiers & UInt32(shiftKey)) != 0 { result.append("⇧") }
        if (modifiers & UInt32(cmdKey)) != 0 { result.append("⌘") }
        let keyLabel = Self.keyDisplayNames[keyCode] ?? "Key \(keyCode)"
        result.append(keyLabel)
        return result
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        if flags.contains(.option) { mask |= UInt32(optionKey) }
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.shift) { mask |= UInt32(shiftKey) }
        return mask
    }

    static func from(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> GlobalHotKeyShortcut? {
        let candidate = GlobalHotKeyShortcut(
            keyCode: UInt32(keyCode),
            modifiers: carbonModifiers(from: modifierFlags)
        )
        return candidate.isValid ? candidate : nil
    }
}

protocol GlobalHotKeyBackend: AnyObject {
    func register(shortcut: GlobalHotKeyShortcut, handler: @escaping () -> Void) -> OSStatus
    func unregister()
}

final class CarbonHotKeyBackend: GlobalHotKeyBackend {
    private static let signature: OSType = 0x5444484B // 'TDHK'
    private static let hotKeyID: UInt32 = 1

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var handler: (() -> Void)?

    deinit {
        unregister()
    }

    func register(shortcut: GlobalHotKeyShortcut, handler: @escaping () -> Void) -> OSStatus {
        unregister()
        self.handler = handler

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var installedHandler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let eventRef, let userData else {
                    return OSStatus(eventNotHandledErr)
                }
                var hotKeyID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard paramStatus == noErr,
                      hotKeyID.signature == CarbonHotKeyBackend.signature,
                      hotKeyID.id == CarbonHotKeyBackend.hotKeyID else {
                    return OSStatus(eventNotHandledErr)
                }
                let backend = Unmanaged<CarbonHotKeyBackend>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    backend.invokeHandler()
                }
                return noErr
            },
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &installedHandler
        )
        guard installStatus == noErr else {
            self.handler = nil
            return installStatus
        }
        eventHandlerRef = installedHandler

        let id = EventHotKeyID(signature: Self.signature, id: Self.hotKeyID)
        var registeredRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.modifiers,
            id,
            GetApplicationEventTarget(),
            0,
            &registeredRef
        )
        guard registerStatus == noErr else {
            unregister()
            return registerStatus
        }
        hotKeyRef = registeredRef
        return noErr
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        handler = nil
    }

    private func invokeHandler() {
        handler?()
    }
}

/// Manages TidalDrift's optional global menu-bar shortcut.
@MainActor
final class GlobalHotKeyService: ObservableObject {
    static let shared = GlobalHotKeyService()

    @Published private(set) var activeShortcut: GlobalHotKeyShortcut?
    @Published private(set) var registrationError: String?

    var onTrigger: (() -> Void)?

    private let backend: GlobalHotKeyBackend
    private var isPausedForRecording = false
    private var lastAppliedSettings: AppSettings?

    init(backend: GlobalHotKeyBackend = CarbonHotKeyBackend()) {
        self.backend = backend
    }

    func apply(settings: AppSettings) {
        lastAppliedSettings = settings
        guard !isPausedForRecording else { return }

        guard settings.globalShortcutEnabled else {
            unregister()
            return
        }

        let shortcut = settings.globalShortcut ?? .defaultShortcut
        guard shortcut.isValid else {
            unregister()
            registrationError = "Choose a shortcut that includes ⌘, ⌥, or ⌃."
            return
        }

        if activeShortcut == shortcut, registrationError == nil {
            return
        }

        let status = backend.register(shortcut: shortcut) { [weak self] in
            Task { @MainActor in
                self?.onTrigger?()
            }
        }
        if status == noErr {
            activeShortcut = shortcut
            registrationError = nil
        } else {
            activeShortcut = nil
            registrationError = "Could not register \(shortcut.displayString) (system error \(status)). Try another shortcut."
        }
    }

    /// Temporarily suspends the registered hot key while the user records a new one.
    func setRecordingPaused(_ paused: Bool) {
        guard isPausedForRecording != paused else { return }
        isPausedForRecording = paused
        if paused {
            backend.unregister()
            activeShortcut = nil
        } else if let settings = lastAppliedSettings {
            apply(settings: settings)
        }
    }

    func unregister() {
        backend.unregister()
        activeShortcut = nil
        registrationError = nil
    }
}
