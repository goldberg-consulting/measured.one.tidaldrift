import Foundation

/// HostSession numbers video and tiles together, before UDP fragmentation. A
/// small delta may finish reassembly before the large picture it depends on.
/// Keep this on the serial decode queue, including the deadline callback.
final class MediaReorderBuffer {
    static let defaultTimeoutMilliseconds = 30
    static let fastLANMinTimeoutMilliseconds = 4

    /// Compute RTT-adaptive reorder wait: 4 ms on sub-millisecond 10 GbE LANs
    /// (clamped to 4...30 ms) so a single lost datagram does not stall playback
    /// for 30 ms, while keeping a 30 ms cushion on Wi-Fi / unknown-RTT links.
    static func reorderTimeoutMs(rttMs: Double, fastLAN: Bool) -> Int {
        if fastLAN {
            guard rttMs.isFinite, rttMs > 0 else { return fastLANMinTimeoutMilliseconds }
            return min(defaultTimeoutMilliseconds, max(fastLANMinTimeoutMilliseconds, Int((4.0 * rttMs).rounded(.up))))
        }
        guard rttMs.isFinite, rttMs > 0 else { return defaultTimeoutMilliseconds }
        return min(defaultTimeoutMilliseconds, max(8, Int((4.0 * rttMs).rounded(.up))))
    }

    private let queue: DispatchQueue
    private let deliver: (LocalCastPacket, Bool) -> Void
    private var window = Window()
    private var wakeup: DispatchWorkItem?
    private var scheduledDeadline: DispatchTime?

    init(queue: DispatchQueue, deliver: @escaping (LocalCastPacket, Bool) -> Void) {
        self.queue = queue
        self.deliver = deliver
    }

    func setTimeoutMilliseconds(_ milliseconds: Int) {
        dispatchPrecondition(condition: .onQueue(queue))
        window.timeoutMilliseconds = min(max(milliseconds, Self.fastLANMinTimeoutMilliseconds), Self.defaultTimeoutMilliseconds)
    }

    func insert(_ packet: LocalCastPacket) {
        dispatchPrecondition(condition: .onQueue(queue))
        window.insert(packet, at: .now())
        drain()
    }

    func reset() {
        dispatchPrecondition(condition: .onQueue(queue))
        let currentTimeout = window.timeoutMilliseconds
        wakeup?.cancel()
        wakeup = nil
        scheduledDeadline = nil
        window = Window(timeoutMilliseconds: currentTimeout)
    }

    private func drain() {
        while let next = window.pop(at: .now()) {
            deliver(next.packet, next.gapBefore)
        }

        // A static desktop may never send another update. Wake even when the
        // only remaining picture is out of order, without polling when idle.
        guard scheduledDeadline != window.deadline else { return }
        wakeup?.cancel()
        wakeup = nil
        scheduledDeadline = window.deadline
        guard let deadline = scheduledDeadline else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.scheduledDeadline = nil
            self?.wakeup = nil
            self?.drain()
        }
        wakeup = work
        queue.asyncAfter(deadline: deadline, execute: work)
    }

    /// Explicit monotonic times keep expiry independent of the sender's wall
    /// clock. In-order packets bypass the wait, even on a static screen.
    struct Window {
        private struct Entry {
            let packet: LocalCastPacket
            let deadline: DispatchTime
        }

        private var expected: UInt32?
        private var pending: [Entry] = [] // Arrival order, oldest deadline first.
        private var bytes = 0
        private let maxPackets: Int
        private let maxBytes: Int
        var timeoutMilliseconds: Int

        init(maxPackets: Int = 8, maxBytes: Int = 8 << 20, timeoutMilliseconds: Int = MediaReorderBuffer.defaultTimeoutMilliseconds) {
            self.maxPackets = maxPackets
            self.maxBytes = maxBytes
            self.timeoutMilliseconds = min(max(timeoutMilliseconds, MediaReorderBuffer.fastLANMinTimeoutMilliseconds),
                                           MediaReorderBuffer.defaultTimeoutMilliseconds)
        }

        var deadline: DispatchTime? { pending.first?.deadline }

        private mutating func discardOlderPackets(than sequence: UInt32) {
            // Unanchored packets can span either side of zero. Once a baseline
            // is known, never leave an older or ambiguous update in the queue.
            pending.removeAll { Int32(bitPattern: $0.packet.sequenceNumber &- sequence) < 0 }
            bytes = pending.reduce(0) { $0 + $1.packet.payload.count }
        }

        mutating func insert(_ packet: LocalCastPacket, at now: DispatchTime) {
            guard packet.type == .videoFrame || packet.type == .tileUpdate else { return }
            let sequence = packet.sequenceNumber
            // Signed serial-number distance handles UInt32 wrap. The half-range
            // boundary is ambiguous, so never treat it as a forward jump.
            if let expected, Int32(bitPattern: sequence &- expected) < 0 { return }
            guard !pending.contains(where: { $0.packet.sequenceNumber == sequence }) else { return }

            // Do not establish a fresh epoch from a delta that outran its first
            // keyframe. Both legacy and negotiated framing identify a sync picture.
            if expected == nil, Self.startsPictureSequence(packet) {
                discardOlderPackets(than: sequence)
                expected = sequence
            }
            pending.append(Entry(packet: packet, deadline: now + .milliseconds(timeoutMilliseconds)))
            bytes += packet.payload.count
        }

        mutating func pop(at now: DispatchTime) -> (packet: LocalCastPacket, gapBefore: Bool)? {
            guard let first = pending.first else { return nil }
            let index: Int
            if let expected, let ready = pending.firstIndex(where: { $0.packet.sequenceNumber == expected }) {
                index = ready
            } else {
                guard first.deadline <= now || pending.count > maxPackets || bytes > maxBytes else { return nil }
                // Advance only to the nearest available sequence, never across
                // an intact run. A huge forward jump costs at most one scan.
                let origin = expected ?? first.packet.sequenceNumber
                guard let nearest = pending.indices.min(by: {
                    Int32(bitPattern: pending[$0].packet.sequenceNumber &- origin)
                        < Int32(bitPattern: pending[$1].packet.sequenceNumber &- origin)
                }) else { return nil }
                index = nearest
            }
            let packet = pending.remove(at: index).packet
            bytes -= packet.payload.count
            let gap = expected != packet.sequenceNumber
            if expected == nil { discardOlderPackets(than: packet.sequenceNumber) }
            expected = packet.sequenceNumber &+ 1
            return (packet, gap)
        }

        private static func startsPictureSequence(_ packet: LocalCastPacket) -> Bool {
            packet.type == .videoFrame && VideoAccessUnit.startsPictureSequence(packet.payload)
        }
    }
}
