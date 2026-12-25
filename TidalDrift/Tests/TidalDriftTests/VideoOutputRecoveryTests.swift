import XCTest
import VideoToolbox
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

    func testFatalVideoToolboxErrorClassificationAndAsyncRebuildFallback() {
        XCTAssertTrue(VideoEncoder.isFatalSessionError(kVTInvalidSessionErr))
        XCTAssertTrue(VideoEncoder.isFatalSessionError(kVTVideoEncoderMalfunctionErr))
        XCTAssertTrue(VideoEncoder.isFatalSessionError(kVTVideoEncoderNotAvailableNowErr))
        XCTAssertFalse(VideoEncoder.isFatalSessionError(noErr))
        XCTAssertFalse(VideoEncoder.isFatalSessionError(kVTParameterErr))

        final class FailingRebuildEncoder: VideoEncoder {
            var failSetup = false
            var setupCalls = 0

            override func setup(
                width: Int, height: Int, codec: LocalCastConfiguration.Codec,
                bitrateMbps: Int, fps: Int, quality: Float = 0.8,
                allowDimensionFallback: Bool = true,
                colorProfile: VideoColorProfile,
                colorSpaceMode: LocalCastConfiguration.ColorSpaceMode = .srgb
            ) -> Bool {
                setupCalls += 1
                if failSetup { return false }
                return super.setup(
                    width: width, height: height, codec: codec,
                    bitrateMbps: bitrateMbps, fps: fps, quality: quality,
                    allowDimensionFallback: allowDimensionFallback,
                    colorProfile: colorProfile, colorSpaceMode: colorSpaceMode
                )
            }
        }

        let encoder = FailingRebuildEncoder()
        guard encoder.setup(width: 640, height: 360, codec: .h264, bitrateMbps: 10, fps: 30) else {
            return
        }
        defer { encoder.invalidate() }

        // Successful in-place rebuild on async fatal error does not trigger capture failure fallback.
        let initialSetups = encoder.setupCalls
        var fallbackStatuses: [OSStatus] = []
        let rebuildDone = expectation(description: "async rebuild")
        rebuildDone.isInverted = true
        encoder.onFatalSessionError = { status in
            fallbackStatuses.append(status)
            rebuildDone.fulfill()
        }
        encoder.handleAsyncCompressionStatus(kVTInvalidSessionErr)
        wait(for: [rebuildDone], timeout: 0.4)
        XCTAssertGreaterThan(encoder.setupCalls, initialSetups, "Fatal async error should rebuild VTCompressionSession")
        XCTAssertTrue(fallbackStatuses.isEmpty)

        // When rebuild fails (e.g. GPU unavailable), onFatalSessionError notifies HostSession.
        encoder.failSetup = true
        let fallbackExpectation = expectation(description: "fatal error fallback notified")
        encoder.onFatalSessionError = { status in
            fallbackStatuses.append(status)
            fallbackExpectation.fulfill()
        }
        encoder.handleAsyncCompressionStatus(kVTVideoEncoderMalfunctionErr)
        wait(for: [fallbackExpectation], timeout: 2.0)
        XCTAssertEqual(fallbackStatuses, [kVTVideoEncoderMalfunctionErr])
    }
}
