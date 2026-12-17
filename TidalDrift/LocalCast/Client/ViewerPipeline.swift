import Foundation
import Network

/// A static desktop needs no redraw. Start the clock only when there is
/// media waiting for a picture, including before the first frame.
struct PictureWatchdog {
    enum Action: Equatable {
        case redraw, keyframe, resetDecoder, resetRenderer, requestH264, stalled
    }

    private var pendingSince: TimeInterval?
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
