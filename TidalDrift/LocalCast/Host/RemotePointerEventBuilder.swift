import AppKit
import CoreGraphics
import Foundation

/// Builds mouse move, drag, down, and up `CGEvent`s with native macOS HID
/// semantics: multi-click `clickState` (1/2/3+ on down, drag, and up),
/// monotonic `mouseEventNumber` per gesture, accumulated `mouseEventDeltaX`/Y,
/// pre-click pointer positioning, final drag synthesis before release, and
/// remote held modifier flags.
/// Callers serialize access and reset this state when the viewer releases input.
struct RemotePointerEventBuilder {
    static let defaultMaxClickDistance: CGFloat = 5.0
    static let positionEpsilon: CGFloat = 0.5
    static let fallbackDoubleClickInterval: TimeInterval = 0.5

    let maxClickDistance: CGFloat
    private let doubleClickIntervalProvider: () -> TimeInterval

    private(set) var heldButton: Int?
    private var activeClickCount: Int = 1
    private var activeEventNumber: Int64 = 0
    private var nextEventNumber: Int64 = 1

    private var lastClickButton: Int?
    private var lastClickTime: TimeInterval?
    private var lastClickPoint: CGPoint?
    private var lastClickCount: Int = 0
    private var lastGestureDragged = false

    private(set) var lastPointerPoint: CGPoint?
    private var deltaRemainderX: Double = 0
    private var deltaRemainderY: Double = 0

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

    mutating func makeMoveEvents(
        to point: CGPoint,
        modifiers: CGEventFlags = [],
        source: CGEventSource? = nil
    ) -> [CGEvent] {
        guard point.x.isFinite, point.y.isFinite else { return [] }
        if let held = heldButton {
            if let anchor = lastClickPoint, Self.distance(from: anchor, to: point) > maxClickDistance {
                lastGestureDragged = true
            }
            guard let event = makeDragEvent(
                button: held,
                to: point,
                clickCount: activeClickCount,
                eventNumber: activeEventNumber,
                modifiers: modifiers,
                source: source
            ) else { return [] }
            return [event]
        }

        if let anchor = lastClickPoint, Self.distance(from: anchor, to: point) > maxClickDistance {
            clearClickChain()
        }
        guard let event = makePlainMoveEvent(to: point, modifiers: modifiers, source: source) else {
            return []
        }
        return [event]
    }

    mutating func makeMouseDownEvents(
        button: Int,
        at point: CGPoint,
        timestamp: TimeInterval,
        modifiers: CGEventFlags = [],
        source: CGEventSource? = nil
    ) -> [CGEvent] {
        guard point.x.isFinite, point.y.isFinite,
              let mouseButton = CGMouseButton(rawValue: UInt32(button)) else { return [] }

        var events: [CGEvent] = []
        if heldButton == nil,
           lastPointerPoint.map({ Self.distance(from: $0, to: point) >= Self.positionEpsilon }) ?? true,
           let moveEvent = makePlainMoveEvent(to: point, modifiers: modifiers, source: source) {
            events.append(moveEvent)
        }

        let clickCount = nextClickCount(button: button, at: point, timestamp: timestamp)
        let eventNumber = allocateEventNumber()

        guard let downEvent = CGEvent(
            mouseEventSource: source,
            mouseType: Self.downEventType(for: button),
            mouseCursorPosition: point,
            mouseButton: mouseButton
        ) else {
            return events
        }
        downEvent.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        downEvent.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        Self.applyModifiers(modifiers, to: downEvent)

        heldButton = button
        activeClickCount = clickCount
        activeEventNumber = eventNumber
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
        modifiers: CGEventFlags = [],
        source: CGEventSource? = nil
    ) -> [CGEvent] {
        guard point.x.isFinite, point.y.isFinite,
              let mouseButton = CGMouseButton(rawValue: UInt32(button)) else { return [] }

        var events: [CGEvent] = []
        let matchesHeld = heldButton == button
        let clickCount = matchesHeld ? max(1, activeClickCount) : 1
        let eventNumber = matchesHeld ? activeEventNumber : allocateEventNumber()

        if matchesHeld,
           let previous = lastPointerPoint,
           Self.distance(from: previous, to: point) >= Self.positionEpsilon,
           let dragEvent = makeDragEvent(
               button: button,
               to: point,
               clickCount: clickCount,
               eventNumber: eventNumber,
               modifiers: modifiers,
               source: source
           ) {
            events.append(dragEvent)
        }

        if matchesHeld, let anchor = lastClickPoint, Self.distance(from: anchor, to: point) > maxClickDistance {
            lastGestureDragged = true
        }

        guard let upEvent = CGEvent(
            mouseEventSource: source,
            mouseType: Self.upEventType(for: button),
            mouseCursorPosition: point,
            mouseButton: mouseButton
        ) else {
            return events
        }
        upEvent.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        upEvent.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        Self.applyModifiers(modifiers, to: upEvent)

        if matchesHeld { heldButton = nil }
        lastPointerPoint = point
        deltaRemainderX = 0
        deltaRemainderY = 0

        events.append(upEvent)
        return events
    }

    mutating func reset() {
        heldButton = nil
        activeClickCount = 1
        activeEventNumber = 0
        clearClickChain()
        lastPointerPoint = nil
        deltaRemainderX = 0
        deltaRemainderY = 0
    }

    private mutating func clearClickChain() {
        lastClickButton = nil
        lastClickTime = nil
        lastClickPoint = nil
        lastClickCount = 0
        lastGestureDragged = false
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
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { return nil }
        let (dx, dy) = consumeDelta(to: point)
        event.setIntegerValueField(.mouseEventDeltaX, value: dx)
        event.setIntegerValueField(.mouseEventDeltaY, value: dy)
        Self.applyModifiers(modifiers, to: event)
        return event
    }

    private mutating func makeDragEvent(
        button: Int,
        to point: CGPoint,
        clickCount: Int,
        eventNumber: Int64,
        modifiers: CGEventFlags,
        source: CGEventSource?
    ) -> CGEvent? {
        let mouseButton = CGMouseButton(rawValue: UInt32(button)) ?? .left
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: Self.dragEventType(for: button),
            mouseCursorPosition: point,
            mouseButton: mouseButton
        ) else { return nil }
        let (dx, dy) = consumeDelta(to: point)
        event.setIntegerValueField(.mouseEventDeltaX, value: dx)
        event.setIntegerValueField(.mouseEventDeltaY, value: dy)
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        event.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        Self.applyModifiers(modifiers, to: event)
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

    private static func applyModifiers(_ modifiers: CGEventFlags, to event: CGEvent) {
        guard !modifiers.isEmpty else { return }
        event.flags.formUnion(modifiers)
    }

    private static func distance(from lhs: CGPoint, to rhs: CGPoint) -> CGFloat {
        hypot(rhs.x - lhs.x, rhs.y - lhs.y)
    }

    private static func downEventType(for button: Int) -> CGEventType {
        button == 0 ? .leftMouseDown : (button == 1 ? .rightMouseDown : .otherMouseDown)
    }

    private static func upEventType(for button: Int) -> CGEventType {
        button == 0 ? .leftMouseUp : (button == 1 ? .rightMouseUp : .otherMouseUp)
    }

    private static func dragEventType(for button: Int) -> CGEventType {
        button == 0 ? .leftMouseDragged : (button == 1 ? .rightMouseDragged : .otherMouseDragged)
    }
}
