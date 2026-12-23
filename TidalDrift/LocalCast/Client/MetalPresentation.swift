import Foundation

/// Display callbacks can arrive out of order and after a session has ended.
/// Only distinct pictures that actually reached the screen count as progress.
/// Main thread only. Resizing or retrying a drawable reuses the same ticket.
struct MetalPresentation {
    struct Ticket: Equatable {
        fileprivate var generation: UInt64 = 0
        fileprivate var revision: UInt64 = 0
        fileprivate var sequence: UInt32?
    }

    private(set) var current = Ticket()
    private var displayed: UInt64 = 0

    private(set) var displayedSequence: UInt32?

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

    mutating func confirm(_ ticket: Ticket) -> Bool {
        guard isPending(ticket) else { return false }
        displayed = ticket.revision
        displayedSequence = ticket.sequence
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
        private(set) var presentedTime: TimeInterval?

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
struct VideoPlaybackClock {
    typealias Mode = LocalCastConfiguration.LatencyMode
    private var lastArrival: TimeInterval?
    private var lastPresentation: TimeInterval?
    private var interval: TimeInterval?
    private var jitter: TimeInterval = 0
    private var primed = false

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

    mutating func consume(at now: TimeInterval, queued: Int, mode: Mode,
                          newest: Bool, first: Bool) -> Int {
        let cadence = max(1.0 / 120, interval ?? 1.0 / 60)
        let bypass = newest || mode == .low
        let due = lastPresentation.map { now - $0 >= cadence * 0.85 } ?? true
        guard queued > 0 else {
            if !bypass && due { primed = false }
            return 0
        }
        let minimum = mode == .smooth ? 2 : 1
        let target = min(Self.capacity(mode), max(minimum, Int((jitter / cadence).rounded()) + 1))
        // A visibility or mode change resets the clock while retaining a
        // queued picture. That picture can be the last one on a static desktop.
        let waited = lastArrival.map { now - $0 >= 1.0 / 30 } ?? true
        guard primed || bypass || first || queued >= target || waited else { return 0 }
        primed = true
        // Balanced catches up after a burst or refresh-rate change. Preserve
        // one frame of slack beyond the measured jitter target before drawing.
        let behind = mode == .balanced && queued > target
        guard bypass || due || behind else { return 0 }
        lastPresentation = now
        if bypass { return queued }
        return behind ? max(1, queued - target) : 1
    }
}
