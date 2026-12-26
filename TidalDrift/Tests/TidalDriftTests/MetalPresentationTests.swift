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

    func testReceiptAndConfirmationRecordPresentationTimingError() {
        let receipt = MetalPresentation.Receipt(targetPresentationTime: 10.008)
        XCTAssertNil(receipt.presentationTimingError)
        XCTAssertFalse(receipt.record(.completed))
        XCTAssertTrue(receipt.record(.presented(at: 10.0085)))
        XCTAssertEqual(receipt.presentationTimingError ?? -1, 0.0005, accuracy: 1e-6)

        var progress = MetalPresentation()
        progress.pictureChanged(sequence: 7)
        XCTAssertTrue(progress.confirm(
            progress.current,
            targetPresentationTime: receipt.targetPresentationTime,
            presentedTime: receipt.presentedTime
        ))
        XCTAssertEqual(progress.displayedSequence, 7)
        XCTAssertEqual(progress.lastTargetPresentationTime ?? -1, 10.008, accuracy: 1e-9)
        XCTAssertEqual(progress.lastPresentationTimingError ?? -1, 0.0005, accuracy: 1e-6)

        // Invalid target timestamps are ignored without corrupting the last valid reading.
        let invalidTarget = MetalPresentation.Receipt(targetPresentationTime: .nan)
        XCTAssertNil(invalidTarget.targetPresentationTime)
        XCTAssertFalse(invalidTarget.record(.completed))
        XCTAssertTrue(invalidTarget.record(.presented(at: 10.016)))
        XCTAssertNil(invalidTarget.presentationTimingError)
    }

    func testDisplayRefreshCapabilitiesGateImmediatePresentToHighRefreshOrVRR() {
        let fixed60 = DisplayRefreshCapabilities(
            maximumFramesPerSecond: 60,
            minimumRefreshInterval: 1.0 / 60.0,
            maximumRefreshInterval: 1.0 / 60.0
        )
        XCTAssertFalse(fixed60.isVariableRefreshRate)
        XCTAssertFalse(fixed60.supportsImmediatePresent)
        XCTAssertTrue(fixed60.displaySyncEnabled(immediatePresentRequested: false))
        XCTAssertTrue(fixed60.displaySyncEnabled(immediatePresentRequested: true))

        let fixed75 = DisplayRefreshCapabilities(
            maximumFramesPerSecond: 75,
            minimumRefreshInterval: 1.0 / 75.0,
            maximumRefreshInterval: 1.0 / 75.0
        )
        XCTAssertFalse(fixed75.supportsImmediatePresent)
        XCTAssertTrue(fixed75.displaySyncEnabled(immediatePresentRequested: true))

        let fixed120 = DisplayRefreshCapabilities(
            maximumFramesPerSecond: 120,
            minimumRefreshInterval: 1.0 / 120.0,
            maximumRefreshInterval: 1.0 / 120.0
        )
        XCTAssertFalse(fixed120.isVariableRefreshRate)
        XCTAssertTrue(fixed120.supportsImmediatePresent)
        XCTAssertTrue(fixed120.displaySyncEnabled(immediatePresentRequested: false))
        XCTAssertFalse(fixed120.displaySyncEnabled(immediatePresentRequested: true))

        let proMotion120 = DisplayRefreshCapabilities(
            maximumFramesPerSecond: 120,
            minimumRefreshInterval: 1.0 / 120.0,
            maximumRefreshInterval: 1.0 / 24.0
        )
        XCTAssertTrue(proMotion120.isVariableRefreshRate)
        XCTAssertTrue(proMotion120.supportsImmediatePresent)
        XCTAssertTrue(proMotion120.displaySyncEnabled(immediatePresentRequested: false))
        XCTAssertFalse(proMotion120.displaySyncEnabled(immediatePresentRequested: true))

        let vrr90 = DisplayRefreshCapabilities(
            maximumFramesPerSecond: 90,
            minimumRefreshInterval: 1.0 / 90.0,
            maximumRefreshInterval: 1.0 / 48.0
        )
        XCTAssertTrue(vrr90.isVariableRefreshRate)
        XCTAssertTrue(vrr90.supportsImmediatePresent)
        XCTAssertFalse(vrr90.displaySyncEnabled(immediatePresentRequested: true))
    }

    @MainActor
    func testRendererFastLANAutoSelectsLowAndRespectsExplicitChoice() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available.")
        }
        let metalView = LocalCastMetalView(
            frame: NSRect(x: 0, y: 0, width: 320, height: 240),
            device: device,
            pixelFormat: .bgr10a2Unorm
        )
        let renderer = try XCTUnwrap(MetalRenderer(metalView: metalView))
        defer { renderer.setPaused(true, reason: .disconnected) }

        renderer.setExplicitLatencyMode(nil)
        XCTAssertEqual(renderer.latencyMode, .balanced)

        renderer.setFastLANActive(true)
        XCTAssertTrue(renderer.isFastLANActive)
        XCTAssertEqual(renderer.latencyMode, .low)

        renderer.setFastLANActive(false)
        XCTAssertFalse(renderer.isFastLANActive)
        XCTAssertEqual(renderer.latencyMode, .balanced)

        // Explicit user choice is preserved when Fast LAN promotes.
        renderer.setExplicitLatencyMode(.balanced)
        renderer.setFastLANActive(true)
        XCTAssertEqual(renderer.latencyMode, .balanced)

        // Clearing the explicit override returns immediately to Fast LAN auto-.low.
        renderer.setExplicitLatencyMode(nil)
        XCTAssertEqual(renderer.latencyMode, .low)

        // Direct setter records an explicit override.
        renderer.latencyMode = .smooth
        renderer.setFastLANActive(false)
        renderer.setFastLANActive(true)
        XCTAssertEqual(renderer.latencyMode, .smooth)
    }

    @MainActor
    func testRendererImmediatePresentGatesDisplaySyncEnabledByDisplayCapabilities() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available.")
        }
        let metalView = LocalCastMetalView(
            frame: NSRect(x: 0, y: 0, width: 320, height: 240),
            device: device,
            pixelFormat: .bgr10a2Unorm
        )
        let renderer = try XCTUnwrap(MetalRenderer(metalView: metalView))
        defer { renderer.setPaused(true, reason: .disconnected) }

        let fixed60 = DisplayRefreshCapabilities(
            maximumFramesPerSecond: 60,
            minimumRefreshInterval: 1.0 / 60.0,
            maximumRefreshInterval: 1.0 / 60.0
        )
        let proMotion120 = DisplayRefreshCapabilities(
            maximumFramesPerSecond: 120,
            minimumRefreshInterval: 1.0 / 120.0,
            maximumRefreshInterval: 1.0 / 24.0
        )

        // Default off keeps V-Sync enabled even on 120 Hz ProMotion.
        renderer.setImmediatePresent(false, displayCapabilities: proMotion120)
        XCTAssertFalse(renderer.immediatePresentRequested)
        XCTAssertFalse(renderer.isImmediatePresentActive)
        XCTAssertTrue(metalView.metalLayer.displaySyncEnabled)

        // Opt-in on a fixed 60 Hz display stays V-Synced to prevent tearing.
        renderer.setImmediatePresent(true, displayCapabilities: fixed60)
        XCTAssertTrue(renderer.immediatePresentRequested)
        XCTAssertFalse(renderer.isImmediatePresentActive)
        XCTAssertTrue(metalView.metalLayer.displaySyncEnabled)

        // Moving onto a 120 Hz ProMotion display activates Immediate Present.
        renderer.applyDisplaySyncPolicy(for: proMotion120)
        XCTAssertTrue(renderer.isImmediatePresentActive)
        XCTAssertFalse(metalView.metalLayer.displaySyncEnabled)

        // Moving back to a 60 Hz external monitor re-enables V-Sync automatically.
        renderer.applyDisplaySyncPolicy(for: fixed60)
        XCTAssertFalse(renderer.isImmediatePresentActive)
        XCTAssertTrue(metalView.metalLayer.displaySyncEnabled)

        // Turning the setting off restores V-Sync on 120 Hz as well.
        renderer.setImmediatePresent(false, displayCapabilities: proMotion120)
        XCTAssertFalse(renderer.isImmediatePresentActive)
        XCTAssertTrue(metalView.metalLayer.displaySyncEnabled)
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

    func testDisplayIntervalTrackingFromTargetPresentationTimestamps() {
        var clock = VideoPlaybackClock()
        let period120 = 1.0 / 120.0
        for tick in 0..<10 {
            let now = 2.0 + Double(tick) * period120
            _ = clock.consume(
                at: now,
                queued: 0,
                mode: .low,
                newest: false,
                first: tick == 0,
                targetPresentationTimestamp: now + period120
            )
        }
        XCTAssertEqual(clock.displayInterval ?? 0, period120, accuracy: 1e-5)

        // Pause gap (> 50 ms) and invalid timestamps must not corrupt displayInterval.
        _ = clock.consume(
            at: 5.0,
            queued: 0,
            mode: .low,
            newest: false,
            first: false,
            targetPresentationTimestamp: 5.0 + period120
        )
        _ = clock.consume(
            at: 5.0 + period120,
            queued: 0,
            mode: .low,
            newest: false,
            first: false,
            targetPresentationTimestamp: .nan
        )
        XCTAssertEqual(clock.displayInterval ?? 0, period120, accuracy: 1e-5)
    }

    func testLowModePhaseGuardEliminatesBoundaryChatterWithoutSkipsOrDuplicates() {
        var clock = VideoPlaybackClock()
        let period = 1.0 / 120.0
        var queued = 0

        // Warm up 1:1 120 Hz lock.
        for tick in 0..<10 {
            let now = 1.0 + Double(tick) * period
            clock.arrived(at: now - 0.002)
            queued += 1
            let consumed = clock.consume(
                at: now,
                queued: queued,
                mode: .low,
                newest: false,
                first: tick == 0,
                targetPresentationTimestamp: now + period
            )
            XCTAssertEqual(consumed, 1)
            queued -= consumed
        }

        // Hover directly on the tick boundary with +/-0.4 ms jitter.
        var duplicates = 0
        var skips = 0
        for tick in 10..<250 {
            let now = 1.0 + Double(tick) * period
            let late = tick.isMultiple(of: 2)
            if !late {
                clock.arrived(at: now - 0.0004)
                queued += 1
            }
            let consumed = clock.consume(
                at: now,
                queued: queued,
                mode: .low,
                newest: false,
                first: false,
                targetPresentationTimestamp: now + period
            )
            if consumed == 0 {
                duplicates += 1
            } else if consumed > 1 {
                skips += consumed - 1
            }
            queued -= consumed
            if late {
                clock.arrived(at: now + 0.0004)
                queued += 1
            }
        }

        XCTAssertEqual(duplicates, 1, "Only the single initial late arrival should produce an empty tick.")
        XCTAssertEqual(skips, 0, "Phase guard must absorb boundary chatter without skipping frames.")
        XCTAssertGreaterThan(clock.phaseGuardHolds, 100)
    }

    func testLowModeClockDriftFasterHostPerformsCleanSingleSlipWithoutChatter() {
        let result = simulateDrift(ppm: 50, ticks: 25_000, jitterAmplitude: 0.00025)
        XCTAssertEqual(result.duplicates, 0, "A faster host must not chatter into empty ticks.")
        XCTAssertLessThanOrEqual(result.skips, 2, "25,000 ticks at +50 ppm should need at most 1-2 clean slips.")
        XCTAssertGreaterThan(result.phaseGuardHolds, 0)
    }

    func testLowModeClockDriftSlowerHostAvoidsSpuriousSkips() {
        let result = simulateDrift(ppm: -50, ticks: 25_000, jitterAmplitude: 0.00025)
        XCTAssertEqual(result.skips, 0, "A slower host crossing the boundary must not trigger skip chatter.")
        XCTAssertLessThanOrEqual(result.duplicates, 3, "25,000 ticks at -50 ppm should only see 1-2 true drift misses.")
    }

    func testLowModeDropsGenuineMidCycleBacklogAndNonHarmonicRatesImmediately() {
        var clock = VideoPlaybackClock()
        let period120 = 1.0 / 120.0
        for tick in 0..<6 {
            let now = 1.0 + Double(tick) * period120
            clock.arrived(at: now - 0.004)
            _ = clock.consume(
                at: now,
                queued: 1,
                mode: .low,
                newest: false,
                first: tick == 0,
                targetPresentationTimestamp: now + period120
            )
        }

        // Mid-cycle backlog (margin 4.5 ms >= 0.35 * 8.33 ms = 2.92 ms) drops immediately.
        let burstTick = 1.0 + 6.0 * period120
        clock.arrived(at: burstTick - 0.0045)
        XCTAssertEqual(
            clock.consume(
                at: burstTick,
                queued: 2,
                mode: .low,
                newest: false,
                first: false,
                targetPresentationTimestamp: burstTick + period120
            ),
            2
        )

        // Canvas/tile patches (newest == true) always drain immediately even near boundary.
        let patchTick = burstTick + period120
        clock.arrived(at: patchTick - 0.0002)
        XCTAssertEqual(
            clock.consume(
                at: patchTick,
                queued: 2,
                mode: .low,
                newest: true,
                first: false,
                targetPresentationTimestamp: patchTick + period120
            ),
            2
        )

        // 60 fps stream on a 120 Hz display is non-1:1 and drops queued bursts immediately.
        var mixedClock = VideoPlaybackClock()
        for tick in 0..<10 {
            let now = 2.0 + Double(tick) * period120
            if tick.isMultiple(of: 2) { mixedClock.arrived(at: now - 0.0003) }
            _ = mixedClock.consume(
                at: now,
                queued: tick.isMultiple(of: 2) ? 1 : 0,
                mode: .low,
                newest: false,
                first: tick == 0,
                targetPresentationTimestamp: now + period120
            )
        }
        let mixedBurst = 2.0 + 10.0 * period120
        mixedClock.arrived(at: mixedBurst - 0.0003)
        XCTAssertEqual(
            mixedClock.consume(
                at: mixedBurst,
                queued: 2,
                mode: .low,
                newest: false,
                first: false,
                targetPresentationTimestamp: mixedBurst + period120
            ),
            2
        )
    }

    private func simulateDrift(
        ppm: Double,
        ticks: Int,
        jitterAmplitude: Double
    ) -> (duplicates: Int, skips: Int, phaseGuardHolds: Int) {
        var clock = VideoPlaybackClock()
        let displayPeriod = 1.0 / 120.0
        let hostPeriod = displayPeriod / (1.0 + ppm * 1e-6)
        let capacity = VideoPlaybackClock.capacity(.low)

        var frameIndex = 0
        var queued = 0
        var duplicates = 0
        var skips = 0

        func arrivalTime(for index: Int) -> TimeInterval {
            let jitter = sin(Double(index) * 1.7) * jitterAmplitude
            return (1.0 - 0.002) + Double(index) * hostPeriod + jitter
        }

        for tick in 0..<ticks {
            let now = 1.0 + Double(tick) * displayPeriod
            while arrivalTime(for: frameIndex) <= now {
                clock.arrived(at: arrivalTime(for: frameIndex))
                queued += 1
                if queued > capacity {
                    skips += queued - capacity
                    queued = capacity
                }
                frameIndex += 1
            }
            let consumed = clock.consume(
                at: now,
                queued: queued,
                mode: .low,
                newest: false,
                first: tick == 0,
                targetPresentationTimestamp: now + displayPeriod
            )
            if consumed == 0 {
                duplicates += 1
            } else if consumed > 1 {
                skips += consumed - 1
            }
            queued -= consumed
        }
        return (duplicates, skips, clock.phaseGuardHolds)
    }
}
