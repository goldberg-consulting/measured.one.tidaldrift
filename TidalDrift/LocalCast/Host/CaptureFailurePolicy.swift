import Foundation
import ScreenCaptureKit

/// Failure state for one viewer. Starting a stream successfully does not
/// clear recent failures: WindowServer may immediately stop the new stream.
struct CaptureFailurePolicy {
    enum PauseReason: Equatable {
        case userStop
        case failureBudget
        case displayUnavailable
    }

    private(set) var pauseReason: PauseReason?
    var isPaused: Bool { pauseReason != nil }
    /// Set when macOS stops capture for a recoverable system event (lid close,
    /// display sleep, `SCStreamError.Code.systemStoppedStream`). Unlike a user
    /// stop (`isPaused`), this does not terminate the viewer's session and
    /// clears automatically once a display wakes.
    private(set) var isSystemInterrupted = false
    private var recentFailures: [TimeInterval] = []
    private var retryAfter: TimeInterval = 0

    // The network can wake before the framebuffer. Allow a second remote
    // activity declaration at 30s, within the viewer's 60s connection window.
    private var displayDeadline: TimeInterval?
    private var displayRetryAfter: TimeInterval = 0
    private var displayDelay: TimeInterval = 1

    func canStart(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        !isPaused && !isSystemInterrupted && now >= retryAfter && now >= displayRetryAfter
    }

    /// A successful start ends only the display wait. Keep real failures
    /// and any explicit user stop recorded while startup was in flight.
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

    /// Explicit user-initiated stop or permission denial. Permanent for the
    /// current viewer until they disconnect and reconnect.
    static func isStopRequest(_ error: Error) -> Bool {
        let failure = error as NSError
        guard failure.domain == SCStreamError.errorDomain else { return false }
        return [SCStreamError.Code.userStopped, .userDeclined].contains { $0.rawValue == failure.code }
    }

    /// Recoverable WindowServer / display-sleep interruption (macOS 15+
    /// `systemStoppedStream`). Should suspend capture without latching a
    /// permanent user-stop pause.
    static func isSystemInterruption(_ error: Error) -> Bool {
        let failure = error as NSError
        guard failure.domain == SCStreamError.errorDomain else { return false }
        if #available(macOS 15, *), failure.code == SCStreamError.Code.systemStoppedStream.rawValue {
            return true
        }
        return false
    }

    /// Proactively suspend capture when displays go to sleep so lid-close
    /// transitions do not consume the transient failure budget.
    mutating func recordDisplaySleep() {
        guard !isPaused else { return }
        isSystemInterrupted = true
    }

    /// Clear a recoverable display-sleep interruption or `noDisplayAvailable`
    /// wait when a usable display wakes. Never overrides an explicit user stop
    /// or exhausted failure budget.
    @discardableResult
    mutating func resumeFromSystemInterruption() -> Bool {
        switch pauseReason {
        case .userStop, .failureBudget:
            return false
        case .displayUnavailable:
            pauseReason = nil
            isSystemInterrupted = false
            displayBecameAvailable()
            retryAfter = 0
            return true
        case nil:
            guard isSystemInterrupted else { return false }
            isSystemInterrupted = false
            displayBecameAvailable()
            retryAfter = 0
            return true
        }
    }

    mutating func record(_ error: Error, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !isPaused else { return }
        if Self.isStopRequest(error) {
            pauseReason = .userStop
            isSystemInterrupted = false
            return
        }
        if Self.isSystemInterruption(error) {
            isSystemInterrupted = true
            return
        }
        if let failure = error as? LocalCastError, case .noDisplayAvailable = failure {
            let deadline = displayDeadline ?? (now + 45)
            displayDeadline = deadline
            // Allow one last probe at the deadline. A failed probe pauses
            // this viewer until a display wakes or the viewer disconnects.
            if now >= deadline {
                pauseReason = .displayUnavailable
            } else {
                displayRetryAfter = min(now + displayDelay, deadline)
                displayDelay = min(displayDelay * 2, 4)
            }
            return
        }
        recentFailures.removeAll { now - $0 >= 60 }
        recentFailures.append(now)
        if recentFailures.count >= 5 {
            pauseReason = .failureBudget
        }
        retryAfter = now + 0.8
    }
}
