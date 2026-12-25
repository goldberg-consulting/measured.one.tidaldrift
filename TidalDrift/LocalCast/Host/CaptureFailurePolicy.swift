import Foundation
import ScreenCaptureKit

/// Failure state for one viewer. Starting a stream successfully does not
/// clear recent failures: WindowServer may immediately stop the new stream.
struct CaptureFailurePolicy {
    private(set) var isPaused = false
    private var recentFailures: [TimeInterval] = []
    private var retryAfter: TimeInterval = 0

    // The network can wake before the framebuffer. Allow a second remote
    // activity declaration at 30s, within the viewer's 60s connection window.
    private var displayDeadline: TimeInterval?
    private var displayRetryAfter: TimeInterval = 0
    private var displayDelay: TimeInterval = 1

    func canStart(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        !isPaused && now >= retryAfter && now >= displayRetryAfter
    }

    /// A successful start ends only the display wait. Keep real failures
    /// and any user or system stop recorded while startup was in flight.
    mutating func displayBecameAvailable() {
        displayDeadline = nil
        displayRetryAfter = 0
        displayDelay = 1
    }

    /// An automatic settings rollback restores the last working configuration
    /// immediately rather than waiting behind the normal failure backoff.
    mutating func allowImmediateRollbackRetry() {
        retryAfter = 0
    }

    static func isStopRequest(_ error: Error) -> Bool {
        let failure = error as NSError
        guard failure.domain == SCStreamError.errorDomain else { return false }
        if [SCStreamError.Code.userStopped, .userDeclined].contains(where: { $0.rawValue == failure.code }) { return true }
        if #available(macOS 15, *), failure.code == SCStreamError.Code.systemStoppedStream.rawValue { return true }
        return false
    }

    mutating func record(_ error: Error, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !isPaused else { return }
        if Self.isStopRequest(error) {
            isPaused = true
            return
        }
        if let failure = error as? LocalCastError, case .noDisplayAvailable = failure {
            let deadline = displayDeadline ?? (now + 45)
            displayDeadline = deadline
            // Allow one last probe at the deadline. A failed probe pauses
            // this viewer even if its heartbeats continue indefinitely.
            if now >= deadline {
                isPaused = true
            } else {
                displayRetryAfter = min(now + displayDelay, deadline)
                displayDelay = min(displayDelay * 2, 4)
            }
            return
        }
        recentFailures.removeAll { now - $0 >= 60 }
        recentFailures.append(now)
        isPaused = recentFailures.count >= 5
        retryAfter = now + 0.8
    }
}
