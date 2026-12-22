import XCTest
import MetalKit
@testable import TidalDrift

final class MetalPresentationTests: XCTestCase {
    func testPresentationNeedsSuccessfulCommandAndActualDisplayInEitherOrder() {
        let gpuFirst = MetalPresentation.Receipt()
        XCTAssertFalse(gpuFirst.record(.completed))
        XCTAssertTrue(gpuFirst.record(.presented(at: 1)))

        let displayFirst = MetalPresentation.Receipt()
        XCTAssertFalse(displayFirst.record(.presented(at: 1)))
        XCTAssertTrue(displayFirst.record(.completed))
    }

    func testSkippedDrawableDoesNotConfirmAnImage() {
        for skipped in [0, -1, Double.nan, Double.infinity] {
            let receipt = MetalPresentation.Receipt()
            XCTAssertFalse(receipt.record(.presented(at: skipped)))
            XCTAssertFalse(receipt.record(.completed))
        }
    }

    func testResizeRedrawAndOutOfOrderCallbacksDoNotInflateFrameRate() {
        var progress = MetalPresentation()
        progress.pictureChanged()
        let first = progress.current
        progress.pictureChanged()
        let next = progress.current
        XCTAssertTrue(progress.confirm(next))
        XCTAssertFalse(progress.confirm(first))
        XCTAssertFalse(progress.confirm(next))
        progress.invalidateCallbacks()
        XCTAssertFalse(progress.confirm(progress.current), "An already displayed image does not advance the stream when restored.")
    }

    func testCallbacksFromBeforePauseAreDiscardedButStaticRetryCanSucceed() {
        var progress = MetalPresentation()
        progress.pictureChanged()
        let stale = progress.current
        progress.invalidateCallbacks()
        XCTAssertFalse(progress.confirm(stale))
        XCTAssertTrue(progress.confirm(progress.current))
        progress.pictureChanged()
        XCTAssertTrue(progress.confirm(progress.current))
    }

    func testCanvasPatchQueueRetainsOrderAndBoundsCount() {
        var batch = PendingCanvasTiles()
        for position in 0..<64 {
            batch.append(.init(x: position, y: 0, width: 1, height: 1, bgra: Data(count: 4)))
        }
        XCTAssertEqual(batch.tiles.map(\.x), Array(0..<64))
        XCTAssertFalse(batch.needsFullPicture)
        batch.append(.init(x: 64, y: 0, width: 1, height: 1, bgra: Data(count: 4)))
        XCTAssertTrue(batch.needsFullPicture)
        XCTAssertTrue(batch.tiles.isEmpty, "An incomplete set of patches cannot restore a correct picture.")
    }

    func testCanvasPatchQueueBoundsMemoryIndependentOfPatchCount() {
        var batch = PendingCanvasTiles()
        let tile = TileCodec.Tile(x: 0, y: 0, width: 1024, height: 1024, bgra: Data(count: 4 * 1024 * 1024))
        for _ in 0..<8 { batch.append(tile) }
        XCTAssertEqual(batch.tiles.count, 8)
        batch.append(tile)
        XCTAssertTrue(batch.needsFullPicture)
        XCTAssertTrue(batch.tiles.isEmpty)
    }

    @MainActor
    func testAVisibilityChangeCannotRestartADisconnectedRenderer() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            if ProcessInfo.processInfo.environment["LOCALCAST_REQUIRE_HARDWARE_TESTS"] == "1" {
                return XCTFail("Release hardware must provide a Metal device.")
            }
            throw XCTSkip("No Metal device available.")
        }
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: device)
        defer { view.isPaused = true }
        let renderer = try XCTUnwrap(MetalRenderer(mtkView: view))
        renderer.setPaused(true, reason: .notVisible)
        renderer.rebuildPresentation()
        XCTAssertTrue(view.isPaused, "Recovery cannot override a hidden window.")
        renderer.setPaused(true, reason: .disconnected)
        renderer.setPaused(false, reason: .notVisible)
        XCTAssertTrue(renderer.isPresentationPaused)
        XCTAssertTrue(view.isPaused)
        renderer.setPaused(false, reason: .disconnected)
        XCTAssertFalse(renderer.isPresentationPaused)
        XCTAssertFalse(view.isPaused)
    }
}

final class VideoPlaybackClockTests: XCTestCase {
    func testBalanced120HzHasNoStandingQueueAfterStartupOrIdle() {
        var clock = VideoPlaybackClock()
        var queued = 0
        for start in [1.0, 5.0] {
            for frame in 0..<120 {
                let now = start + Double(frame) / 120
                clock.arrived(at: now)
                queued += 1
                let count = clock.consume(at: now, queued: queued, mode: .balanced, newest: false,
                                          first: start == 1 && frame == 0)
                XCTAssertEqual(count, 1)
                queued -= count
            }
            XCTAssertEqual(queued, 0)
        }
    }

    func testBalancedRecoversFromSlowDisplayWithoutSkippingDecode() {
        var clock = VideoPlaybackClock()
        for frame in 0..<6 { clock.arrived(at: 1 + Double(frame) / 120) }
        // Six pictures decoded during a display stall. Show the fifth and
        // retain just one, instead of staying five pictures behind.
        XCTAssertEqual(clock.consume(at: 1.05, queued: 6, mode: .balanced, newest: false, first: false), 5)
        XCTAssertEqual(clock.consume(at: 1.06, queued: 1, mode: .balanced, newest: false, first: false), 1)
        XCTAssertEqual(clock.consume(at: 1.07, queued: 0, mode: .balanced, newest: false, first: false), 0)
    }

    func testRestoringASmoothWindowReleasesItsOnlyRetainedPicture() {
        var clock = VideoPlaybackClock()
        XCTAssertEqual(clock.consume(at: 5, queued: 1, mode: .smooth, newest: false, first: false), 1)
    }

    func testSmoothPreservesCadenceAndCanvasAlwaysUsesNewest() {
        var clock = VideoPlaybackClock()
        clock.arrived(at: 1.0)
        XCTAssertEqual(clock.consume(at: 1, queued: 1, mode: .smooth, newest: false, first: true), 1)
        clock.arrived(at: 1 + 1.0 / 60)
        XCTAssertEqual(clock.consume(at: 1.017, queued: 5, mode: .smooth, newest: false, first: false), 1)
        XCTAssertEqual(clock.consume(at: 1.025, queued: 4, mode: .smooth, newest: false, first: false), 0)
        XCTAssertEqual(clock.consume(at: 1.026, queued: 4, mode: .smooth, newest: true, first: false), 4)
        XCTAssertEqual(clock.consume(at: 1.027, queued: 2, mode: .low, newest: false, first: false), 2)
    }
}
