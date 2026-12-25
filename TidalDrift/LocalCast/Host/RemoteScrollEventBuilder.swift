import AppKit
import CoreGraphics

/// Compact wire representation for macOS trackpad scroll gesture and momentum
/// phases. `NSEvent.Phase` raw bitmasks differ from `CGScrollPhase` and
/// `CGMomentumScrollPhase`, so translate explicitly across the boundary.
enum RemoteScrollPhase {
    static let none: UInt8 = 0
    static let began: UInt8 = 1
    static let changed: UInt8 = 2
    static let ended: UInt8 = 3
    static let cancelled: UInt8 = 4
    static let mayBegin: UInt8 = 5
    static let stationary: UInt8 = 6

    static func encode(_ phase: NSEvent.Phase) -> UInt8 {
        if phase.contains(.began) { return began }
        if phase.contains(.changed) { return changed }
        if phase.contains(.ended) { return ended }
        if phase.contains(.cancelled) { return cancelled }
        if phase.contains(.mayBegin) { return mayBegin }
        if phase.contains(.stationary) { return stationary }
        return none
    }

    static func cgScrollPhase(_ wire: UInt8) -> Int64 {
        switch wire {
        case began: return Int64(CGScrollPhase.began.rawValue)
        case changed: return Int64(CGScrollPhase.changed.rawValue)
        case ended: return Int64(CGScrollPhase.ended.rawValue)
        case cancelled: return Int64(CGScrollPhase.cancelled.rawValue)
        case mayBegin: return Int64(CGScrollPhase.mayBegin.rawValue)
        case stationary: return Int64(CGScrollPhase.changed.rawValue)
        default: return 0
        }
    }

    static func cgMomentumPhase(_ wire: UInt8) -> Int64 {
        switch wire {
        case began: return Int64(CGMomentumScrollPhase.begin.rawValue)
        case changed, stationary: return Int64(CGMomentumScrollPhase.continuous.rawValue)
        case ended, cancelled: return Int64(CGMomentumScrollPhase.end.rawValue)
        default: return Int64(CGMomentumScrollPhase.none.rawValue)
        }
    }

    static func isBoundary(_ wire: UInt8) -> Bool {
        wire == began || wire == ended || wire == cancelled || wire == mayBegin
    }
}

/// Builds events without posting them, keeping fractional input between packets.
/// Callers serialize access and reset this state when the viewer releases input.
struct RemoteScrollEventBuilder {
    private var remainderX = 0.0
    private var remainderY = 0.0
    private var previousPrecise: Bool?

    mutating func makeEvent(
        deltaX: Double,
        deltaY: Double,
        precise: Bool,
        location: CGPoint?,
        phase: UInt8 = 0,
        momentumPhase: UInt8 = 0,
        source: CGEventSource? = nil
    ) -> CGEvent? {
        guard deltaX.isFinite, deltaY.isFinite else { return nil }
        if previousPrecise != precise {
            remainderX = 0
            remainderY = 0
        }
        previousPrecise = precise
        // Bound untrusted input before converting to Int32. Preserve the small
        // remainder instead of discarding slow gestures one packet at a time.
        let x = min(max(deltaX, -10_000), 10_000) + remainderX
        let y = min(max(deltaY, -10_000), 10_000) + remainderY
        let dx = Int32(x.rounded(.towardZero))
        let dy = Int32(y.rounded(.towardZero))
        remainderX = x - Double(dx)
        remainderY = y - Double(dy)

        let cgPhase = RemoteScrollPhase.cgScrollPhase(phase)
        let cgMomentum = RemoteScrollPhase.cgMomentumPhase(momentumPhase)
        let hasPhase = cgPhase != 0 || cgMomentum != 0

        if phase == RemoteScrollPhase.ended || phase == RemoteScrollPhase.cancelled
            || momentumPhase == RemoteScrollPhase.ended || momentumPhase == RemoteScrollPhase.cancelled {
            remainderX = 0
            remainderY = 0
        }

        // Preserve zero-delta phase transitions (.began, .ended, .mayBegin,
        // momentum .end) so AppKit/WebKit rubber-banding and inertia finish cleanly.
        guard dx != 0 || dy != 0 || hasPhase else { return nil }
        guard let event = CGEvent(
            scrollWheelEvent2Source: source, units: precise ? .pixel : .line,
            wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0
        ) else { return nil }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
        if cgPhase != 0 {
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: cgPhase)
        }
        if cgMomentum != 0 {
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: cgMomentum)
        }
        if let location { event.location = location }
        return event
    }
}
