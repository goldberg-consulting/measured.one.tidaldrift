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

    func testSystemAndUserStopsDuringWakeRemainPausedAfterLateSuccess() {
        var codes: [SCStreamError.Code] = [.userStopped, .userDeclined]
        if #available(macOS 15, *) { codes.append(.systemStoppedStream) }
        for code in codes {
            var policy = CaptureFailurePolicy()
            policy.record(LocalCastError.noDisplayAvailable, at: 0)
            policy.record(NSError(domain: SCStreamError.errorDomain, code: code.rawValue), at: 1)
            XCTAssertTrue(policy.isPaused)
            policy.displayBecameAvailable()
            XCTAssertFalse(policy.canStart(at: 90))
        }
    }
}
