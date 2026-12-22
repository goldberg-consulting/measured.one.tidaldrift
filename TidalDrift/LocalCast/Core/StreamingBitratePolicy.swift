import Foundation

/// One decision per authenticated feedback window. Use host uptime, since the
/// viewer's wall clock can differ and a clock adjustment must not delay recovery.
struct StreamingBitratePolicy {
    private(set) var scale = 1.0
    private var capacityCeiling = 1.0
    private var nextDecrease: TimeInterval
    private var nextIncrease: TimeInterval = .infinity

    init(graceUntil: TimeInterval = 0) {
        nextDecrease = graceUntil
    }

    /// Only a new loss or an actual increase moves the recovery deadline.
    /// No feedback is not evidence that the link has recovered.
    mutating func observe(droppedFrames: Int, at now: TimeInterval, enabled: Bool) {
        if !enabled {
            scale = capacityCeiling
            nextIncrease = .infinity
        } else if droppedFrames > 0 {
            if now >= nextDecrease {
                decrease()
                nextDecrease = now + 0.5
            }
            nextIncrease = now + 2.5
        } else if droppedFrames == 0, scale < capacityCeiling, now >= nextIncrease {
            scale = min(capacityCeiling, scale + 0.1)
            nextIncrease = now + 2.5
        }
    }

    /// Fragment limits apply even with adaptive quality disabled. Keep this
    /// ceiling until the next viewer so recovery cannot recreate oversized frames.
    mutating func cutForCapacity() {
        decrease()
        capacityCeiling = scale
        nextIncrease = .infinity
    }

    private mutating func decrease() {
        scale = max(0.25, scale * 0.8)
    }

    static func nextDimension(below dimension: Int) -> Int? {
        [3840, 2560, 1920, 1280].first { $0 < dimension }
    }
}
