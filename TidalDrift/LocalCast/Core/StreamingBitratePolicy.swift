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
    /// ceiling until the next viewer or a validated capacity-ladder step-up.
    mutating func cutForCapacity() {
        decrease()
        capacityCeiling = scale
        nextIncrease = .infinity
    }

    var isAtCapacityCeiling: Bool {
        scale >= capacityCeiling - 1e-9
    }

    /// Relax the capacity ceiling smoothly when the resolution ladder steps
    /// back up or jumbo MTU widens the single-frame ceiling.
    mutating func relaxCapacityCeiling(full: Bool, at now: TimeInterval) {
        capacityCeiling = full ? 1.0 : min(1.0, capacityCeiling + 0.2)
        if scale < capacityCeiling {
            nextIncrease = min(nextIncrease, now + 2.5)
        }
    }

    private mutating func decrease() {
        scale = max(0.25, scale * 0.8)
    }

    static func nextDimension(below dimension: Int) -> Int? {
        [3840, 2560, 1920, 1280].first { $0 < dimension }
    }
}

/// Recoverable transport-capacity resolution ladder with hysteresis and an
/// anti-flapping restore cap. Prevents a one-time oversized keyframe from
/// permanently locking a 5K/4K session onto a lower rung, while stopping a
/// chronically constrained link from oscillating endlessly.
struct CapacityLadderPolicy: Equatable, Sendable {
    static let rungs = [3840, 2560, 1920, 1280]
    static let maxRestores = 2
    static let cleanTicksRequired = 15
    static let restoreCooldown: TimeInterval = 15.0

    /// Active longest-edge cap (`nil` means uncapped).
    private(set) var currentCap: Int?
    private(set) var cleanTicks = 0
    private(set) var restoresUsed = 0
    private(set) var nextRestoreAllowedAt: TimeInterval = 0
    private var maxSteppedDownFrom = 0

    /// Step down one rung below `currentDimension`, resetting the clean streak
    /// and arming a cooldown before any upward recovery is considered.
    @discardableResult
    mutating func stepDown(from currentDimension: Int, at now: TimeInterval) -> Int? {
        guard let next = StreamingBitratePolicy.nextDimension(below: currentDimension) else {
            return nil
        }
        maxSteppedDownFrom = max(maxSteppedDownFrom, currentDimension)
        currentCap = next
        cleanTicks = 0
        nextRestoreAllowedAt = now + Self.restoreCooldown
        return next
    }

    /// Reset the clean recovery streak whenever packet loss is reported.
    mutating func observeDrop(at now: TimeInterval) {
        cleanTicks = 0
        if currentCap != nil {
            nextRestoreAllowedAt = max(nextRestoreAllowedAt, now + Self.restoreCooldown)
        }
    }

    /// Feed one zero-drop telemetry tick. Returns `.some(newCap)` when stepping
    /// up one rung (or clearing the cap to `nil`), and `.none` when unchanged.
    mutating func observeCleanTick(at now: TimeInterval, atCapacityCeiling: Bool) -> Int?? {
        guard let cap = currentCap else { return .none }
        guard restoresUsed < Self.maxRestores else { return .none }
        guard atCapacityCeiling else {
            cleanTicks = 0
            return .none
        }
        guard now >= nextRestoreAllowedAt else { return .none }

        cleanTicks += 1
        guard cleanTicks >= Self.cleanTicksRequired else { return .none }

        let nextCap = nextDimensionAbove(cap)
        currentCap = nextCap
        cleanTicks = 0
        restoresUsed += 1
        nextRestoreAllowedAt = now + Self.restoreCooldown
        return .some(nextCap)
    }

    /// Immediately clear any resolution cap when Path-MTU probing unlocks 8900 B
    /// jumbo frames (raising the single-frame ceiling from ~6.95 MB to ~44 MB).
    @discardableResult
    mutating func promoteForJumboMTU() -> Bool {
        guard currentCap != nil else { return false }
        currentCap = nil
        cleanTicks = 0
        nextRestoreAllowedAt = 0
        return true
    }

    private func nextDimensionAbove(_ cap: Int) -> Int? {
        let ascending = Self.rungs.reversed()
        guard let candidate = ascending.first(where: { $0 > cap }) else { return nil }
        if maxSteppedDownFrom > 0 && candidate >= maxSteppedDownFrom {
            return nil
        }
        return candidate
    }
}
