import Foundation
import Network

/// A static desktop needs no redraw. Start the clock only when there is
/// media waiting for a picture, including before the first frame.
struct PictureWatchdog {
    enum Action: Equatable {
        case redraw, keyframe, resetDecoder, resetRenderer, requestH264, stalled
    }

    private var pendingSince: TimeInterval?
    var hasPendingPicture: Bool { pendingSince != nil }
    private var decoded = false
    private var step = 0
    private var nextAttempt: TimeInterval = 0
    private(set) var requestedH264 = false

    mutating func received(at time: TimeInterval) {
        if pendingSince == nil { pendingSince = time }
    }

    mutating func producedPicture() { decoded = true }

    mutating func presented() {
        pendingSince = nil
        decoded = false
        step = 0
        nextAttempt = 0
    }

    mutating func check(at now: TimeInterval, paused: Bool, canChangeCodec: Bool) -> Action? {
        guard let pendingSince else { return nil }
        if paused {
            self.pendingSince = now
            step = 0
            nextAttempt = 0
            return nil
        }
        guard now - pendingSince >= 2, now >= nextAttempt, step < 4 else { return nil }
        defer {
            step += 1
            nextAttempt = now + (step == 3 ? 4 : 2)
        }
        switch step {
        case 0: return decoded ? .redraw : .keyframe
        case 1:
            let retry: Action = decoded ? .resetRenderer : .resetDecoder
            decoded = false
            return retry
        case 2 where !decoded && canChangeCodec && !requestedH264:
            requestedH264 = true
            return .requestH264
        case 2: return decoded ? .resetRenderer : .resetDecoder
        default: return .stalled
        }
    }
}

/// Only admit media for the currently established viewer. Cap compressed
/// bytes and outstanding decode jobs before adding work to the serial queue.
final class ViewerMediaInput {
    enum Access { case stopped, viewOnly, authenticated }
    enum Admission: Equatable { case rejected, overloaded, accepted(UInt64) }
    private let lock = NSLock()
    private var access: Access = .stopped
    private var endpoint: NWEndpoint?
    private var generation: UInt64 = 0
    private var count = 0
    private var bytes = 0

    func reset(_ access: Access = .stopped, endpoint: NWEndpoint? = nil) {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        self.access = access
        self.endpoint = endpoint
    }

    func admit(from endpoint: NWEndpoint, authenticated: Bool, size: Int) -> Admission {
        lock.lock(); defer { lock.unlock() }
        guard self.endpoint == endpoint, access != .stopped,
              (access == .authenticated) == authenticated, size > 0 else { return .rejected }
        guard count < 16, size <= 32 * 1024 * 1024 - bytes else { return .overloaded }
        count += 1
        bytes += size
        return .accepted(generation)
    }

    func finish(size: Int) {
        lock.lock(); defer { lock.unlock() }
        count -= 1
        bytes -= size
    }

    func isCurrent(_ epoch: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return epoch == generation && access != .stopped
    }
}

/// A refinement can only update the one unmodified full picture from which it
/// was sampled. A newer tile, a gap or a failed decode revokes that permission.
/// Supports up to `maxRefinementWaves` progressive waves per settled picture
/// while rejecting duplicate wave indices (including duplicate wave 0).
struct ViewerCanvas {
    static let maxRefinementWaves = 8

    private(set) var decodedSequence: UInt32?
    private var refinementBase: UInt32?
    private var acceptedWaves: UInt8 = 0

    mutating func decoded(_ sequence: UInt32) {
        decodedSequence = sequence
        refinementBase = sequence
        acceptedWaves = 0
    }

    mutating func changed() {
        refinementBase = nil
        acceptedWaves = 0
    }

    func canAcceptRefinement(for sequence: UInt32) -> Bool {
        sequence == refinementBase
    }

    mutating func acceptRefinement(for sequence: UInt32, wave: UInt8 = 0) -> Bool {
        guard sequence == refinementBase, Int(wave) < Self.maxRefinementWaves else { return false }
        let bit: UInt8 = 1 << wave
        guard acceptedWaves & bit == 0 else { return false }
        acceptedWaves |= bit
        return true
    }
}

/// Collected only when connection details are enabled. Keep intervals bounded
/// even if the main run loop stalls. Exclude long periods on static desktops.
struct ViewerTimings {
    private var decode: [Double] = []
    private var intervals: [Double] = []
    private var lastDisplay: Double?

    mutating func decoded(in seconds: Double) {
        if decode.count < 512, seconds.isFinite, seconds >= 0 { decode.append(seconds * 1_000) }
    }

    mutating func displayed(at time: Double) {
        guard time.isFinite, time > 0, time > (lastDisplay ?? 0) else { return }
        if let lastDisplay, time - lastDisplay <= 0.25, intervals.count < 512 {
            intervals.append((time - lastDisplay) * 1_000)
        }
        lastDisplay = time
    }

    mutating func take() -> (decode: Double?, display: Double?) {
        func p95(_ values: [Double]) -> Double? {
            guard !values.isEmpty else { return nil }
            return values.sorted()[Int(ceil(Double(values.count) * 0.95)) - 1]
        }
        defer { decode.removeAll(keepingCapacity: true); intervals.removeAll(keepingCapacity: true) }
        return (p95(decode), p95(intervals))
    }
}

/// Only a recent authenticated pong matching a picture already on screen
/// can extend its lifetime. A normal heartbeat only proves network reachability.
struct ViewerPictureRefresh {
    enum Action { case wait, request, timeout }
    var displayedSequence: UInt32?
    private var confirmedAt: Date?
    private var requestedAt: Date?

    mutating func confirmIdle(_ pong: LocalCastPacket, at now: Date, live: Bool) {
        let sent = Date(timeIntervalSince1970: pong.timestamp)
        guard live, (0..<2).contains(now.timeIntervalSince(sent)),
              IdlePicture.confirms(pong.payload, sequence: displayedSequence) else { return }
        confirmedAt = sent
        requestedAt = nil
    }

    mutating func check(at now: Date, mediaAge: TimeInterval, live: Bool) -> Action {
        let idleAge = confirmedAt.map { now.timeIntervalSince($0) } ?? .infinity
        let elapsed = live && idleAge >= 0 ? min(mediaAge, idleAge) : mediaAge
        guard elapsed >= 5, now.timeIntervalSince(requestedAt ?? .distantPast) >= 3 else { return .wait }
        let alreadyRequested = requestedAt != nil
        requestedAt = now
        return live && alreadyRequested && elapsed >= 10 ? .timeout : .request
    }
}
