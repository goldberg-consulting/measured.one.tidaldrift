import AppKit
import CoreGraphics
import Foundation

/// Builds mouse move, drag, down, and up `CGEvent`s with native macOS HID
/// semantics: multi-click `clickState` (1/2/3+ on down, drag, and up),
/// monotonic `mouseEventNumber` per gesture, accumulated `mouseEventDeltaX`/Y,
/// pre-click pointer positioning, final drag synthesis before release,
/// explicit button numbers (`0...31` for extra buttons), and explicit modifier
/// flag stamping (clearing stray HID flags when `modifiers` is empty).
/// Callers serialize access and reset this state when the viewer releases input.
struct RemotePointerEventBuilder {
    static let defaultMaxClickDistance: CGFloat = 5.0
    static let positionEpsilon: CGFloat = 0.5
    static let fallbackDoubleClickInterval: TimeInterval = 0.5

    private struct ActiveGesture {
        let clickCount: Int
        let eventNumber: Int64
    }

    let maxClickDistance: CGFloat
    private let doubleClickIntervalProvider: () -> TimeInterval

    /// Buttons currently held down in press order (0 = left, 1 = right,
    /// 2 = middle, 3 = back, 4 = forward, ...).
    private(set) var heldButtons: [Int] = []
    private var activeGestures: [Int: ActiveGesture] = [:]
    private var nextEventNumber: Int64 = 1

    private var lastClickButton: Int?
    private var lastClickTime: TimeInterval?
    private var lastClickPoint: CGPoint?
    private var lastClickCount: Int = 0
    private var lastGestureDragged = false

    private(set) var lastPointerPoint: CGPoint?
    private var deltaRemainderX: Double = 0
    private var deltaRemainderY: Double = 0

    var heldButton: Int? {
        heldButtons.last
    }

    init(
        maxClickDistance: CGFloat = RemotePointerEventBuilder.defaultMaxClickDistance,
        doubleClickIntervalProvider: @escaping () -> TimeInterval = {
            let interval = NSEvent.doubleClickInterval
            return interval.isFinite && interval > 0
                ? interval
                : RemotePointerEventBuilder.fallbackDoubleClickInterval
        }
    ) {
        self.maxClickDistance = max(0, maxClickDistance)
        self.doubleClickIntervalProvider = doubleClickIntervalProvider
    }

    /// Build events for a `.mouseMove` packet. Legacy/mobile clients send plain
    /// moves while a button is held; promote those to drags for the most
    /// recently pressed button so drags track live.
    mutating func makeMoveEvents(
        to point: CGPoint,
        modifiers: CGEventFlags = [],
        source: CGEventSource? = nil
    ) -> [CGEvent] {
        guard point.x.isFinite, point.y.isFinite else { return [] }
        if let held = heldButtons.last {
            return makeDragEvents(button: held, to: point, modifiers: modifiers, source: source)
        }

        if let anchor = lastClickPoint, Self.distance(from: anchor, to: point) > maxClickDistance {
            resetClickChain()
        }
        guard let event = makePlainMoveEvent(to: point, modifiers: modifiers, source: source) else {
            return []
        }
        return [event]
    }

    /// Build events for an explicit `.mouseDragged` packet carrying `button`.
    mutating func makeDragEvents(
        button: Int,
        to point: CGPoint,
        modifiers: CGEventFlags = [],
        source: CGEventSource? = nil
    ) -> [CGEvent] {
        guard point.x.isFinite, point.y.isFinite,
              button >= 0, button <= InputInjector.RemoteInput.maxMouseButton else { return [] }

        if button == lastClickButton,
           let anchor = lastClickPoint,
           Self.distance(from: anchor, to: point) > maxClickDistance {
            lastGestureDragged = true
        }

        let gesture = activeGestures[button] ?? ActiveGesture(
            clickCount: 1,
            eventNumber: allocateEventNumber()
        )
        guard let event = makeDragEvent(
            button: button,
            to: point,
            gesture: gesture,
            modifiers: modifiers,
            source: source
        ) else { return [] }
        return [event]
    }

    mutating func makeMouseDownEvents(
        button: Int,
        at point: CGPoint,
        timestamp: TimeInterval,
        clickCount requestedClickCount: Int = 1,
        modifiers: CGEventFlags = [],
        source: CGEventSource? = nil
    ) -> [CGEvent] {
        guard point.x.isFinite, point.y.isFinite,
              button >= 0, button <= InputInjector.RemoteInput.maxMouseButton else { return [] }

        var events: [CGEvent] = []
        if heldButtons.isEmpty,
           lastPointerPoint.map({ Self.distance(from: $0, to: point) >= Self.positionEpsilon }) ?? true,
           let moveEvent = makePlainMoveEvent(to: point, modifiers: modifiers, source: source) {
            events.append(moveEvent)
        }

        let trackedClickCount = nextClickCount(button: button, at: point, timestamp: timestamp)
        let clickCount = max(trackedClickCount, max(1, requestedClickCount))
        let eventNumber = allocateEventNumber()

        guard let downEvent = InputInjector.makeMouseEvent(
            type: InputInjector.mouseEventType(for: button, phase: .down),
            button: button,
            location: point,
            clickCount: clickCount,
            modifiers: modifiers.rawValue,
            source: source
        ) else {
            return events
        }
        downEvent.setIntegerValueField(.mouseEventNumber, value: eventNumber)

        heldButtons.removeAll { $0 == button }
        heldButtons.append(button)
        activeGestures[button] = ActiveGesture(clickCount: clickCount, eventNumber: eventNumber)
        lastClickButton = button
        lastClickTime = timestamp
        lastClickPoint = point
        lastClickCount = clickCount
        lastGestureDragged = false
        lastPointerPoint = point
        deltaRemainderX = 0
        deltaRemainderY = 0

        events.append(downEvent)
        return events
    }

    mutating func makeMouseUpEvents(
        button: Int,
        at point: CGPoint,
        clickCount requestedClickCount: Int = 1,
        modifiers: CGEventFlags = [],
        source: CGEventSource? = nil
    ) -> [CGEvent] {
        guard point.x.isFinite, point.y.isFinite,
              button >= 0, button <= InputInjector.RemoteInput.maxMouseButton else { return [] }

        var events: [CGEvent] = []
        let heldGesture = activeGestures.removeValue(forKey: button)
        let matchesHeld = heldGesture != nil
        let clickCount = heldGesture?.clickCount ?? max(1, requestedClickCount)
        let eventNumber = heldGesture?.eventNumber ?? allocateEventNumber()
        let gesture = ActiveGesture(clickCount: clickCount, eventNumber: eventNumber)

        if matchesHeld,
           let previous = lastPointerPoint,
           Self.distance(from: previous, to: point) >= Self.positionEpsilon,
           let dragEvent = makeDragEvent(
               button: button,
               to: point,
               gesture: gesture,
               modifiers: modifiers,
               source: source
           ) {
            events.append(dragEvent)
        }

        if matchesHeld,
           button == lastClickButton,
           let anchor = lastClickPoint,
           Self.distance(from: anchor, to: point) > maxClickDistance {
            lastGestureDragged = true
        }

        guard let upEvent = InputInjector.makeMouseEvent(
            type: InputInjector.mouseEventType(for: button, phase: .up),
            button: button,
            location: point,
            clickCount: clickCount,
            modifiers: modifiers.rawValue,
            source: source
        ) else {
            heldButtons.removeAll { $0 == button }
            return events
        }
        upEvent.setIntegerValueField(.mouseEventNumber, value: eventNumber)

        heldButtons.removeAll { $0 == button }
        lastPointerPoint = point
        deltaRemainderX = 0
        deltaRemainderY = 0

        events.append(upEvent)
        return events
    }

    /// Clear any multi-click chain so the next press starts cleanly at `clickState = 1`
    /// (for example, when activating an inactive background window).
    mutating func resetClickChain() {
        lastClickButton = nil
        lastClickTime = nil
        lastClickPoint = nil
        lastClickCount = 0
        lastGestureDragged = false
    }

    mutating func reset() {
        heldButtons.removeAll()
        activeGestures.removeAll()
        resetClickChain()
        lastPointerPoint = nil
        deltaRemainderX = 0
        deltaRemainderY = 0
    }

    private func nextClickCount(button: Int, at point: CGPoint, timestamp: TimeInterval) -> Int {
        guard !lastGestureDragged,
              lastClickButton == button,
              let previousTime = lastClickTime,
              let previousPoint = lastClickPoint else {
            return 1
        }
        let interval = doubleClickIntervalProvider()
        let elapsed = timestamp - previousTime
        guard elapsed >= 0, elapsed <= interval,
              Self.distance(from: previousPoint, to: point) <= maxClickDistance else {
            return 1
        }
        return lastClickCount + 1
    }

    private mutating func allocateEventNumber() -> Int64 {
        let number = nextEventNumber
        nextEventNumber = nextEventNumber == Int64.max ? 1 : nextEventNumber + 1
        return number
    }

    private mutating func makePlainMoveEvent(
        to point: CGPoint,
        modifiers: CGEventFlags,
        source: CGEventSource?
    ) -> CGEvent? {
        guard let event = InputInjector.makeMouseEvent(
            type: .mouseMoved,
            button: 0,
            location: point,
            modifiers: modifiers.rawValue,
            source: source
        ) else { return nil }
        let (dx, dy) = consumeDelta(to: point)
        event.setIntegerValueField(.mouseEventDeltaX, value: dx)
        event.setIntegerValueField(.mouseEventDeltaY, value: dy)
        return event
    }

    private mutating func makeDragEvent(
        button: Int,
        to point: CGPoint,
        gesture: ActiveGesture,
        modifiers: CGEventFlags,
        source: CGEventSource?
    ) -> CGEvent? {
        guard let event = InputInjector.makeMouseEvent(
            type: InputInjector.mouseEventType(for: button, phase: .drag),
            button: button,
            location: point,
            clickCount: gesture.clickCount,
            modifiers: modifiers.rawValue,
            source: source
        ) else { return nil }
        let (dx, dy) = consumeDelta(to: point)
        event.setIntegerValueField(.mouseEventDeltaX, value: dx)
        event.setIntegerValueField(.mouseEventDeltaY, value: dy)
        event.setIntegerValueField(.mouseEventNumber, value: gesture.eventNumber)
        return event
    }

    private mutating func consumeDelta(to point: CGPoint) -> (dx: Int64, dy: Int64) {
        guard let previous = lastPointerPoint else {
            lastPointerPoint = point
            deltaRemainderX = 0
            deltaRemainderY = 0
            return (0, 0)
        }
        let rawX = Double(point.x - previous.x) + deltaRemainderX
        let rawY = Double(point.y - previous.y) + deltaRemainderY
        let dx = Int64(rawX.rounded(.towardZero))
        let dy = Int64(rawY.rounded(.towardZero))
        deltaRemainderX = rawX - Double(dx)
        deltaRemainderY = rawY - Double(dy)
        lastPointerPoint = point
        return (dx, dy)
    }

    private static func distance(from lhs: CGPoint, to rhs: CGPoint) -> CGFloat {
        hypot(rhs.x - lhs.x, rhs.y - lhs.y)
    }
}
