import ScreenCaptureKit
import XCTest
@testable import TidalDrift

final class DisplayWakePolicyTests: XCTestCase {
    func testSleepingDisplaySurvivesInitialFailuresAndActivityRefresh() {
        var policy = CaptureFailurePolicy()
        let probes: [(TimeInterval, TimeInterval)] = [
            (0, 1), (1, 2), (3, 4), (7, 4), (11, 4), (15, 4), (19, 4),
            (23, 4), (27, 4), (31, 4), (35, 4), (39, 4), (43, 2)
        ]
        for (time, delay) in probes {
            XCTAssertTrue(policy.canStart(at: time))
            policy.record(LocalCastError.noDisplayAvailable, at: time)
            XCTAssertFalse(policy.isPaused)
            XCTAssertFalse(policy.canStart(at: time + delay - 0.01))
            XCTAssertTrue(policy.canStart(at: time + delay))
        }
        policy.record(LocalCastError.noDisplayAvailable, at: 45)
        XCTAssertTrue(policy.isPaused)
        XCTAssertFalse(policy.canStart(at: 100))
    }

    func testSuccessfulCaptureGivesNextWakeItsOwnDeadline() {
        var policy = CaptureFailurePolicy()
        policy.record(LocalCastError.noDisplayAvailable, at: 100)
        policy.record(LocalCastError.noDisplayAvailable, at: 101)
        policy.displayBecameAvailable()
        policy.record(LocalCastError.noDisplayAvailable, at: 150)
        XCTAssertFalse(policy.isPaused)
        XCTAssertTrue(policy.canStart(at: 151))
    }

    func testMissingDisplayNeitherConsumesNorResetsRealFailureBudget() {
        var policy = CaptureFailurePolicy()
        for time in [1.0, 3, 5, 7] {
            policy.record(LocalCastError.encoderInitializationFailed, at: time)
        }
        policy.record(LocalCastError.noDisplayAvailable, at: 10)
        XCTAssertFalse(policy.isPaused)
        policy.displayBecameAvailable()
        policy.record(LocalCastError.encoderInitializationFailed, at: 15)
        XCTAssertTrue(policy.isPaused)
    }

    func testUserStopsDuringWakeRemainPausedAfterLateSuccessAndDisplayWake() {
        for code in [SCStreamError.Code.userStopped, .userDeclined] {
            var policy = CaptureFailurePolicy()
            policy.record(LocalCastError.noDisplayAvailable, at: 0)
            policy.record(NSError(domain: SCStreamError.errorDomain, code: code.rawValue), at: 1)
            XCTAssertTrue(policy.isPaused)
            XCTAssertEqual(policy.pauseReason, .userStop)
            policy.displayBecameAvailable()
            XCTAssertFalse(policy.resumeFromSystemInterruption())
            XCTAssertTrue(policy.isPaused)
            XCTAssertFalse(policy.canStart(at: 90))
        }
    }

    func testSystemStoppedStreamAndDisplayTimeoutRecoverOnDisplayWake() throws {
        var displayTimeout = CaptureFailurePolicy()
        displayTimeout.record(LocalCastError.noDisplayAvailable, at: 0)
        displayTimeout.record(LocalCastError.noDisplayAvailable, at: 45)
        XCTAssertTrue(displayTimeout.isPaused)
        XCTAssertEqual(displayTimeout.pauseReason, .displayUnavailable)
        XCTAssertTrue(displayTimeout.resumeFromSystemInterruption())
        XCTAssertFalse(displayTimeout.isPaused)
        XCTAssertTrue(displayTimeout.canStart(at: 46))

        var budgetPolicy = CaptureFailurePolicy()
        for t in [1.0, 2, 3, 4, 5] {
            budgetPolicy.record(LocalCastError.encoderInitializationFailed, at: t)
        }
        XCTAssertEqual(budgetPolicy.pauseReason, .failureBudget)
        XCTAssertFalse(budgetPolicy.resumeFromSystemInterruption(),
                       "Display wake must never override an exhausted real failure budget")
        XCTAssertTrue(budgetPolicy.isPaused)

        if #available(macOS 15, *) {
            var policy = CaptureFailurePolicy()
            let err = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.systemStoppedStream.rawValue)
            XCTAssertFalse(CaptureFailurePolicy.isStopRequest(err))
            XCTAssertTrue(CaptureFailurePolicy.isSystemInterruption(err))
            for t in [1.0, 2, 3, 4, 5, 6] {
                policy.record(err, at: t)
            }
            XCTAssertFalse(policy.isPaused)
            XCTAssertTrue(policy.isSystemInterrupted)
            XCTAssertFalse(policy.canStart(at: 100))
            XCTAssertTrue(policy.resumeFromSystemInterruption())
            XCTAssertFalse(policy.isSystemInterrupted)
            XCTAssertTrue(policy.canStart(at: 100))
        }
    }
}
