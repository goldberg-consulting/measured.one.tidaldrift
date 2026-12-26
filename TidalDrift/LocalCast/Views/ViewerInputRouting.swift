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
    mutating func pointer(_ type: NSEvent.EventType, at point: CGPoint?) -> InputInjector.RemoteInput? {
        let button = type == .rightMouseDown || type == .rightMouseUp || type == .rightMouseDragged ? 1 : 0
        switch type {
        case .leftMouseDown, .rightMouseDown:
            guard let point else { return nil }
            buttons.insert(button)
            lastPosition = point
            return .mouseDown(button: button, x: point.x, y: point.y)
        case .leftMouseUp, .rightMouseUp:
            guard buttons.remove(button) != nil else { return nil }
            lastPosition = point ?? lastPosition
            return .mouseUp(button: button, x: lastPosition.x, y: lastPosition.y)
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            guard let point, type == .mouseMoved || buttons.contains(button) else { return nil }
            lastPosition = point
            return .mouseMove(x: point.x, y: point.y)
        default:
            return nil
        }
    }

    /// Whether `type` continues or finishes a pointer gesture that began on
    /// remote video (so dragging across edges or local chrome clamps to the
    /// video bounds instead of stalling mid-highlight).
    func continuesRemoteDrag(for type: NSEvent.EventType) -> Bool {
        switch type {
        case .leftMouseDragged, .leftMouseUp:
            return buttons.contains(0)
        case .rightMouseDragged, .rightMouseUp:
            return buttons.contains(1)
        default:
            return false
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
        return buttons.map { .mouseUp(button: $0, x: lastPosition.x, y: lastPosition.y) }
            + keys.map { .keyUp(keyCode: $0, modifiers: 0) }
    }
}
