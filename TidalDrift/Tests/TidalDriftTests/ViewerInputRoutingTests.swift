import AppKit
import XCTest
@testable import TidalDrift

final class ViewerInputRoutingTests: XCTestCase {
    private let point = CGPoint(x: 0.25, y: 0.75)

    func testRetryClickStaysLocalWhenVideoReturnsBeforeMouseUp() {
        var input = ViewerInputRouting()
        XCTAssertNil(input.pointer(.leftMouseDown, at: nil))
        XCTAssertNil(input.pointer(.leftMouseDragged, at: point))
        XCTAssertNil(input.pointer(.leftMouseUp, at: point))
        XCTAssertNil(input.key(36, modifiers: 0, down: false)) // Return on Retry Video
        XCTAssertTrue(input.releaseAll().isEmpty)

        XCTAssertNotNil(input.pointer(.leftMouseDown, at: point))
        XCTAssertNotNil(input.pointer(.leftMouseUp, at: point))
    }

    func testRemoteDragEndingOnControlReleasesAtLastVideoPosition() {
        var input = ViewerInputRouting()
        XCTAssertNotNil(input.pointer(.rightMouseDown, at: .zero))
        XCTAssertNotNil(input.pointer(.rightMouseDragged, at: point))
        XCTAssertNil(input.pointer(.leftMouseUp, at: point))
        XCTAssertNil(input.pointer(.rightMouseDragged, at: nil))
        guard case .mouseUp(let button, let x, let y, _, _) = input.pointer(.rightMouseUp, at: nil) else {
            return XCTFail("Missing remote mouse-up")
        }
        XCTAssertEqual(button, 1)
        XCTAssertEqual(CGPoint(x: x, y: y), point)
        XCTAssertTrue(input.releaseAll().isEmpty)
    }

    @MainActor
    func testVideoLossReleasesHeldInputExactlyOnceBeforeDisconnect() async {
        let device = DiscoveredDevice(name: "Viewer", hostname: "", ipAddress: "192.0.2.9")
        let session = ClientSession(device: device)
        session.isConnected = true
        session.inputCaptureEnabled = true
        var input = ViewerInputRouting()
        var released: [InputInjector.RemoteInput] = []
        let observation = ViewerInputRouting.observeCaptureLoss(in: session) {
            XCTAssertTrue(session.isConnected, "Releases must run before sendInput loses permission")
            released += input.releaseAll()
        }
        defer { observation.cancel() }
        XCTAssertNotNil(input.pointer(.leftMouseDown, at: point))
        XCTAssertNotNil(input.key(55, modifiers: 0, down: true))
        XCTAssertNotNil(input.key(4, modifiers: 0, down: true))
        XCTAssertNotNil(input.key(4, modifiers: 0, down: true)) // auto-repeat
        session.isConnected = false
        XCTAssertEqual(released.count, 3)
        let keys = released.compactMap { event -> UInt16? in
            guard case .keyUp(let code, 0) = event else { return nil }
            return code
        }
        XCTAssertEqual(keys.sorted(), [4, 55])
        guard case .mouseUp(0, let x, let y, _, _) = released.first else { return XCTFail("Missing mouse-up") }
        XCTAssertEqual(CGPoint(x: x, y: y), point)
        session.isConnected = true
        XCTAssertNil(input.pointer(.leftMouseUp, at: point))
        XCTAssertNil(input.key(4, modifiers: 0, down: false))
        XCTAssertTrue(input.releaseAll().isEmpty)
    }

    @MainActor
    func testLocalPanelAndCaptureToggleReleaseOnlyOnTransitions() async {
        let device = DiscoveredDevice(name: "Viewer", hostname: "", ipAddress: "192.0.2.9")
        let session = ClientSession(device: device)
        var releases = 0
        let observation = ViewerInputRouting.observeCaptureLoss(in: session) { releases += 1 }
        defer { observation.cancel() }
        session.inputCaptureEnabled = true
        session.isConnected = true
        XCTAssertEqual(releases, 0)
        session.isOverlayActive = true
        session.inputCaptureEnabled = false
        XCTAssertEqual(releases, 1)
        session.isOverlayActive = false
        session.inputCaptureEnabled = true
        session.inputCaptureEnabled = false
        XCTAssertEqual(releases, 2)
    }
}
