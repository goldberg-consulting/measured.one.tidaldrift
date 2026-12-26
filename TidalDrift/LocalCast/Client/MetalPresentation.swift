import Foundation

/// Pure display refresh capability snapshot used to gate Immediate Present
/// (`CAMetalLayer.displaySyncEnabled = false`) to >=120 Hz or VRR displays so
/// fixed-refresh 60 Hz panels remain tear-free.
struct DisplayRefreshCapabilities: Equatable {
    static let immediatePresentMinimumHz = 120

    let maximumFramesPerSecond: Int
    let minimumRefreshInterval: TimeInterval
    let maximumRefreshInterval: TimeInterval

    /// True when the panel exposes a Variable Refresh Rate range (e.g.
    /// ProMotion or Adaptive Sync) with distinct min and max refresh intervals.
    var isVariableRefreshRate: Bool {
        minimumRefreshInterval.isFinite
            && maximumRefreshInterval.isFinite
            && minimumRefreshInterval > 0
            && maximumRefreshInterval > minimumRefreshInterval + 0.0005
    }

    var supportsImmediatePresent: Bool {
        maximumFramesPerSecond >= Self.immediatePresentMinimumHz || isVariableRefreshRate
    }

    /// Resolve `CAMetalLayer.displaySyncEnabled`. Disables V-Sync wait only
    /// when the user opted into Immediate Present AND the active display is
    /// >=120 Hz or VRR.
    func displaySyncEnabled(immediatePresentRequested: Bool) -> Bool {
        !(immediatePresentRequested && supportsImmediatePresent)
    }
}

/// Display callbacks can arrive out of order and after a session has ended.
/// Only distinct pictures that actually reached the screen count as progress.
/// Resizing or retrying a drawable reuses the same ticket.
struct MetalPresentation {
    struct Ticket: Equatable {
        fileprivate var generation: UInt64 = 0
        fileprivate var revision: UInt64 = 0
        fileprivate var sequence: UInt32?
    }

    private(set) var current = Ticket()
    private var displayed: UInt64 = 0

    private(set) var displayedSequence: UInt32?
    private(set) var lastTargetPresentationTime: TimeInterval?
    /// Signed difference (`presentedTime - targetPresentationTime`) for the
    /// most recently confirmed scan-out when a display-link target was supplied.
    private(set) var lastPresentationTimingError: TimeInterval?

    mutating func pictureChanged(sequence: UInt32? = nil) {
        current.revision &+= 1
        current.sequence = sequence
    }

    mutating func invalidateCallbacks() {
        current.generation &+= 1
    }

    func isPending(_ ticket: Ticket) -> Bool {
        ticket.generation == current.generation && ticket.revision > displayed
    }

    mutating func confirm(
        _ ticket: Ticket,
        targetPresentationTime: TimeInterval? = nil,
        presentedTime: TimeInterval? = nil
    ) -> Bool {
        guard isPending(ticket) else { return false }
        displayed = ticket.revision
        displayedSequence = ticket.sequence
        if let target = targetPresentationTime, target.isFinite, target > 0,
           let actual = presentedTime, actual.isFinite, actual > 0 {
            lastTargetPresentationTime = target
            lastPresentationTimingError = actual - target
        }
        return true
    }

    /// Command completion and scan-out are independent Metal callbacks. Both
    /// must succeed, in either order, before the viewer can report a picture.
    final class Receipt {
        enum Event {
            case completed
            case presented(at: TimeInterval)
        }

        private var completed = false
        let targetPresentationTime: TimeInterval?
        private(set) var presentedTime: TimeInterval?

        init(targetPresentationTime: TimeInterval? = nil) {
            if let targetPresentationTime, targetPresentationTime.isFinite, targetPresentationTime > 0 {
                self.targetPresentationTime = targetPresentationTime
            } else {
                self.targetPresentationTime = nil
            }
        }

        var presentationTimingError: TimeInterval? {
            guard let presentedTime, let targetPresentationTime else { return nil }
            return presentedTime - targetPresentationTime
        }

        func record(_ event: Event) -> Bool {
            switch event {
            case .completed: completed = true
            case .presented(let time): presentedTime = time.isFinite && time > 0 ? time : nil
            }
            return completed && presentedTime != nil
        }
    }
}

/// Drained by the display link under the same lock as the full-frame queue.
/// A full picture supersedes every previous tile. Bound both bytes and work
/// when the display is occluded or the main thread cannot keep up.
struct PendingCanvasTiles {
    private(set) var tiles: [TileCodec.Tile] = []
    private(set) var needsFullPicture = false
    private(set) var sequence: UInt32?
    private var bytes = 0

    mutating func append(_ tile: TileCodec.Tile, sequence: UInt32? = nil) {
        guard !needsFullPicture else { return }
        guard tiles.count < 64, tile.bgra.count <= 32 * 1024 * 1024 - bytes else {
            tiles.removeAll()
            self.sequence = nil
            bytes = 0
            needsFullPicture = true
            return
        }
        tiles.append(tile)
        if let sequence { self.sequence = sequence }
        bytes += tile.bgra.count
    }
}

/// A display tick can consume several decoded pictures, presenting the newest
/// of those consumed. This never skips reference frames inside VideoToolbox.
/// When `CAMetalDisplayLink`'s `targetPresentationTimestamp` is supplied, the
/// clock measures the hardware scanout interval and arrival-to-wake phase
/// error so 1:1 `.low` streams do not chatter between duplicate and skip ticks
/// when host and viewer crystals drift across the display-link wake boundary.
struct VideoPlaybackClock {
    typealias Mode = LocalCastConfiguration.LatencyMode

    private static let phaseHysteresisFraction: Double = 0.35
    private static let sameRateTolerance: Double = 0.15

    private var lastArrival: TimeInterval?
    private var lastPresentation: TimeInterval?
    private var interval: TimeInterval?
    private var jitter: TimeInterval = 0
    private var primed = false

    private var lastTargetPresentation: TimeInterval?
    private var smoothedWakeOffset: TimeInterval?
    private(set) var displayInterval: TimeInterval?
    private(set) var presentationLeadTime: TimeInterval?
    /// Signed arrival margin (`nominalWake - lastArrival`) relative to the
    /// crystal-locked `targetPresentationTimestamp` grid. Near-zero values
    /// mean arrivals are crossing the display-link wake boundary.
    private(set) var phaseError: TimeInterval = 0
    private(set) var phaseGuardHolds = 0

    static func capacity(_ mode: Mode) -> Int {
        switch mode {
        case .low: return 2
        case .balanced: return 6
        case .smooth: return 10
        }
    }

    mutating func arrived(at now: TimeInterval) {
        defer { lastArrival = now }
        guard let lastArrival else { return }
        let sample = now - lastArrival
        if sample >= 0.1 {
            // The first change on an idle desktop should appear immediately.
            interval = nil
            jitter = 0
            primed = false
            phaseError = 0
            return
        }
        guard let interval else {
            // Seed from the first two arrivals. A fixed 60 Hz estimate can
            // leave a 120 Hz stream permanently behind, even on a clean LAN.
            self.interval = min(1.0 / 30, max(1.0 / 120, sample))
            return
        }
        jitter = 0.9 * jitter + 0.1 * abs(sample - interval)
        self.interval = 0.9 * interval + 0.1 * sample
    }

    mutating func consume(
        at now: TimeInterval,
        queued: Int,
        mode: Mode,
        newest: Bool,
        first: Bool,
        targetPresentationTimestamp: TimeInterval? = nil
    ) -> Int {
        recordDisplayTick(at: now, targetPresentationTimestamp: targetPresentationTimestamp)
        let cadence = max(1.0 / 120, interval ?? displayInterval ?? 1.0 / 60)
        let bypass = newest || mode == .low
        let due = lastPresentation.map { now - $0 >= cadence * 0.85 } ?? true
        guard queued > 0 else {
            if !bypass && due { primed = false }
            return 0
        }
        updateArrivalPhase(at: now, cadence: cadence, targetPresentationTimestamp: targetPresentationTimestamp)
        let target = targetQueueDepth(for: mode, cadence: cadence)
        guard shouldReleaseFrame(at: now, queued: queued, target: target, bypass: bypass, first: first) else {
            return 0
        }
        primed = true
        let behind = mode == .balanced && queued > target
        guard bypass || due || behind else { return 0 }
        lastPresentation = now
        if newest { return queued }
        if mode == .low {
            return consumeLowLatency(queued: queued, cadence: cadence, targetPresentationTimestamp: targetPresentationTimestamp)
        }
        return behind ? max(1, queued - target) : 1
    }

    private func targetQueueDepth(for mode: Mode, cadence: TimeInterval) -> Int {
        let minimum = mode == .smooth ? 2 : 1
        return min(Self.capacity(mode), max(minimum, Int((jitter / cadence).rounded()) + 1))
    }

    private func shouldReleaseFrame(
        at now: TimeInterval,
        queued: Int,
        target: Int,
        bypass: Bool,
        first: Bool
    ) -> Bool {
        if primed || bypass || first || queued >= target { return true }
        // A visibility or mode change resets the clock while retaining a
        // queued picture. That picture can be the last one on a static desktop.
        return lastArrival.map { now - $0 >= 1.0 / 30 } ?? true
    }

    private mutating func consumeLowLatency(
        queued: Int,
        cadence: TimeInterval,
        targetPresentationTimestamp: TimeInterval?
    ) -> Int {
        guard shouldHoldPhaseBoundaryFrame(
            queued: queued,
            cadence: cadence,
            targetPresentationTimestamp: targetPresentationTimestamp
        ) else {
            return queued
        }
        phaseGuardHolds += 1
        return 1
    }

    private mutating func recordDisplayTick(at now: TimeInterval, targetPresentationTimestamp: TimeInterval?) {
        guard let target = targetPresentationTimestamp, target.isFinite, target > 0 else { return }
        if let previous = lastTargetPresentation {
            let delta = target - previous
            if delta >= 1.0 / 240.0, delta <= 1.0 / 20.0 {
                displayInterval = displayInterval.map { 0.85 * $0 + 0.15 * delta } ?? delta
            }
        }
        lastTargetPresentation = target
        let wakeOffset = target - now
        let maxWakeOffset = max(0.05, (displayInterval ?? 1.0 / 60.0) * 3.0)
        if wakeOffset.isFinite, wakeOffset >= 0, wakeOffset <= maxWakeOffset {
            smoothedWakeOffset = smoothedWakeOffset.map { 0.9 * $0 + 0.1 * wakeOffset } ?? wakeOffset
        }
    }

    private mutating func updateArrivalPhase(
        at now: TimeInterval,
        cadence: TimeInterval,
        targetPresentationTimestamp: TimeInterval?
    ) {
        guard let target = targetPresentationTimestamp, target.isFinite, target > 0,
              let lastArrival else { return }
        let lead = target - lastArrival
        let period = displayInterval ?? cadence
        guard lead.isFinite, lead >= 0, lead <= period * 4 else { return }
        presentationLeadTime = presentationLeadTime.map { 0.85 * $0 + 0.15 * lead } ?? lead
        let wake = smoothedWakeOffset ?? max(0, target - now)
        let nominalWake = target - wake
        phaseError = nominalWake - lastArrival
    }

    private func shouldHoldPhaseBoundaryFrame(
        queued: Int,
        cadence: TimeInterval,
        targetPresentationTimestamp: TimeInterval?
    ) -> Bool {
        guard queued == 2,
              let target = targetPresentationTimestamp, target.isFinite, target > 0,
              let displayPeriod = displayInterval,
              let wake = smoothedWakeOffset,
              let lastArrival else { return false }
        guard abs(cadence - displayPeriod) <= displayPeriod * Self.sameRateTolerance else {
            return false
        }
        let nominalWake = target - wake
        let margin = nominalWake - lastArrival
        return margin < displayPeriod * Self.phaseHysteresisFraction
    }
}
