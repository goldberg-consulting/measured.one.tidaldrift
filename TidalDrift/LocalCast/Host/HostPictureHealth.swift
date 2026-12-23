import CoreMedia
import Foundation
import ScreenCaptureKit

/// An authenticated viewer can ask for a clean picture even when ScreenCaptureKit
/// has stopped providing surfaces. Repeated requests must not extend the deadline.
/// No callbacks or capture transitions run while this lock is held.
final class HostPictureHealth {
    private let lock = NSLock()
    private var serial: UInt64 = 0
    private var ready = false
    private var hasSync = false
    private var requestTime: TimeInterval?
    private var scheduled = false
    private var idleAt: TimeInterval?
    private var changedPTS: CMTime?
    private var sequence: UInt32?
    private var lastSurface: TimeInterval?
    private var lastOutput: TimeInterval?

    func reset() {
        lock.withLock {
            serial &+= 1
            ready = false
            hasSync = false
            requestTime = nil
            scheduled = false
            idleAt = nil
            changedPTS = nil
            sequence = nil
            lastSurface = nil
            lastOutput = nil
        }
    }

    func started(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            ready = true
            // The first picture can arrive before startCapture returns.
            if !hasSync && requestTime == nil { requestTime = now }
        }
    }

    func request(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            guard ready, requestTime == nil else { return }
            requestTime = now
            serial &+= 1
        }
    }

    func sample(status: SCFrameStatus?, pts: CMTime, hasSurface: Bool,
                at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            // Blank, suspended, stopped and missing metadata never prove that
            // the last displayed picture is still valid.
            idleAt = status == .idle ? now : nil
            if hasSurface { lastSurface = now }
            if status != .idle { changedPTS = pts }
        }
    }

    func submitted(_ sequence: UInt32, keyFrame: Bool, pts: CMTime?,
                   at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            self.sequence = sequence
            lastOutput = now
            // A tile is sent inline on the capture queue. A video callback
            // may be older than the latest changed surface.
            if pts == nil || pts == changedPTS { changedPTS = nil }
            if keyFrame {
                hasSync = true
                requestTime = nil
                scheduled = false
                serial &+= 1
            }
        }
    }

    func idleSequence(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UInt32? {
        lock.withLock {
            guard ready, requestTime == nil, changedPTS == nil, let idleAt,
                  now >= idleAt, now - idleAt < 2 else { return nil }
            return sequence
        }
    }

    func overdue(at now: TimeInterval) -> UInt64? {
        lock.withLock {
            guard ready, !scheduled, let requestTime, now - requestTime >= 2 else { return nil }
            scheduled = true
            return serial
        }
    }

    func stillOverdue(_ token: UInt64) -> Bool {
        lock.withLock { ready && scheduled && serial == token && requestTime != nil }
    }

    // A desktop that stops emitting samples after a valid picture may simply
    // be static. Count a failed restart if its first picture never arrives.
    var silentAfterPicture: Bool {
        lock.withLock {
            guard let requestTime, hasSync, changedPTS == nil else { return false }
            return (lastSurface ?? -.infinity) < requestTime && (lastOutput ?? -.infinity) < requestTime
        }
    }

    func reason() -> String {
        lock.withLock {
            guard let requestTime else { return "Refresh completed" }
            if let lastOutput, lastOutput >= requestTime { return "No sync picture after refresh request" }
            if let lastSurface, lastSurface >= requestTime { return "No video output from captured surfaces" }
            return "No capture surface after refresh request"
        }
    }
}

extension HostSession {
    /// Runs on the receive timer, independent of the screen and encoder callbacks.
    @discardableResult
    func checkPictureRefresh(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Task<Void, Never>? {
        guard isRunning, hasActiveClient, access == .authenticated,
              let stream = captureManager.currentOutputStream,
              let token = pictureHealth.overdue(at: now) else { return nil }
        let error = LocalCastError.connectionFailed(pictureHealth.reason())
        return recoverCapture(after: error, from: stream, unansweredRefresh: token)
    }
}
