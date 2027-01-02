import AppKit
import Combine

/// A press belongs to the side that saw its down event. Video can recover
/// between the two halves of a click on Retry Video.
struct ViewerInputRouting {
    private var buttons: Set<Int> = []
    private var keys: Set<UInt16> = []
    private var lastPosition = CGPoint.zero

    /// Observe synchronously. @Published emits in willSet, while sendInput
    /// still permits releases on the outgoing connection.
    static func observeCaptureLoss(in session: ClientSession, release: @escaping () -> Void) -> AnyCancellable {
        session.$isConnected
            .combineLatest(session.$inputCaptureEnabled, session.$isOverlayActive, session.$remoteAccessibilityGranted)
            .map { connected, enabled, overlay, granted in
                connected && enabled && !overlay && granted != false
            }
            .removeDuplicates()
            .dropFirst()
            .filter { !$0 }
            .sink { _ in release() }
    }

    /// A nil position is over local chrome or outside the picture. A remote
    /// drag ending there releases at the last point actually shown to the host.
    mutating func pointer(
        _ type: NSEvent.EventType,
        buttonNumber: Int? = nil,
        clickCount: Int = 1,
        modifiers: UInt64 = 0,
        at point: CGPoint?
    ) -> InputInjector.RemoteInput? {
        if type == .mouseMoved {
            guard let point else { return nil }
            lastPosition = point
            return .mouseMove(x: point.x, y: point.y, modifiers: modifiers)
        }
        guard let button = Self.resolvedButton(for: type, buttonNumber: buttonNumber) else { return nil }
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard let point else { return nil }
            buttons.insert(button)
            lastPosition = point
            return .mouseDown(
                button: button,
                x: point.x,
                y: point.y,
                clickCount: max(1, clickCount),
                modifiers: modifiers
            )
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard buttons.remove(button) != nil else { return nil }
            lastPosition = point ?? lastPosition
            return .mouseUp(
                button: button,
                x: lastPosition.x,
                y: lastPosition.y,
                clickCount: max(1, clickCount),
                modifiers: modifiers
            )
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            guard let point, buttons.contains(button) else { return nil }
            lastPosition = point
            return .mouseDragged(button: button, x: point.x, y: point.y, modifiers: modifiers)
        default:
            return nil
        }
    }

    /// Safely extract button number, click count, and modifier flags from an
    /// `NSEvent` without accessing properties that AppKit forbids on `.mouseMoved`.
    mutating func pointer(event: NSEvent, at point: CGPoint?) -> InputInjector.RemoteInput? {
        let buttonNumber: Int?
        let clickCount: Int
        switch event.type {
        case .otherMouseDown, .otherMouseUp:
            buttonNumber = event.buttonNumber
            clickCount = event.clickCount
        case .otherMouseDragged:
            buttonNumber = event.buttonNumber
            clickCount = 1
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
            buttonNumber = nil
            clickCount = event.clickCount
        default:
            buttonNumber = nil
            clickCount = 1
        }
        let modifiers = UInt64(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
        return pointer(
            event.type,
            buttonNumber: buttonNumber,
            clickCount: clickCount,
            modifiers: modifiers,
            at: point
        )
    }

    private static func resolvedButton(for type: NSEvent.EventType, buttonNumber: Int?) -> Int? {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            return 0
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged:
            return 1
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            let button = buttonNumber ?? 2
            guard button >= 2, button <= InputInjector.RemoteInput.maxMouseButton else { return nil }
            return button
        default:
            return nil
        }
    }

    /// Whether `type` (and optional `buttonNumber` for `.otherMouse*`) continues
    /// or finishes a pointer gesture that began on remote video (so dragging
    /// across edges or local chrome clamps to the video bounds instead of
    /// stalling mid-highlight).
    func continuesRemoteDrag(for type: NSEvent.EventType, buttonNumber: Int? = nil) -> Bool {
        switch type {
        case .leftMouseDragged, .leftMouseUp:
            return buttons.contains(0)
        case .rightMouseDragged, .rightMouseUp:
            return buttons.contains(1)
        case .otherMouseDragged, .otherMouseUp:
            guard let button = Self.resolvedButton(for: type, buttonNumber: buttonNumber) else {
                return false
            }
            return buttons.contains(button)
        default:
            return false
        }
    }

    func continuesRemoteDrag(for event: NSEvent) -> Bool {
        switch event.type {
        case .otherMouseDragged, .otherMouseUp:
            return continuesRemoteDrag(for: event.type, buttonNumber: event.buttonNumber)
        default:
            return continuesRemoteDrag(for: event.type)
        }
    }

    mutating func key(_ code: UInt16, modifiers: UInt64, down: Bool) -> InputInjector.RemoteInput? {
        if down {
            keys.insert(code)
            return .keyDown(keyCode: code, modifiers: modifiers)
        }
        guard keys.remove(code) != nil else { return nil }
        return .keyUp(keyCode: code, modifiers: modifiers)
    }

    mutating func releaseAll() -> [InputInjector.RemoteInput] {
        defer {
            buttons.removeAll()
            keys.removeAll()
        }
        return buttons.sorted().map { .mouseUp(button: $0, x: lastPosition.x, y: lastPosition.y) }
            + keys.map { .keyUp(keyCode: $0, modifiers: 0) }
    }
}
