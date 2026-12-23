import XCTest
@testable import TidalDrift

final class VideoOutputRecoveryTests: XCTestCase {
    func testSkippedInputKeepsValidDeltasAndRetriesOnce() {
        var recovery = VideoOutputRecovery()
        _ = recovery.failed(.dropped, at: 1)
        XCTAssertTrue(recovery.accept(sync: false))
        XCTAssertTrue(recovery.shouldForce(periodic: false, at: 1.01))
        XCTAssertFalse(recovery.shouldForce(periodic: false, at: 1.5))
        XCTAssertFalse(recovery.pending)
    }

    func testMissingCodedPictureWaitsForValidatedSyncEvenAcrossDrops() {
        for reason in [VideoOutputRecovery.Failure.encodeError, .missingSample, .unsupportedCodec, .invalidPacket] {
            var recovery = VideoOutputRecovery()
            _ = recovery.failed(reason, at: 1)
            XCTAssertTrue(recovery.shouldForce(periodic: false, at: 1))
            XCTAssertFalse(recovery.accept(sync: false))
            _ = recovery.failed(.dropped, at: 1.01)
            XCTAssertFalse(recovery.accept(sync: false))
            XCTAssertFalse(recovery.shouldForce(periodic: false, at: 1.02))
            XCTAssertTrue(recovery.shouldForce(periodic: false, at: 1.25))
            // Submission succeeded but yielded another delta. No additional
            // failure or viewer request should be necessary to retry.
            XCTAssertFalse(recovery.accept(sync: false))
            XCTAssertTrue(recovery.shouldForce(periodic: false, at: 1.5))
            XCTAssertTrue(recovery.accept(sync: true))
            XCTAssertFalse(recovery.pending)
            XCTAssertTrue(recovery.accept(sync: false))
        }
    }

    func testRepeatedRegionRequestsCannotForceEveryFrameDuringRecovery() {
        var recovery = VideoOutputRecovery(awaitingSync: true)
        var forced = [Int]()
        for frame in 0..<120 {
            let now = Double(frame) / 120
            recovery.request()
            if recovery.shouldForce(periodic: true, at: now) { forced.append(frame) }
            _ = recovery.failed(.dropped, at: now)
            XCTAssertFalse(recovery.accept(sync: false))
        }
        XCTAssertEqual(forced, [0, 30, 60, 90])
        XCTAssertTrue(recovery.accept(sync: true))
        XCTAssertFalse(recovery.pending)
        recovery.request()
        XCTAssertTrue(recovery.shouldForce(periodic: false, at: 1))
        XCTAssertFalse(recovery.shouldForce(periodic: false, at: 1.01))
    }

    func testWarningsAggregateRejectedOutputAndWithheldDeltas() throws {
        var recovery = VideoOutputRecovery()
        XCTAssertEqual(recovery.failed(.invalidPacket, at: 1)?.rejected, 1)
        XCTAssertFalse(recovery.accept(sync: false))
        XCTAssertNil(recovery.failed(.dropped, at: 1.5))
        XCTAssertFalse(recovery.accept(sync: false))
        let report = try XCTUnwrap(recovery.failed(.encodeError, at: 6))
        XCTAssertEqual(report.rejected, 3)
        XCTAssertEqual(report.withheld, 2)
    }
}
