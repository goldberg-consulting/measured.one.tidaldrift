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
