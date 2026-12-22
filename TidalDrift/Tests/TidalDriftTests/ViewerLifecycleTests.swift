import CoreMedia
import Network
import ScreenCaptureKit
import XCTest
@testable import TidalDrift

final class ViewerLifecycleTests: XCTestCase {
    private final class Encoder: VideoEncoder {
        private(set) var invalidations = 0
        override func invalidate() {
            invalidations += 1
            super.invalidate()
        }
    }

    private let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 55555)

    private func attach(_ host: HostSession) {
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        host.setActiveClient(endpoint: endpoint, connection: nil)
        host.lastUserActivityDeclaration = .distantFuture
        host.streamActivity = ProcessInfo.processInfo.beginActivity(options: [], reason: "Viewer lifecycle test")
    }

    func testCloseThenImmediatelyReopenOnSameEndpoint() async throws {
        let encoder = Encoder()
        let host = HostSession(configuration: .default, password: "test", encoder: encoder)
        host.isRunning = true
        attach(host)
        let previous = try XCTUnwrap(host.claimCaptureReplacement())
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        host.captureManager.setOutputStream(stream)
        host.targetPID = 1234
        host.inputInjector.captureBounds = CGRect(x: 5, y: 10, width: 20, height: 30)
        XCTAssertEqual(host.viewerState, .connecting)
        host.videoEncoder(encoder, didOutput: Data([1]), isKeyFrame: true, timestamp: .zero)
        XCTAssertEqual(host.viewerState, .streaming)

        // Hold the capture queue as if WindowServer were finishing an old start.
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        host.captureTransitions.enqueue { for await _ in gate {} }
        let bye = LocalCastPacket(type: .disconnect, sequenceNumber: 0,
                                  timestamp: Date().timeIntervalSince1970, payload: Data())
        var copies = [Data]()
        let drain = try XCTUnwrap(ViewerDisconnectDrain(packet: bye, key: host.sessionKey,
            send: { data, done in copies.append(data); done() }, cancel: {}))
        var timers = [Int: () -> Void]()
        drain.start { delay, action in timers[delay] = action }
        host.transport.handleReceivedData(try XCTUnwrap(copies.first), from: endpoint)
        XCTAssertTrue(host.isRunning)
        XCTAssertEqual(host.viewerState, .waiting)
        XCTAssertFalse(host.hasActiveClient)
        XCTAssertFalse(host.isCaptureActive)
        XCTAssertNil(host.sessionKey)
        XCTAssertNil(host.streamActivity)
        XCTAssertEqual(host.lastUserActivityDeclaration, .distantPast)

        attach(host)
        let newKey = try XCTUnwrap(host.sessionKey)
        let replacement = try XCTUnwrap(host.claimCaptureReplacement())
        XCTAssertFalse(replacement.hadCapture)
        XCTAssertFalse(host.confirmCaptureStart(previous.generation))
        let lateStop = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userStopped.rawValue)
        XCTAssertNil(host.recoverCapture(after: lateStop, from: stream, alreadyStopped: true))
        XCTAssertFalse(host.isCapturePaused)
        timers[20]?()
        timers[50]?()
        XCTAssertEqual(copies.count, 3)
        for copy in copies.dropFirst() { host.transport.handleReceivedData(copy, from: endpoint) }
        host.videoEncoder(encoder, didOutput: Data([2]), isKeyFrame: true, timestamp: .zero)
        XCTAssertEqual(host.viewerState, .connecting, "An old frame cannot make the new viewer live")
        release.finish()
        await host.captureTransitions.run {}
        XCTAssertEqual(encoder.invalidations, 1)
        XCTAssertFalse(host.captureManager.isCurrentOutputStream(stream))
        XCTAssertNil(host.inputInjector.captureBounds)
        XCTAssertNil(host.targetPID)
        XCTAssertNotNil(host.streamActivity)
        XCTAssertEqual(host.sessionKey, newKey)
        XCTAssertTrue(host.confirmCaptureStart(replacement.generation))
        host.videoEncoder(encoder, didOutput: Data([3]), isKeyFrame: true, timestamp: .zero)
        XCTAssertEqual(host.viewerState, .streaming)
        XCTAssertTrue(host.dropClientIfIdle(at: .distantFuture))
        await host.captureTransitions.run {}
        XCTAssertEqual(encoder.invalidations, 2)
    }

    func testLostDisconnectExpiresWithoutAnyCaptureFramesAndRearmsWake() async {
        let host = HostSession(configuration: .default, password: "test")
        host.isRunning = true
        attach(host)
        let now = Date()
        XCTAssertFalse(host.dropClientIfIdle(at: now.addingTimeInterval(4)))
        XCTAssertTrue(host.dropClientIfIdle(at: now.addingTimeInterval(7)))
        XCTAssertFalse(host.dropClientIfIdle(at: now.addingTimeInterval(8)))
        await host.captureTransitions.run {}
        XCTAssertEqual(host.viewerState, .waiting)
        XCTAssertTrue(host.isRunning)
        XCTAssertNil(host.streamActivity)
        XCTAssertNil(host.sessionKey)
        XCTAssertEqual(host.authState, .waitingForAuth)
        host.beginCaptureForClient()
        XCTAssertFalse(host.isCaptureActive)
        var requests = 0
        host.declareRemoteUserActivity(now: now) { _ in requests += 1; return 0 }
        XCTAssertEqual(requests, 1, "The previous viewer's wake throttle must be gone")
    }
}
