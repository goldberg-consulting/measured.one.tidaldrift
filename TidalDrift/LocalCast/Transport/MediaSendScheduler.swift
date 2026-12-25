import Foundation
import Network

/// One media FIFO per connection. Control packets bypass the FIFO. The default
/// transport profile spaces bursts within a picture. Optional network tuning
/// applies its own byte budget across pictures.
final class MediaSendScheduler {
    enum FrameKind {
        case dependent // Video deltas and region updates need an intact picture.
        case keyFrame
        case refinement // Optional patch for an already decodable picture.
    }

    /// Snapshot the active transport profile when the sender fragments a frame.
    /// An immediate frame still waits for the previous frame's final burst.
    struct ProfilePacing: Equatable {
        let batchSize: Int
        let gapMicros: Int
        static let immediate = ProfilePacing(batchSize: .max, gapMicros: 0)
    }

    private final class Frame {
        let fragments: [Data]
        let pacing: ProfilePacing
        var index = 0

        init(fragments: [Data], pacing: ProfilePacing) {
            self.fragments = fragments
            self.pacing = pacing
        }
    }

    private enum Recovery {
        case normal, draining, waitingForKeyFrame
    }

    private final class Stream {
        let connection: NWConnection
        var budget: MediaPacingBudget
        var frames: [Frame] = []
        var refinement: Frame?
        var idle: Bool { frames.isEmpty && refinement == nil }
        var queuedBytes = 0
        var recovery = Recovery.normal
        let generation = UUID()
        init(connection: NWConnection, settings: NetworkTuning) {
            self.connection = connection
            budget = MediaPacingBudget(settings: settings)
        }
    }

    private let queue = DispatchQueue(label: "com.tidaldrift.localcast.shared-pacing", qos: .userInteractive)
    private var streams: [ObjectIdentifier: Stream] = [:]
    private let settings: NetworkTuning
    private let isReady: (NWConnection) -> Bool
    private let send: ([Data], NWConnection) -> Void
    private let dropped: () -> Void
    private let recover: () -> Void
    private var stopped = false
    /// Tracks streams with active or queued work so `UDPTransport` on `sendQueue`
    /// can bypass the scheduler's async hop safely whenever a connection is idle
    /// and custom `NetworkTuning` is off, while still preserving strict FIFO order
    /// behind any paced frame still draining.
    private let idleLock = NSLock()
    private var pendingPerConnection: [ObjectIdentifier: Int] = [:]
    private var schedulerStopped = false
    static let maximumQueuedBytes = 8_000_000
    private static let maximumRefinementBytes = 256 * 1024

    init(settings: NetworkTuning, isReady: @escaping (NWConnection) -> Bool = { $0.state == .ready },
         send: @escaping ([Data], NWConnection) -> Void,
         dropped: @escaping () -> Void, recover: @escaping () -> Void) {
        self.settings = settings.validated
        self.isReady = isReady
        self.send = send
        self.dropped = dropped
        self.recover = recover
    }

    /// True when custom NetworkTuning is off and `connection` has zero queued or
    /// draining frames, allowing the caller on `sendQueue` to transmit an
    /// immediate frame directly with no extra queue hop or reordering.
    func canBypassIfIdle(for connection: NWConnection, kind: FrameKind, pacing: ProfilePacing) -> Bool {
        guard !settings.enabled, kind != .refinement, pacing == .immediate else { return false }
        let key = ObjectIdentifier(connection)
        idleLock.lock()
        defer { idleLock.unlock() }
        return !schedulerStopped && (pendingPerConnection[key] ?? 0) == 0
    }

    func enqueue(_ fragments: [Data], on connection: NWConnection, kind: FrameKind = .dependent,
                 pacing: ProfilePacing = .immediate) {
        guard !fragments.isEmpty else { return }
        let key = ObjectIdentifier(connection)
        let admitted: Bool = idleLock.withLock {
            guard !schedulerStopped else { return false }
            pendingPerConnection[key, default: 0] += 1
            return true
        }
        guard admitted else { return }
        queue.async { [self] in
            var keptInStream = false
            defer {
                if !keptInStream { decrementPending(for: key) }
            }
            guard !stopped else { return }
            streams = streams.filter { isReady($0.value.connection) }
            let stream = streams[key] ?? Stream(connection: connection, settings: settings)
            streams[key] = stream
            if stream.recovery != .normal && kind != .keyFrame {
                dropped()
                return
            }
            let bytes = fragments.reduce(0) { $0 + $1.count }
            let idle = stream.idle
            if kind == .refinement {
                // A single optional update can use idle capacity. It never
                // consumes the video budget or triggers keyframe recovery.
                guard idle, bytes <= Self.maximumRefinementBytes else { dropped(); return }
                stream.refinement = Frame(fragments: fragments, pacing: pacing)
                keptInStream = true
                drain(key, generation: stream.generation)
                return
            }
            // Allow one large frame to finish even if it exceeds the delay target;
            // additional frames must fit the time budget and the hard memory cap.
            let timeBudgetBytes = Int(stream.budget.rateMbps * 125 * Double(settings.queueMilliseconds))
            let limit = settings.enabled ? min(Self.maximumQueuedBytes, max(bytes, timeBudgetBytes)) : Self.maximumQueuedBytes
            if kind == .keyFrame, stream.recovery == .draining || stream.queuedBytes + bytes > limit {
                replaceUnstartedFrames(in: stream, key: key, keyFrameBytes: bytes, limit: limit)
            }
            guard stream.queuedBytes + bytes <= limit else {
                dropped()
                stream.recovery = .draining
                if stream.frames.isEmpty { requestKeyFrame(for: stream) }
                return
            }
            if stream.refinement?.index == 0 {
                // An existing pacing wakeup will drain the new picture.
                stream.refinement = nil
                decrementPending(for: key)
                dropped()
            }
            stream.frames.append(Frame(fragments: fragments, pacing: pacing))
            stream.queuedBytes += bytes
            stream.recovery = .normal
            keptInStream = true
            if idle { drain(key, generation: stream.generation) }
        }
    }

    private func decrementPending(for key: ObjectIdentifier, by count: Int = 1) {
        guard count > 0 else { return }
        idleLock.lock()
        let next = (pendingPerConnection[key] ?? 0) - count
        if next > 0 {
            pendingPerConnection[key] = next
        } else {
            pendingPerConnection.removeValue(forKey: key)
        }
        idleLock.unlock()
    }

    /// A sync picture can replace an unsent backlog even while draining. Finish
    /// any picture already on the wire. If the two cannot fit together, leave
    /// the FIFO intact and request another keyframe once it drains.
    private func replaceUnstartedFrames(in stream: Stream, key: ObjectIdentifier, keyFrameBytes: Int, limit: Int) {
        var keep = 0
        var remaining = 0
        if let head = stream.frames.first, head.index > 0 {
            keep = 1
            remaining = head.fragments.dropFirst(head.index).reduce(0) { $0 + $1.count }
        }
        guard remaining + keyFrameBytes <= limit else { return }
        let skipped = stream.frames.count - keep
        stream.frames.removeLast(skipped)
        stream.queuedBytes = remaining
        decrementPending(for: key, by: skipped)
        for _ in 0..<skipped { dropped() }
    }

    private func requestKeyFrame(for stream: Stream) {
        // The encoder produces the repair asynchronously. A delta already in
        // flight must not consume the empty queue before the repair arrives.
        stream.recovery = .waitingForKeyFrame
        recover()
    }

    func reset() {
        queue.async { [self] in
            streams.removeAll()
            idleLock.withLock { pendingPerConnection.removeAll() }
        }
    }

    func feedback(incompleteFrames: Int) {
        guard settings.enabled else { return }
        queue.async { [self] in
            for stream in streams.values { stream.budget.feedback(incompleteFrames: incompleteFrames) }
        }
    }

    /// Synchronously invalidate timers before transport cancellation. Never called
    /// by the scheduler queue; UDPTransport owns lifecycle from its caller queue.
    func stop() {
        idleLock.withLock { schedulerStopped = true }
        queue.sync {
            stopped = true
            streams.removeAll()
            idleLock.withLock { pendingPerConnection.removeAll() }
        }
    }

    private func drain(_ key: ObjectIdentifier, generation: UUID) {
        guard !stopped, let stream = streams[key], stream.generation == generation else { return }
        guard isReady(stream.connection) else {
            let orphaned = stream.frames.count + (stream.refinement == nil ? 0 : 1)
            streams.removeValue(forKey: key)
            decrementPending(for: key, by: orphaned)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let delay = settings.enabled ? stream.budget.delay(at: now) : 0
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.drain(key, generation: generation) }
            return
        }
        // Always prefer ordered media. Finish an interrupted patch in later
        // idle bursts so its remote reassembly buffer can be released.
        guard let frame = stream.frames.first ?? stream.refinement else { return }
        let refinement = stream.frames.isEmpty
        var batch: [Data] = []
        var bytes = 0
        while frame.index < frame.fragments.count {
            let fragment = frame.fragments[frame.index]
            if !batch.isEmpty {
                if settings.enabled {
                    if bytes + fragment.count > stream.budget.burstBytes { break }
                } else if batch.count >= frame.pacing.batchSize { break }
            }
            batch.append(fragment)
            bytes += fragment.count
            frame.index += 1
        }
        send(batch, stream.connection)
        if !refinement { stream.queuedBytes -= bytes }
        if settings.enabled { stream.budget.sent(bytes: bytes, at: now) }
        let finished = frame.index == frame.fragments.count
        if finished {
            if refinement { stream.refinement = nil } else { stream.frames.removeFirst() }
            decrementPending(for: key)
        }
        if stream.frames.isEmpty, stream.recovery == .draining {
            requestKeyFrame(for: stream)
        }
        if !stream.idle {
            let deadline: DispatchTime
            if settings.enabled {
                deadline = .now() + stream.budget.delay(at: ProcessInfo.processInfo.systemUptime)
            } else {
                deadline = .now() + .microseconds(finished ? 0 : frame.pacing.gapMicros)
            }
            queue.asyncAfter(deadline: deadline) { [weak self] in
                self?.drain(key, generation: generation)
            }
        }
    }
}
