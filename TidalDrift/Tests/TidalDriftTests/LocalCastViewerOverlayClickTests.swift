import AppKit
import Metal
import SwiftUI
import XCTest
@testable import TidalDrift

@MainActor
final class LocalCastViewerOverlayClickTests: XCTestCase {
    private func requireMetalDevice() throws -> MTLDevice {
        if let device = MTLCreateSystemDefaultDevice() {
            return device
        }
        if ProcessInfo.processInfo.environment["LOCALCAST_REQUIRE_HARDWARE_TESTS"] == "1" {
            XCTFail("Release hardware must provide a Metal device.")
        }
        throw XCTSkip("No Metal device available.")
    }

    private func makeTestWindow(contentSize: NSSize) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func pumpLayout(for window: NSWindow) {
        window.layoutIfNeeded()
        window.contentView?.needsLayout = true
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func windowPoint(forContentPoint point: CGPoint, in window: NSWindow) throws -> CGPoint {
        let contentView = try XCTUnwrap(window.contentView)
        return contentView.convert(point, to: nil)
    }

    func testMetalViewIsLayerBackedAndPassesThroughHitTest() throws {
        let device = try requireMetalDevice()
        let metalView = LocalCastMetalView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 360),
            device: device,
            pixelFormat: .bgr10a2Unorm
        )

        XCTAssertTrue(metalView.wantsLayer)
        XCTAssertTrue(metalView.layer === metalView.metalLayer)
        XCTAssertEqual(metalView.layerContentsRedrawPolicy, .duringViewResize)

        XCTAssertNil(metalView.hitTest(.zero))
        XCTAssertNil(metalView.hitTest(NSPoint(x: 320, y: 180)))
        XCTAssertNil(metalView.hitTest(NSPoint(x: 639, y: 359)))

        let window = makeTestWindow(contentSize: NSSize(width: 640, height: 360))
        window.contentView = metalView
        pumpLayout(for: window)

        let expectedScale = window.backingScaleFactor
        XCTAssertEqual(metalView.metalLayer.contentsScale, expectedScale, accuracy: 0.01)
        XCTAssertEqual(metalView.metalLayer.drawableSize.width, 640 * expectedScale, accuracy: 1.0)
        XCTAssertEqual(metalView.metalLayer.drawableSize.height, 360 * expectedScale, accuracy: 1.0)

        var reportedDrawableSizes: [CGSize] = []
        metalView.onDrawableSizeChanged = { reportedDrawableSizes.append($0) }
        window.setContentSize(NSSize(width: 960, height: 540))
        pumpLayout(for: window)

        XCTAssertEqual(metalView.metalLayer.drawableSize.width, 960 * expectedScale, accuracy: 1.0)
        XCTAssertEqual(metalView.metalLayer.drawableSize.height, 540 * expectedScale, accuracy: 1.0)
        XCTAssertEqual(reportedDrawableSizes.last?.width ?? 0, 960 * expectedScale, accuracy: 1.0)
        XCTAssertEqual(reportedDrawableSizes.last?.height ?? 0, 540 * expectedScale, accuracy: 1.0)
    }

    func testPassThroughFallbackAndAnchorViewsReturnNilFromHitTest() {
        let fallback = LocalCastPassThroughView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        XCTAssertNil(fallback.hitTest(.zero))
        XCTAssertNil(fallback.hitTest(NSPoint(x: 200, y: 150)))

        let anchor = OverlayFrameAnchorView(frame: NSRect(x: 0, y: 0, width: 120, height: 28))
        XCTAssertNil(anchor.hitTest(.zero))
        XCTAssertNil(anchor.hitTest(NSPoint(x: 60, y: 14)))
    }

    func testOverlayFramesTrackTopCaretAndBottomPillAcrossResizesAndPassThroughInput() throws {
        let device = try requireMetalDevice()
        let metalView = LocalCastMetalView(device: device, pixelFormat: .bgr10a2Unorm)
        let renderer = try XCTUnwrap(MetalRenderer(metalView: metalView))
        defer { renderer.setPaused(true, reason: .disconnected) }

        let peer = DiscoveredDevice(name: "Studio", hostname: "studio.local", ipAddress: "192.0.2.42")
        let session = ClientSession(device: peer)
        session.isConnected = true
        session.inputCaptureEnabled = true

        let tuning = StreamingTuning()
        let overlayFrames = ViewerOverlayFrames()
        let contentView = LocalCastContentView(
            metalView: metalView,
            session: session,
            tuning: tuning,
            overlayFrames: overlayFrames
        )
        let hostingView = NSHostingView(rootView: contentView)
        let window = makeTestWindow(contentSize: NSSize(width: 1280, height: 720))
        window.contentView = hostingView
        pumpLayout(for: window)

        func assertControlsTrackedAndPassThrough(expectedWidth: CGFloat, expectedHeight: CGFloat, file: StaticString = #filePath, line: UInt = #line) throws {
            let frames = overlayFrames.resolvedFrames
            XCTAssertGreaterThanOrEqual(frames.count, 2, "Expected top caret and bottom status pill frames", file: file, line: line)

            let topRect = try XCTUnwrap(
                frames.min(by: { $0.midY < $1.midY }),
                "Missing top caret overlay frame",
                file: file,
                line: line
            )
            let bottomRect = try XCTUnwrap(
                frames.max(by: { $0.midY < $1.midY }),
                "Missing bottom pill overlay frame",
                file: file,
                line: line
            )

            // Top caret sits near the top center of contentView (flipped: small Y).
            XCTAssertLessThan(topRect.midY, 40, file: file, line: line)
            XCTAssertEqual(topRect.midX, expectedWidth / 2, accuracy: 20, file: file, line: line)

            // Bottom pill sits near the bottom center of contentView (flipped: large Y).
            XCTAssertGreaterThan(bottomRect.midY, expectedHeight - 60, file: file, line: line)
            XCTAssertEqual(bottomRect.midX, expectedWidth / 2, accuracy: 20, file: file, line: line)

            let topContentCenter = CGPoint(x: topRect.midX, y: topRect.midY)
            let bottomContentCenter = CGPoint(x: bottomRect.midX, y: bottomRect.midY)
            let videoContentCenter = CGPoint(x: expectedWidth / 2, y: expectedHeight / 2)

            let topWindowPoint = try windowPoint(forContentPoint: topContentCenter, in: window)
            let bottomWindowPoint = try windowPoint(forContentPoint: bottomContentCenter, in: window)
            let videoWindowPoint = try windowPoint(forContentPoint: videoContentCenter, in: window)

            // AppKit hitTest must not be intercepted by LocalCastMetalView or OverlayFrameAnchorView.
            let topHit = hostingView.hitTest(topWindowPoint)
            XCTAssertFalse(topHit is LocalCastMetalView, "Metal view swallowed top caret click", file: file, line: line)
            XCTAssertFalse(topHit is OverlayFrameAnchorView, "Anchor view swallowed top caret click", file: file, line: line)
            XCTAssertNotNil(topHit, file: file, line: line)

            let bottomHit = hostingView.hitTest(bottomWindowPoint)
            XCTAssertFalse(bottomHit is LocalCastMetalView, "Metal view swallowed bottom pill click", file: file, line: line)
            XCTAssertFalse(bottomHit is OverlayFrameAnchorView, "Anchor view swallowed bottom pill click", file: file, line: line)
            XCTAssertNotNil(bottomHit, file: file, line: line)

            // videoPoint(for:) must return nil over both overlays so mouseMonitor passes hover & clicks locally.
            XCTAssertNil(
                LocalCastViewerWindowController.videoPoint(
                    for: topWindowPoint,
                    in: window,
                    overlayFrames: overlayFrames,
                    renderer: renderer
                ),
                "Top caret should pass through mouseMonitor",
                file: file,
                line: line
            )
            XCTAssertNil(
                LocalCastViewerWindowController.videoPoint(
                    for: bottomWindowPoint,
                    in: window,
                    overlayFrames: overlayFrames,
                    renderer: renderer
                ),
                "Bottom pill should pass through mouseMonitor",
                file: file,
                line: line
            )

            // Verify ViewerInputRouting passes through hover and clicks when videoPoint is nil.
            var routing = ViewerInputRouting()
            XCTAssertNil(routing.pointer(.mouseMoved, at: nil), file: file, line: line)
            XCTAssertNil(routing.pointer(.leftMouseDown, at: nil), file: file, line: line)
            XCTAssertNil(routing.pointer(.leftMouseUp, at: nil), file: file, line: line)

            // Video center must still route to the remote host.
            let videoPoint = LocalCastViewerWindowController.videoPoint(
                for: videoWindowPoint,
                in: window,
                overlayFrames: overlayFrames,
                renderer: renderer
            )
            XCTAssertNotNil(videoPoint, "Center video clicks must still forward to host", file: file, line: line)
        }

        // 1. Initial layout at 1280x720.
        try assertControlsTrackedAndPassThrough(expectedWidth: 1280, expectedHeight: 720)
        let oldBottomRect = try XCTUnwrap(overlayFrames.resolvedFrames.max(by: { $0.midY < $1.midY }))

        // 2. Shrink window (e.g. didUpdateResolution or manual drag resize).
        window.setContentSize(NSSize(width: 840, height: 500))
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
        pumpLayout(for: window)
        try assertControlsTrackedAndPassThrough(expectedWidth: 840, expectedHeight: 500)

        // 3. Grow window (e.g. larger monitor or fullscreen transition).
        window.setContentSize(NSSize(width: 1600, height: 960))
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
        pumpLayout(for: window)
        try assertControlsTrackedAndPassThrough(expectedWidth: 1600, expectedHeight: 960)

        // Former 1280x720 bottom-pill spot (y ~ 700 in 1600x960) must no longer be stale-blocked.
        let formerBottomSpotInNewWindow = try windowPoint(
            forContentPoint: CGPoint(x: oldBottomRect.midX, y: oldBottomRect.midY),
            in: window
        )
        XCTAssertNotNil(
            LocalCastViewerWindowController.videoPoint(
                for: formerBottomSpotInNewWindow,
                in: window,
                overlayFrames: overlayFrames,
                renderer: renderer
            ),
            "Stale pre-resize overlay rect must not block video clicks after resize"
        )

        // 4. Animated window.setFrame (matches clientSession(_:didUpdateResolution:)).
        let animatedContentSize = NSSize(width: 1024, height: 640)
        let animatedFrame = window.frameRect(forContentRect: NSRect(origin: window.frame.origin, size: animatedContentSize))
        window.setFrame(animatedFrame, display: true, animate: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        pumpLayout(for: window)
        try assertControlsTrackedAndPassThrough(expectedWidth: 1024, expectedHeight: 640)

        // 5. Fullscreen toggle expands bottom pill with "Exit Full Screen" button; expanded width stays covered.
        let preFullScreenBottomRect = try XCTUnwrap(overlayFrames.resolvedFrames.max(by: { $0.midY < $1.midY }))
        overlayFrames.fullScreen = true
        pumpLayout(for: window)
        let fullScreenBottomRect = try XCTUnwrap(overlayFrames.resolvedFrames.max(by: { $0.midY < $1.midY }))
        XCTAssertGreaterThan(fullScreenBottomRect.width, preFullScreenBottomRect.width)
        let exitButtonWindowPoint = try windowPoint(
            forContentPoint: CGPoint(x: fullScreenBottomRect.maxX - 16, y: fullScreenBottomRect.midY),
            in: window
        )
        XCTAssertNil(
            LocalCastViewerWindowController.videoPoint(
                for: exitButtonWindowPoint,
                in: window,
                overlayFrames: overlayFrames,
                renderer: renderer
            ),
            "Expanded fullscreen Exit Full Screen button must pass through mouseMonitor"
        )
    }

    func testUnmountedOverlayAnchorIsClearedWhenConnected() throws {
        let device = try requireMetalDevice()
        let metalView = LocalCastMetalView(device: device, pixelFormat: .bgr10a2Unorm)
        let renderer = try XCTUnwrap(MetalRenderer(metalView: metalView))
        defer { renderer.setPaused(true, reason: .disconnected) }

        let peer = DiscoveredDevice(name: "Studio", hostname: "studio.local", ipAddress: "192.0.2.43")
        let session = ClientSession(device: peer)
        session.isConnected = false
        session.inputCaptureEnabled = true

        let overlayFrames = ViewerOverlayFrames()
        let hostingView = NSHostingView(
            rootView: LocalCastContentView(
                metalView: metalView,
                session: session,
                tuning: StreamingTuning(),
                overlayFrames: overlayFrames
            )
        )
        let window = makeTestWindow(contentSize: NSSize(width: 1000, height: 640))
        window.contentView = hostingView
        pumpLayout(for: window)

        let centerWindowPoint = try windowPoint(forContentPoint: CGPoint(x: 500, y: 320), in: window)
        XCTAssertNil(
            LocalCastViewerWindowController.videoPoint(
                for: centerWindowPoint,
                in: window,
                overlayFrames: overlayFrames,
                renderer: renderer
            ),
            "Disconnected status overlay should pass through local clicks while shown"
        )

        // Transition to connected: connectionStatusOverlay disappears and center must accept video input.
        session.isConnected = true
        pumpLayout(for: window)

        XCTAssertNotNil(
            LocalCastViewerWindowController.videoPoint(
                for: centerWindowPoint,
                in: window,
                overlayFrames: overlayFrames,
                renderer: renderer
            ),
            "Center video clicks must not be blocked after connectionStatusOverlay unmounts"
        )
    }
}
