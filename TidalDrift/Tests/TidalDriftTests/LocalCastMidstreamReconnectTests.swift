import XCTest
import Network
import ScreenCaptureKit
@testable import TidalDrift

final class LocalCastMidstreamReconnectTests: XCTestCase {
    private let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 55123)

    private final class ObservingHost: HostSession {
        var beginCaptureCalls = 0
        var ignoredWhileActiveCalls = 0
        var targetAtBeginCapture: [HostCaptureTarget] = []

        override func beginCaptureForClient() {
            if isCaptureActive {
                ignoredWhileActiveCalls += 1
                return
            }
            beginCaptureCalls += 1
            targetAtBeginCapture.append(captureTarget)
            withCaptureState { captureActive = true }
        }

        override func forceInitialKeyframes() {}
    }

    private final class RecordingEncoder: VideoEncoder {
        private(set) var invalidations = 0
        var switches = 0

        override func invalidate() {
            invalidations += 1
            super.invalidate()
        }

        override func switchToH264() -> Bool {
            switches += 1
            return true
        }
    }

    private func attachAuthenticatedViewer(to host: HostSession) {
        host.isRunning = true
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        host.setActiveClient(endpoint: endpoint, connection: nil)
        host.lastUserActivityDeclaration = .distantFuture
    }

    func test_captureTimeoutUnblocksStalledOperationWithoutBlockingQueue() async {
        let fast = await ScreenCaptureManager.runWithTimeout(1.0) {}
        if case .completed = fast {} else { XCTFail("Expected fast operation to complete") }

        enum SampleError: Error { case boom }
        let failed = await ScreenCaptureManager.runWithTimeout(1.0) { throw SampleError.boom }
        if case .failed = failed {} else { XCTFail("Expected throwing operation to return .failed") }

        let queue = CaptureTransitionQueue()
        let (never, releaseNever) = AsyncStream<Void>.makeStream()
        defer { releaseNever.finish() }

        var timedOut = false
        queue.enqueue {
            let outcome = await ScreenCaptureManager.runWithTimeout(0.05) {
                for await _ in never {}
            }
            if case .timedOut = outcome { timedOut = true }
        }

        var ranAfterTimeout = false
        await queue.run {
            ranAfterTimeout = true
        }

        XCTAssertTrue(timedOut, "A stalled ScreenCaptureKit call must time out instead of hanging")
        XCTAssertTrue(ranAfterTimeout, "Subsequent queued capture transitions must still execute")
    }

    func test_valueTimeoutAndQueueDrainReturnPromptlyWhenStalled() async {
        let valueOutcome = await ScreenCaptureManager.runWithTimeout(1.0) { 42 }
        if case .completed(let value) = valueOutcome {
            XCTAssertEqual(value, 42)
        } else {
            XCTFail("Expected value timeout helper to return completed value")
        }

        let (never, releaseNever) = AsyncStream<Void>.makeStream()
        defer { releaseNever.finish() }
        let timedOutValue: ScreenCaptureManager.TimedValueOutcome<Int> = await ScreenCaptureManager.runWithTimeout(0.05) {
            for await _ in never {}
            return 7
        }
        if case .timedOut = timedOutValue {} else {
            XCTFail("Expected stalled value operation to time out")
        }

        let blockedQueue = DispatchQueue(label: "com.tidaldrift.tests.blocked-capture-queue")
        let entered = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)
        blockedQueue.async {
            entered.signal()
            unblock.wait()
        }
        entered.wait()
        let drainedWhileBlocked = await ScreenCaptureManager.drainQueue(blockedQueue, timeout: 0.05)
        XCTAssertFalse(drainedWhileBlocked, "A wedged captureQueue must time out instead of deadlocking stopAndDetach")

        unblock.signal()
        let drainedAfterUnblock = await ScreenCaptureManager.drainQueue(blockedQueue, timeout: 1.0)
        XCTAssertTrue(drainedAfterUnblock)
    }

    func test_hostStopReturnsWithinTimeoutWhenCaptureTransitionQueueIsWedged() async {
        let host = ObservingHost(configuration: .default, password: "test-password")
        attachAuthenticatedViewer(to: host)

        let (never, releaseNever) = AsyncStream<Void>.makeStream()
        defer { releaseNever.finish() }
        host.captureTransitions.enqueue {
            for await _ in never {}
        }

        let start = ProcessInfo.processInfo.systemUptime
        await host.stop(captureTeardownTimeout: 0.08)
        let elapsed = ProcessInfo.processInfo.systemUptime - start

        XCTAssertLessThan(elapsed, 1.5, "HostSession.stop() must not deadlock when captureTransitions is stalled")
        XCTAssertFalse(host.isRunning)
        XCTAssertFalse(host.hasActiveClient)
        XCTAssertEqual(host.transport.boundListenerCount, 0)
    }

    func test_retargetHoldsCaptureSlotDuringTeardownAndStartsOnceWithNewTarget() async {
        let encoder = RecordingEncoder()
        let host = ObservingHost(configuration: .default, password: "test-password", encoder: encoder)
        attachAuthenticatedViewer(to: host)
        host.withCaptureState { host.captureActive = true }

        let (gate, release) = AsyncStream<Void>.makeStream()
        host.captureTransitions.enqueue {
            for await _ in gate {}
        }

        let newTarget = HostCaptureTarget.app(4242, name: "Safari")
        let retargetTask = Task {
            await host.retarget(to: newTarget)
        }

        // Incoming client packets arriving while teardown is queued must see
        // capture still claimed and must not sneak in an extra capture start.
        let heartbeat = LocalCastPacket(
            type: .heartbeat,
            sequenceNumber: 1,
            timestamp: Date().timeIntervalSince1970,
            payload: Data()
        )
        host.udpTransport(host.transport, didReceivePacket: heartbeat, wasAuthenticated: true, from: endpoint)
        XCTAssertEqual(host.beginCaptureCalls, 0)

        release.finish()
        await retargetTask.value

        XCTAssertEqual(host.beginCaptureCalls, 1, "Retarget must start capture exactly once after teardown")
        XCTAssertEqual(host.ignoredWhileActiveCalls, 1, "Heartbeat during teardown must see captureActive still claimed")
        XCTAssertEqual(encoder.invalidations, 1)
        if case .app(let pid, let name) = host.targetAtBeginCapture.first {
            XCTAssertEqual(pid, 4242)
            XCTAssertEqual(name, "Safari")
        } else {
            XCTFail("Expected new capture target before capture restart")
        }
        XCTAssertTrue(host.hasActiveClient)
        XCTAssertEqual(host.authState, .authenticated)
        XCTAssertNotNil(host.sessionKey)
        await host.stop()
    }

    func test_retargetDoesNotRestartCaptureIfViewerDisconnectsDuringTeardown() async {
        let host = ObservingHost(configuration: .default, password: "test-password")
        attachAuthenticatedViewer(to: host)
        host.withCaptureState { host.captureActive = true }

        let (gate, release) = AsyncStream<Void>.makeStream()
        host.captureTransitions.enqueue {
            for await _ in gate {}
        }

        let retargetTask = Task {
            await host.retarget(to: .fullDisplay)
        }

        // Viewer leaves before the queued retarget runs.
        let bye = LocalCastPacket(
            type: .disconnect,
            sequenceNumber: 2,
            timestamp: Date().timeIntervalSince1970,
            payload: Data()
        )
        host.udpTransport(host.transport, didReceivePacket: bye, wasAuthenticated: true, from: endpoint)

        release.finish()
        await retargetTask.value
        await host.captureTransitions.run {}

        XCTAssertEqual(host.beginCaptureCalls, 0)
        XCTAssertFalse(host.hasActiveClient)
        XCTAssertFalse(host.isCaptureActive)
        XCTAssertNil(host.sessionKey)
        XCTAssertEqual(host.authState, .waitingForAuth)
        await host.stop()
    }

    func test_rollbackRetryBypassesBackoffWhilePreservingPauseBudget() {
        let transient = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.internalError.rawValue)
        var policy = CaptureFailurePolicy()

        policy.record(transient, at: 10.0)
        XCTAssertFalse(policy.canStart(at: 10.1), "Normal failure retry waits out backoff")

        policy.allowImmediateRollbackRetry()
        XCTAssertTrue(policy.canStart(at: 10.1), "Settings rollback must restart immediately")

        // Still pauses after 5 failures within 60 seconds.
        for t in [11.0, 12.0, 13.0, 14.0] {
            policy.record(transient, at: t)
            policy.allowImmediateRollbackRetry()
        }
        XCTAssertTrue(policy.isPaused)
        XCTAssertFalse(policy.canStart(at: 14.1), "Rollback must never override a paused failure budget")
    }

    func test_updateRuntimeConfigurationClearsStaleH264FallbackAndPreservesAuth() async throws {
        var config = LocalCastConfiguration()
        config.codec = .hevc
        config.colorMode = .auto
        config.matchViewerDisplay = false
        let encoder = RecordingEncoder()
        let host = ObservingHost(configuration: config, password: "test-password", encoder: encoder)
        attachAuthenticatedViewer(to: host)
        let originalKey = try XCTUnwrap(host.sessionKey?.withUnsafeBytes { Data($0) })

        host.requestH264Fallback()
        await host.captureTransitions.run {}
        XCTAssertEqual(host.effectiveCodec, .h264)

        var updated = config
        updated.colorMode = .highColor10Bit
        updated.matchViewerDisplay = true
        await host.updateRuntimeConfiguration(updated)

        XCTAssertEqual(host.effectiveCodec, .hevc, "Explicit HEVC settings change should clear prior H.264 fallback")
        XCTAssertEqual(host.configuration.colorMode, .highColor10Bit)
        XCTAssertTrue(host.configuration.matchViewerDisplay)
        XCTAssertEqual(host.sessionKey?.withUnsafeBytes { Data($0) }, originalKey)
        XCTAssertEqual(host.authState, .authenticated)
        await host.stop()
    }

    func test_hostStopReleasesAuthClientAndTransportBeforeBlockedCaptureTeardown() async throws {
        let host = ObservingHost(configuration: .default, password: "test-password")
        attachAuthenticatedViewer(to: host)

        let (gate, release) = AsyncStream<Void>.makeStream()
        host.captureTransitions.enqueue {
            for await _ in gate {}
        }

        let stopTask = Task {
            await host.stop()
        }

        // Give stop() a moment to run up to the blocked captureTransitions gate.
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(host.isRunning)
        XCTAssertFalse(host.hasActiveClient)
        XCTAssertNil(host.sessionKey)
        XCTAssertEqual(host.authState, .waitingForAuth)
        XCTAssertEqual(host.transport.boundListenerCount, 0)

        release.finish()
        await stopTask.value
    }

    func test_udpTransportStopAndImmediateRebindOnSamePortSucceeds() async throws {
        let previousTrust = MetalTrust.shared.current
        defer { MetalTrust.shared.update(previousTrust) }

        let loopbackRoute = MetalRoute(
            network: TrustedNetwork(gateway: "127.0.0.1", mac: "02:00:00:00:00:01", mask: "255.0.0.0", vpn: nil),
            source: "127.0.0.1",
            interface: "utun0"
        )
        MetalTrust.shared.update(loopbackRoute)

        let first = UDPTransport(plaintextMode: .protectedHost)
        try await first.startListeningAndWait(port: 0, timeout: 2.0)
        let assignedPort = try XCTUnwrap(first.localPort)
        XCTAssertGreaterThan(assignedPort, 0)
        XCTAssertEqual(first.boundListenerCount, 1)
        XCTAssertFalse(first.isListenerDead)
        await first.stopListeningAndWait(timeout: 2.0)
        XCTAssertEqual(first.boundListenerCount, 0)

        // Rapid stop -> immediate rebind on the exact same UDP port must succeed cleanly.
        for _ in 0..<3 {
            let next = UDPTransport(plaintextMode: .protectedHost)
            try await next.startListeningAndWait(port: assignedPort, timeout: 2.0)
            XCTAssertEqual(next.boundListenerCount, 1)
            XCTAssertEqual(next.localPort, assignedPort)
            XCTAssertFalse(next.isListenerDead)
            await next.stopListeningAndWait(timeout: 2.0)
            XCTAssertEqual(next.boundListenerCount, 0)
        }
    }

    func test_viewerCanResumeViewingRejectsFailedAndStalledPhases() {
        let resumable: [ConnectionPhase] = [.resolving, .connecting, .authenticating, .waking, .waitingForVideo, .streaming, .reconnecting]
        for phase in resumable {
            XCTAssertTrue(
                LocalCastViewerWindowController.canResumeViewing(
                    didCleanup: false,
                    connectionPhase: phase,
                    authError: nil,
                    capturePauseMessage: nil,
                    canRetryPicture: false
                ),
                "Expected \(phase) to be resumable"
            )
        }

        let nonResumable: [ConnectionPhase] = [.disconnected, .videoTimeout, .firewallBlocked, .noRoute, .authFailed]
        for phase in nonResumable {
            XCTAssertFalse(
                LocalCastViewerWindowController.canResumeViewing(
                    didCleanup: false,
                    connectionPhase: phase,
                    authError: nil,
                    capturePauseMessage: nil,
                    canRetryPicture: false
                ),
                "Expected \(phase) to require a fresh viewer session"
            )
        }

        XCTAssertFalse(LocalCastViewerWindowController.canResumeViewing(
            didCleanup: true, connectionPhase: .streaming, authError: nil, capturePauseMessage: nil, canRetryPicture: false
        ))
        XCTAssertFalse(LocalCastViewerWindowController.canResumeViewing(
            didCleanup: false, connectionPhase: .streaming, authError: "Wrong password", capturePauseMessage: nil, canRetryPicture: false
        ))
        XCTAssertFalse(LocalCastViewerWindowController.canResumeViewing(
            didCleanup: false, connectionPhase: .streaming, authError: nil, capturePauseMessage: "Paused", canRetryPicture: false
        ))
        XCTAssertFalse(LocalCastViewerWindowController.canResumeViewing(
            didCleanup: false, connectionPhase: .streaming, authError: nil, capturePauseMessage: nil, canRetryPicture: true
        ))
    }
}
