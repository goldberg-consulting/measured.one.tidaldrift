import XCTest
import CoreGraphics

final class ViewportTransformTests: XCTestCase {

    private func assertPointEqual(
        _ actual: CGPoint?,
        _ expected: CGPoint,
        accuracy: CGFloat = 1e-4,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let actual else {
            XCTFail("Expected point \(expected), got nil", file: file, line: line)
            return
        }
        XCTAssertEqual(actual.x, expected.x, accuracy: accuracy, "x mismatch", file: file, line: line)
        XCTAssertEqual(actual.y, expected.y, accuracy: accuracy, "y mismatch", file: file, line: line)
    }

    // MARK: - Fit Geometry (Portrait, Landscape, Foldable / Square)

    func testLetterboxedPortraitPhoneFitAndBarRejection() {
        // iPhone portrait (393x852) viewing 16:9 Mac (2560x1440)
        let vt = ViewportTransform(
            viewportSize: CGSize(width: 393, height: 852),
            contentSize: CGSize(width: 2560, height: 1440)
        )
        XCTAssertTrue(vt.isValid)
        XCTAssertFalse(vt.isZoomed)
        XCTAssertEqual(vt.zoomLabel, "Fit")
        XCTAssertEqual(vt.pan, .zero)
        XCTAssertEqual(vt.maxPan, .zero)

        let expectedHeight: CGFloat = 393 * (1440.0 / 2560.0)
        let expectedMinY = (852 - expectedHeight) / 2
        XCTAssertEqual(vt.contentRect.minX, 0, accuracy: 1e-4)
        XCTAssertEqual(vt.contentRect.width, 393, accuracy: 1e-4)
        XCTAssertEqual(vt.contentRect.minY, expectedMinY, accuracy: 1e-4)
        XCTAssertEqual(vt.contentRect.height, expectedHeight, accuracy: 1e-4)

        // Touches in top/bottom black letterbox bars must be rejected
        XCTAssertNil(vt.viewportToNormalized(CGPoint(x: 200, y: expectedMinY - 10)))
        XCTAssertNil(vt.viewportToNormalized(CGPoint(x: 200, y: vt.contentRect.maxY + 10)))

        // Corners and center map accurately
        assertPointEqual(vt.viewportToNormalized(CGPoint(x: 0, y: expectedMinY)), CGPoint(x: 0, y: 0))
        assertPointEqual(vt.viewportToNormalized(CGPoint(x: 393, y: expectedMinY + expectedHeight)), CGPoint(x: 1, y: 1))
        assertPointEqual(vt.viewportToNormalized(CGPoint(x: 196.5, y: 426)), CGPoint(x: 0.5, y: 0.5))
    }

    func testPillarboxedLandscapePhoneFitAndBarRejection() {
        // iPhone landscape (852x393) viewing 16:10 MacBook (2880x1800)
        let vt = ViewportTransform(
            viewportSize: CGSize(width: 852, height: 393),
            contentSize: CGSize(width: 2880, height: 1800)
        )
        let expectedWidth: CGFloat = 393 * (2880.0 / 1800.0)
        let expectedMinX = (852 - expectedWidth) / 2
        XCTAssertEqual(vt.contentRect.minY, 0, accuracy: 1e-4)
        XCTAssertEqual(vt.contentRect.height, 393, accuracy: 1e-4)
        XCTAssertEqual(vt.contentRect.minX, expectedMinX, accuracy: 1e-4)
        XCTAssertEqual(vt.contentRect.width, expectedWidth, accuracy: 1e-4)

        // Left/right pillarbox bars must be rejected
        XCTAssertNil(vt.viewportToNormalized(CGPoint(x: expectedMinX - 5, y: 200)))
        XCTAssertNil(vt.viewportToNormalized(CGPoint(x: vt.contentRect.maxX + 5, y: 200)))

        assertPointEqual(vt.viewportToNormalized(CGPoint(x: expectedMinX, y: 0)), CGPoint(x: 0, y: 0))
        assertPointEqual(vt.viewportToNormalized(CGPoint(x: expectedMinX + expectedWidth, y: 393)), CGPoint(x: 1, y: 1))
    }

    func testFoldableSquareDisplayWithUltrawideAndPortraitContent() {
        // Square-ish foldable (iPhone Duo unfolded 800x840) viewing ultrawide 3440x1440
        let ultra = ViewportTransform(
            viewportSize: CGSize(width: 800, height: 840),
            contentSize: CGSize(width: 3440, height: 1440)
        )
        XCTAssertEqual(ultra.contentRect.width, 800, accuracy: 1e-4)
        XCTAssertEqual(ultra.contentRect.height, 800 * (1440.0 / 3440.0), accuracy: 1e-4)
        assertPointEqual(
            ultra.viewportToNormalized(CGPoint(x: 400, y: 420)),
            CGPoint(x: 0.5, y: 0.5)
        )

        // Square-ish foldable viewing vertical portrait display (1080x1920) -> pillarboxed
        let vertical = ViewportTransform(
            viewportSize: CGSize(width: 800, height: 840),
            contentSize: CGSize(width: 1080, height: 1920)
        )
        XCTAssertEqual(vertical.contentRect.height, 840, accuracy: 1e-4)
        XCTAssertEqual(vertical.contentRect.width, 840 * (1080.0 / 1920.0), accuracy: 1e-4)
        XCTAssertNil(vertical.viewportToNormalized(CGPoint(x: 20, y: 420)))
        assertPointEqual(
            vertical.viewportToNormalized(CGPoint(x: 400, y: 420)),
            CGPoint(x: 0.5, y: 0.5)
        )
    }

    // MARK: - Zoom Clamping & Native 1:1 Preset

    func testZoomClampingAndNativePixelZoom() {
        let tooSmall = ViewportTransform(
            viewportSize: CGSize(width: 400, height: 800),
            contentSize: CGSize(width: 2560, height: 1440),
            zoom: 0.25,
            pan: CGPoint(x: 150, y: -90)
        )
        XCTAssertEqual(tooSmall.zoom, ViewportTransform.minZoom, accuracy: 1e-6)
        XCTAssertEqual(tooSmall.pan, .zero)

        let tooLarge = ViewportTransform(
            viewportSize: CGSize(width: 400, height: 800),
            contentSize: CGSize(width: 2560, height: 1440),
            zoom: 12.0
        )
        XCTAssertEqual(tooLarge.zoom, ViewportTransform.maxZoom, accuracy: 1e-6)

        // 402x874 @3x = 1206x2622 px drawable viewing 2560x1440 Mac -> 1:1 is 2560/1206 ≈ 2.1227x
        let phone = ViewportTransform(
            viewportSize: CGSize(width: 402, height: 874),
            contentSize: CGSize(width: 2560, height: 1440)
        )
        let native = phone.nativePixelZoom(screenScale: 3.0)
        XCTAssertEqual(native, 2560.0 / 1206.0, accuracy: 1e-4)
        XCTAssertTrue(phone.hasDistinctNativeZoom(screenScale: 3.0))

        // Low-res 1280x720 stream on large 1024x1366 @2x iPad -> native clamps to 1.0x
        let ipad = ViewportTransform(
            viewportSize: CGSize(width: 1024, height: 1366),
            contentSize: CGSize(width: 1280, height: 720)
        )
        XCTAssertEqual(ipad.nativePixelZoom(screenScale: 2.0), 1.0, accuracy: 1e-4)
        XCTAssertFalse(ipad.hasDistinctNativeZoom(screenScale: 2.0))
    }

    // MARK: - Pinch Centroid Anchor & Simultaneous Pan

    func testPinchAnchorPreservesNormalizedCoordinateUnderCentroid() {
        let base = ViewportTransform(
            viewportSize: CGSize(width: 852, height: 393),
            contentSize: CGSize(width: 2560, height: 1440)
        )
        let anchor = CGPoint(x: 280, y: 135)
        let before = base.viewportToNormalized(anchor)!

        let zoomed = base.zooming(to: 2.6, around: anchor)
        let after = zoomed.viewportToNormalized(anchor)!
        assertPointEqual(after, before, accuracy: 1e-4)

        // Zoom further to 4.2x around a second off-center anchor
        let anchor2 = CGPoint(x: 610, y: 270)
        let before2 = zoomed.viewportToNormalized(anchor2)!
        let zoomed2 = zoomed.zooming(to: 4.2, around: anchor2)
        let after2 = zoomed2.viewportToNormalized(anchor2)!
        assertPointEqual(after2, before2, accuracy: 1e-4)
    }

    func testSimultaneousPinchAndCentroidPanDelta() {
        let base = ViewportTransform(
            viewportSize: CGSize(width: 800, height: 600),
            contentSize: CGSize(width: 2560, height: 1440),
            zoom: 2.0
        )
        let prevCentroid = CGPoint(x: 420, y: 310)
        let delta = CGPoint(x: -35, y: 22)
        let nextCentroid = CGPoint(x: prevCentroid.x + delta.x, y: prevCentroid.y + delta.y)

        let beforeNorm = base.viewportToNormalized(prevCentroid)!
        let updated = base.zooming(to: 2.8, around: prevCentroid, panDelta: delta)
        let afterNorm = updated.viewportToNormalized(nextCentroid)!
        assertPointEqual(afterNorm, beforeNorm, accuracy: 1e-4)
    }

    // MARK: - Pan Edge Clamping & Single-Axis Overflow

    func testPanClampingWithSingleAxisOverflow() {
        // Portrait iPhone (400x800) with 2:1 content (1600x800):
        // At 1.0x: fitted is 400x200.
        // At 2.0x: scaled is 800x400 -> X overflows (maxPan.x = 200), Y still fits (maxPan.y = 0)!
        let zoomed = ViewportTransform(
            viewportSize: CGSize(width: 400, height: 800),
            contentSize: CGSize(width: 1600, height: 800),
            zoom: 2.0
        )
        XCTAssertEqual(zoomed.maxPan.x, 200, accuracy: 1e-4)
        XCTAssertEqual(zoomed.maxPan.y, 0, accuracy: 1e-4)

        let pannedRight = zoomed.panning(by: CGPoint(x: 999, y: 999))
        XCTAssertEqual(pannedRight.pan.x, 200, accuracy: 1e-4)
        XCTAssertEqual(pannedRight.pan.y, 0, accuracy: 1e-4)
        // Left edge of remote content is now aligned with viewport x = 0
        assertPointEqual(pannedRight.viewportToNormalized(CGPoint(x: 0, y: 200)), CGPoint(x: 0, y: 0))
        // Still rejects touches in top/bottom black bars even when zoomed 2x!
        XCTAssertNil(pannedRight.viewportToNormalized(CGPoint(x: 100, y: 150)))

        let pannedLeft = zoomed.panning(by: CGPoint(x: -999, y: -999))
        XCTAssertEqual(pannedLeft.pan.x, -200, accuracy: 1e-4)
        XCTAssertEqual(pannedLeft.pan.y, 0, accuracy: 1e-4)
        // Right edge of remote content is now aligned with viewport x = 400
        assertPointEqual(pannedLeft.viewportToNormalized(CGPoint(x: 400, y: 600)), CGPoint(x: 1, y: 1))
    }

    func testFullCoordinateRoundTripAcrossAspectRatiosZoomAndPan() {
        let viewports: [CGSize] = [
            CGSize(width: 393, height: 852),   // iPhone portrait
            CGSize(width: 852, height: 393),   // iPhone landscape
            CGSize(width: 780, height: 820),   // iPhone Duo / foldable square-ish
            CGSize(width: 1180, height: 820)   // Wide tablet / split
        ]
        let contents: [CGSize] = [
            CGSize(width: 2560, height: 1440), // 16:9
            CGSize(width: 2880, height: 1800), // 16:10
            CGSize(width: 3440, height: 1440), // 21:9 ultrawide
            CGSize(width: 1080, height: 1920)  // Vertical remote monitor
        ]
        let zooms: [CGFloat] = [1.0, 1.8, 3.5, 5.0]
        let panFractions: [CGPoint] = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 1, y: 1),
            CGPoint(x: -1, y: -1),
            CGPoint(x: 0.45, y: -0.7)
        ]

        for vp in viewports {
            for content in contents {
                for zoom in zooms {
                    let base = ViewportTransform(viewportSize: vp, contentSize: content, zoom: zoom)
                    for frac in panFractions {
                        let vt = ViewportTransform(
                            viewportSize: vp,
                            contentSize: content,
                            zoom: zoom,
                            pan: CGPoint(x: base.maxPan.x * frac.x, y: base.maxPan.y * frac.y)
                        )
                        // Check visible rect corners and interior round-trip cleanly
                        let vis = vt.visibleContentRect
                        XCTAssertGreaterThan(vis.width, 0)
                        XCTAssertGreaterThan(vis.height, 0)
                        let samplePoints = [
                            CGPoint(x: vis.minX + 1, y: vis.minY + 1),
                            CGPoint(x: vis.midX, y: vis.midY),
                            CGPoint(x: vis.maxX - 1, y: vis.maxY - 1),
                            CGPoint(x: vis.minX + vis.width * 0.25, y: vis.minY + vis.height * 0.75)
                        ]
                        for screenPt in samplePoints {
                            guard let norm = vt.viewportToNormalized(screenPt) else {
                                XCTFail("Point \(screenPt) inside visible rect failed to map for vp=\(vp) content=\(content) zoom=\(zoom)")
                                continue
                            }
                            XCTAssertGreaterThanOrEqual(norm.x, 0)
                            XCTAssertLessThanOrEqual(norm.x, 1)
                            XCTAssertGreaterThanOrEqual(norm.y, 0)
                            XCTAssertLessThanOrEqual(norm.y, 1)
                            let roundTrip = vt.normalizedToViewport(norm)
                            assertPointEqual(roundTrip, screenPt, accuracy: 1e-3)
                        }
                    }
                }
            }
        }
    }

    // MARK: - CoreImage Render Rect (Y-axis flip verification)

    func testCoreImageRenderRectAlignmentAndPanDirections() {
        // 400x200 viewport @ 3x -> 1200x600 drawable, 1600x800 content (exact 2:1 match)
        let drawable = CGSize(width: 1200, height: 600)
        let fit = ViewportTransform(
            viewportSize: CGSize(width: 400, height: 200),
            contentSize: CGSize(width: 1600, height: 800),
            zoom: 1.0
        )
        XCTAssertEqual(fit.coreImageRenderRect(drawableSize: drawable), CGRect(x: 0, y: 0, width: 1200, height: 600))

        // At 2.0x: scaled content is 2400x1200 drawable px.
        let zoomed = fit.zooming(to: 2.0, around: CGPoint(x: 200, y: 100))

        // Pan DOWN (+maxPan.y) -> top of Mac screen (menu bar) aligns with top of screen (CI maxY == 600)
        let topRevealed = zoomed.panning(by: CGPoint(x: 0, y: 500))
        let topCI = topRevealed.coreImageRenderRect(drawableSize: drawable)
        XCTAssertEqual(topCI.maxY, 600, accuracy: 1e-3)
        XCTAssertEqual(topCI.minY, -600, accuracy: 1e-3)

        // Pan UP (-maxPan.y) -> bottom of Mac screen (Dock) aligns with bottom of screen (CI minY == 0)
        let bottomRevealed = zoomed.panning(by: CGPoint(x: 0, y: -500))
        let bottomCI = bottomRevealed.coreImageRenderRect(drawableSize: drawable)
        XCTAssertEqual(bottomCI.minY, 0, accuracy: 1e-3)
        XCTAssertEqual(bottomCI.maxY, 1200, accuracy: 1e-3)

        // Pan RIGHT (+maxPan.x) -> left edge aligns with x = 0
        let leftRevealed = zoomed.panning(by: CGPoint(x: 500, y: 0))
        XCTAssertEqual(leftRevealed.coreImageRenderRect(drawableSize: drawable).minX, 0, accuracy: 1e-3)

        // Pan LEFT (-maxPan.x) -> right edge aligns with x = 1200
        let rightRevealed = zoomed.panning(by: CGPoint(x: -500, y: 0))
        XCTAssertEqual(rightRevealed.coreImageRenderRect(drawableSize: drawable).maxX, 1200, accuracy: 1e-3)
    }

    // MARK: - Rotation, Quick Zoom, Reveal Cursor, Trackpad Precision, Motion

    func testUpdatingViewportSizePreservesFocalCenter() {
        // At 4.0x on 400x800 portrait (16:9 content -> 1600x900), both X and Y overflow.
        let portrait = ViewportTransform(
            viewportSize: CGSize(width: 400, height: 800),
            contentSize: CGSize(width: 2560, height: 1440)
        ).centering(onNormalized: CGPoint(x: 0.72, y: 0.46), zoom: 4.0)
        assertPointEqual(portrait.viewportToNormalized(CGPoint(x: 200, y: 400)), CGPoint(x: 0.72, y: 0.46), accuracy: 1e-3)

        // Rotate to landscape (800x400) -> same remote focal point remains centered.
        let rotated = portrait.updating(
            viewportSize: CGSize(width: 800, height: 400),
            contentSize: CGSize(width: 2560, height: 1440)
        )
        let centerNorm = rotated.viewportToNormalized(CGPoint(x: 400, y: 200))
        assertPointEqual(centerNorm, CGPoint(x: 0.72, y: 0.46), accuracy: 1e-3)

        // Unfold to square-ish iPhone Duo (780x820) -> focal point still preserved.
        let unfolded = rotated.updating(
            viewportSize: CGSize(width: 780, height: 820),
            contentSize: CGSize(width: 2560, height: 1440)
        )
        let unfoldedCenter = unfolded.viewportToNormalized(CGPoint(x: 390, y: 410))
        assertPointEqual(unfoldedCenter, CGPoint(x: 0.72, y: 0.46), accuracy: 1e-3)
    }

    func testQuickZoomToggleAndPanningToRevealCursor() {
        let fit = ViewportTransform(
            viewportSize: CGSize(width: 400, height: 800),
            contentSize: CGSize(width: 2560, height: 1440)
        )
        let tap = CGPoint(x: 310, y: 400)
        let toggledIn = fit.togglingQuickZoom(around: tap)
        XCTAssertEqual(toggledIn.zoom, ViewportTransform.quickZoomScale, accuracy: 1e-4)

        let toggledOut = toggledIn.togglingQuickZoom(around: tap)
        XCTAssertEqual(toggledOut.zoom, ViewportTransform.minZoom, accuracy: 1e-4)
        XCTAssertEqual(toggledOut.pan, .zero)

        // Reveal cursor positioned off-screen to the right while zoomed in
        let zoomedLeft = ViewportTransform(
            viewportSize: CGSize(width: 800, height: 400),
            contentSize: CGSize(width: 2560, height: 1440)
        ).centering(onNormalized: CGPoint(x: 0.1, y: 0.5), zoom: 3.0)
        let cursor = CGPoint(x: 0.85, y: 0.5)
        let revealed = zoomedLeft.panningToReveal(
            normalized: cursor,
            inside: CGRect(x: 0, y: 0, width: 800, height: 400),
            margin: 30
        )
        let cursorOnScreen = revealed.normalizedToViewport(cursor)!
        XCTAssertGreaterThanOrEqual(cursorOnScreen.x, 30 - 1e-3)
        XCTAssertLessThanOrEqual(cursorOnScreen.x, 770 + 1e-3)
    }

    func testTrackpadDeltaPrecisionScalesWithZoom() {
        let atFit = ViewportTransform(
            viewportSize: CGSize(width: 400, height: 800),
            contentSize: CGSize(width: 2560, height: 1440),
            zoom: 1.0
        )
        let atTwoX = atFit.zooming(to: 2.0, around: CGPoint(x: 200, y: 400))
        let deltaFit = atFit.trackpadDeltaToNormalized(CGPoint(x: 40, y: 20), sensitivity: 1.0)
        let deltaTwoX = atTwoX.trackpadDeltaToNormalized(CGPoint(x: 40, y: 20), sensitivity: 1.0)
        XCTAssertEqual(deltaTwoX.x, deltaFit.x / 2, accuracy: 1e-6)
        XCTAssertEqual(deltaTwoX.y, deltaFit.y / 2, accuracy: 1e-6)
    }

    func testAnimationAndDeceleration() {
        let start = ViewportTransform(
            viewportSize: CGSize(width: 400, height: 800),
            contentSize: CGSize(width: 2560, height: 1440),
            zoom: 1.0
        )
        let end = start.zooming(to: 2.5, around: CGPoint(x: 260, y: 400))
        let anim = ViewportAnimation(from: start, to: end, startTime: 10.0, duration: 0.2)

        let mid = anim.sample(at: 10.1, onto: start)
        XCTAssertFalse(mid.finished)
        XCTAssertGreaterThan(mid.transform.zoom, 1.0)
        XCTAssertLessThan(mid.transform.zoom, 2.5)

        let done = anim.sample(at: 10.25, onto: start)
        XCTAssertTrue(done.finished)
        XCTAssertEqual(done.transform.zoom, end.zoom, accuracy: 1e-4)
        assertPointEqual(done.transform.pan, end.pan, accuracy: 1e-4)

        var decel = ViewportDeceleration(velocity: CGPoint(x: 600, y: 0))
        var current = end
        var finished = false
        for _ in 0..<120 {
            let step = decel.step(dt: 1.0 / 60.0, applyingTo: current)
            current = step.transform
            if step.finished {
                finished = true
                break
            }
        }
        XCTAssertTrue(finished)
        XCTAssertLessThanOrEqual(abs(current.pan.x), current.maxPan.x + 1e-4)
    }

    // MARK: - Input Wire Format

    func testMouseMoveAndScrollPacketEncoding() {
        let move = Pairing.mouseMove(x: 0.25, y: 0.75)
        XCTAssertEqual(move.count, 17)
        XCTAssertEqual(move[0], 1)
        let moveX = Double(bitPattern: move.subdata(in: 1..<9).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian })
        let moveY = Double(bitPattern: move.subdata(in: 9..<17).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian })
        XCTAssertEqual(moveX, 0.25, accuracy: 1e-9)
        XCTAssertEqual(moveY, 0.75, accuracy: 1e-9)

        let scroll = Pairing.scroll(
            deltaX: -12.5,
            deltaY: 24.0,
            precise: true,
            x: 0.4,
            y: 0.6,
            phase: Pairing.ScrollPhase.changed
        )
        XCTAssertEqual(scroll.count, 36)
        XCTAssertEqual(scroll[0], 6)
        XCTAssertEqual(scroll[17], 1)
        XCTAssertEqual(scroll[34], Pairing.ScrollPhase.changed)
        XCTAssertEqual(scroll[35], 0)
        let dx = Double(bitPattern: scroll.subdata(in: 1..<9).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian })
        let dy = Double(bitPattern: scroll.subdata(in: 9..<17).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian })
        let sx = Double(bitPattern: scroll.subdata(in: 18..<26).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian })
        let sy = Double(bitPattern: scroll.subdata(in: 26..<34).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian })
        XCTAssertEqual(dx, -12.5, accuracy: 1e-9)
        XCTAssertEqual(dy, 24.0, accuracy: 1e-9)
        XCTAssertEqual(sx, 0.4, accuracy: 1e-9)
        XCTAssertEqual(sy, 0.6, accuracy: 1e-9)
    }
}
