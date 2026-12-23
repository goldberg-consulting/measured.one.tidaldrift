import CoreMedia
import Network
import ScreenCaptureKit
import XCTest
@testable import TidalDrift

final class PictureRefreshTests: XCTestCase {
    private final class Host: HostSession {
        var starts = 0
        override func beginCaptureForClient() {
            if !isCaptureActive { starts += 1 }
        }
    }

    private let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 55555)

    private func streamingHost(_ stream: SCStream) throws -> Host {
        let host = Host(configuration: .default, password: "test")
        host.isRunning = true
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        host.setActiveClient(endpoint: endpoint, connection: nil)
        host.lastUserActivityDeclaration = .distantFuture
        let claim = try XCTUnwrap(host.claimCaptureReplacement())
        host.captureManager.setOutputStream(stream)
        XCTAssertTrue(host.confirmCaptureStart(claim.generation))
        host.videoEncoder(host.encoder, didOutput: Data([1]), isKeyFrame: true, timestamp: .zero)
        return host
    }

    func testLiveHostWithoutSurfacesRestartsOnceAndKeepsViewer() async throws {
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        defer { withExtendedLifetime(stream) {} }
        let host = try streamingHost(stream)
        let key = try XCTUnwrap(host.sessionKey)
        for type in [LocalCastPacket.PacketType.keyframeRequest, .heartbeat] {
            host.udpTransport(host.transport, didReceivePacket: .init(type: type, sequenceNumber: 1,
                timestamp: Date().timeIntervalSince1970, payload: Data()), wasAuthenticated: true, from: endpoint)
        }
        let now = ProcessInfo.processInfo.systemUptime
        XCTAssertNil(host.checkPictureRefresh(at: now + 1))
        let task = try XCTUnwrap(host.checkPictureRefresh(at: now + 3))
        await task.value
        XCTAssertFalse(host.captureManager.isCurrentOutputStream(stream))
        XCTAssertNil(host.checkPictureRefresh(at: now + 6))
        XCTAssertEqual(host.starts, 1)
        XCTAssertEqual(host.sessionKey, key)
        XCTAssertTrue(host.hasActiveClient)
        XCTAssertFalse(host.isCapturePaused)
        await host.stop()
    }

    func testLateKeyframeCancelsQueuedRestart() async throws {
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let host = try streamingHost(stream)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        host.captureTransitions.enqueue { for await _ in gate {} }
        host.udpTransportNeedsMediaRefresh(host.transport)
        let task = try XCTUnwrap(host.checkPictureRefresh(at: ProcessInfo.processInfo.systemUptime + 3))
        host.videoEncoder(host.encoder, didOutput: Data([2]), isKeyFrame: true, timestamp: .zero)
        release.finish()
        await task.value
        XCTAssertTrue(host.captureManager.isCurrentOutputStream(stream))
        XCTAssertEqual(host.starts, 0)
        await host.stop()
    }

    func testClosingViewerCancelsQueuedRestartEvenWhenEndpointIsReused() async throws {
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        defer { withExtendedLifetime(stream) {} }
        let host = try streamingHost(stream)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        host.captureTransitions.enqueue { for await _ in gate {} }
        host.udpTransportNeedsMediaRefresh(host.transport)
        let task = try XCTUnwrap(host.checkPictureRefresh(at: ProcessInfo.processInfo.systemUptime + 3))
        XCTAssertTrue(host.dropClientIfIdle(at: .distantFuture))
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        host.setActiveClient(endpoint: endpoint, connection: nil)
        let replacement = try XCTUnwrap(host.claimCaptureReplacement())
        release.finish()
        await task.value
        await host.captureTransitions.run {}
        XCTAssertEqual(host.starts, 0)
        XCTAssertTrue(host.confirmCaptureStart(replacement.generation))
        await host.stop()
    }

    func testExplicitStopWinsOverQueuedRecovery() async throws {
        let stream = SCStream(filter: SCContentFilter(), configuration: SCStreamConfiguration(), delegate: nil)
        let host = try streamingHost(stream)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        host.captureTransitions.enqueue { for await _ in gate {} }
        host.udpTransportNeedsMediaRefresh(host.transport)
        let task = try XCTUnwrap(host.checkPictureRefresh(at: ProcessInfo.processInfo.systemUptime + 3))
        let error = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userStopped.rawValue)
        let stop = try XCTUnwrap(host.recoverCapture(after: error, from: stream, alreadyStopped: true))
        release.finish()
        await task.value
        await stop.value
        XCTAssertTrue(host.isCapturePaused)
        XCTAssertEqual(host.starts, 0)
        XCTAssertNil(host.checkPictureRefresh(at: .infinity))
        await host.stop()
    }

    func testFirstPictureAndRefreshDeadlinesSurviveRepeatedRequestsAndDeltas() throws {
        let health = HostPictureHealth()
        health.submitted(0, keyFrame: false, pts: nil, at: 0)
        health.started(at: 1)
        health.request(at: 2.9)
        let first = try XCTUnwrap(health.overdue(at: 3))
        XCTAssertNil(health.overdue(at: 4))
        XCTAssertFalse(health.silentAfterPicture)
        health.submitted(1, keyFrame: true, pts: .zero, at: 4)
        XCTAssertFalse(health.stillOverdue(first))
        health.request(at: 5)
        health.sample(status: .complete, pts: .zero, hasSurface: true, at: 6)
        XCTAssertEqual(health.reason(), "No video output from captured surfaces")
        health.submitted(2, keyFrame: false, pts: .zero, at: 6)
        health.submitted(3, keyFrame: false, pts: nil, at: 6)
        XCTAssertEqual(health.reason(), "No sync picture after refresh request")
        let next = try XCTUnwrap(health.overdue(at: 7))
        health.reset()
        XCTAssertFalse(health.stillOverdue(next))
        XCTAssertNil(health.overdue(at: 50))
    }

    func testOnlyFreshIdleWithNoOutstandingSurfaceCanConfirmSequence() {
        let health = HostPictureHealth()
        health.submitted(3, keyFrame: true, pts: .zero, at: 0)
        health.started(at: 1)
        health.sample(status: .idle, pts: .zero, hasSurface: false, at: 2)
        XCTAssertNil(health.overdue(at: 4))
        XCTAssertEqual(health.idleSequence(at: 3), 3)
        XCTAssertNil(health.idleSequence(at: 4))
        let changed = CMTime(value: 5, timescale: 60)
        health.sample(status: .complete, pts: changed, hasSurface: true, at: 4)
        health.sample(status: .idle, pts: changed, hasSurface: false, at: 5)
        health.submitted(4, keyFrame: false, pts: .zero, at: 5)
        XCTAssertNil(health.idleSequence(at: 5))
        health.submitted(5, keyFrame: false, pts: changed, at: 5)
        XCTAssertEqual(health.idleSequence(at: 5), 5)
        for status in [SCFrameStatus.blank, .suspended, .stopped, nil] {
            health.sample(status: status, pts: changed, hasSurface: false, at: 6)
            XCTAssertNil(health.idleSequence(at: 6))
        }
    }

    func testEarlierScanoutCannotConfirmLaterVideoOrTile() {
        var progress = MetalPresentation()
        progress.pictureChanged(sequence: 11)
        let first = progress.current
        var patches = PendingCanvasTiles()
        let tile = TileCodec.Tile(x: 0, y: 0, width: 1, height: 1, bgra: Data(count: 4))
        patches.append(tile, sequence: 12)
        patches.append(tile, sequence: 13)
        progress.pictureChanged(sequence: patches.sequence)
        let pong = IdlePicture.pong(flags: 0, capabilities: 1, idleSequence: 13)
        XCTAssertTrue(progress.confirm(first))
        XCTAssertFalse(IdlePicture.confirms(pong, sequence: progress.displayedSequence))
        XCTAssertTrue(progress.confirm(progress.current))
        XCTAssertTrue(IdlePicture.confirms(pong, sequence: progress.displayedSequence))
    }

    func testStaticViewerStaysLiveUntilProofExpiresThenRequestsBeforeTimeout() {
        let now = Date(timeIntervalSince1970: 100)
        var refresh = ViewerPictureRefresh()
        refresh.displayedSequence = 0x01020304
        let data = IdlePicture.pong(flags: 1, capabilities: 15, idleSequence: refresh.displayedSequence)
        XCTAssertEqual(data, Data([5, 15, 1, 2, 3, 4]))
        let pong = LocalCastPacket(type: .heartbeat, sequenceNumber: 1, timestamp: 100, payload: data)
        refresh.confirmIdle(pong, at: now, live: true)
        XCTAssertEqual(refresh.check(at: now, mediaAge: 120, live: true), .wait)
        XCTAssertEqual(refresh.check(at: now.addingTimeInterval(5), mediaAge: 125, live: true), .request)
        XCTAssertEqual(refresh.check(at: now.addingTimeInterval(6), mediaAge: 126, live: true), .wait)
        XCTAssertEqual(refresh.check(at: now.addingTimeInterval(10), mediaAge: 130, live: true), .timeout)
    }

    func testOldMissingOrWrongPongCannotKeepStaleInputActive() {
        let legacy = IdlePicture.pong(flags: 1, capabilities: 7, idleSequence: nil)
        XCTAssertEqual(legacy, Data([1, 7]))
        XCTAssertFalse(IdlePicture.confirms(legacy, sequence: 1))
        let data = IdlePicture.pong(flags: 0, capabilities: 7, idleSequence: 10)
        XCTAssertFalse(IdlePicture.confirms(Data(data.dropLast()), sequence: 10))
        let pong = LocalCastPacket(type: .heartbeat, sequenceNumber: 1, timestamp: 100, payload: data)
        for (seq, time, live) in [(9, 100.0, true), (10, 103, true), (10, 100, false), (10, 99, true)] {
            var refresh = ViewerPictureRefresh()
            refresh.displayedSequence = UInt32(seq)
            let now = Date(timeIntervalSince1970: time)
            refresh.confirmIdle(pong, at: now, live: live)
            XCTAssertEqual(refresh.check(at: now, mediaAge: 30, live: true), .request)
        }
    }
}
