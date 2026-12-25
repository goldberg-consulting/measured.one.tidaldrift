import XCTest
import Network
@testable import TidalDrift

final class HostAccessTests: XCTestCase {
    private let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5904)
    private let otherEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5905)
    private let controls: [LocalCastPacket.PacketType] = [
        .inputEvent, .appListRequest, .streamAppRequest, .windowResize, .focusAppRequest,
        .isolateAppRequest, .restoreAppsRequest, .qualityUpdate, .clipboardUpdate, .stats,
        .requestH264, .mediaFeedback, .displayProfile, .mtuProbe
    ]

    func testCommandsRequireBothAnActiveSessionAndAuthenticatedTransport() {
        for type in controls {
            for state in [HostAccess.pairing, .viewOnly, .authenticated] {
                XCTAssertFalse(state.allows(type, authenticated: false), "\(state): \(type)")
                XCTAssertEqual(state.allows(type, authenticated: true), state == .authenticated, "\(state): \(type)")
            }
            XCTAssertFalse(LocalCastPlaintextMode.viewer.allows(type))
        }
        XCTAssertTrue(HostAccess.pairing.allows(.authComplete, authenticated: false))
        XCTAssertFalse(HostAccess.authenticated.allows(.authComplete, authenticated: true))
        XCTAssertFalse(HostAccess.authenticated.allows(.disconnect, authenticated: false))
        XCTAssertFalse(HostAccess.viewOnly.allows(.authRequest, authenticated: false))
        XCTAssertEqual(HostAccess.pairing.capabilities(accessibility: true), 0x20)
        XCTAssertEqual(HostAccess.viewOnly.capabilities(accessibility: true), 0x10)
        XCTAssertEqual(HostAccess.authenticated.capabilities(accessibility: true), 0x0f)
        XCTAssertEqual(HostAccess.authenticated.capabilities(accessibility: false), 0x0e)
    }

    func testOnlyExplicitViewOnlyHostingCanSendClearMedia() {
        for type in [LocalCastPacket.PacketType.videoFrame, .tileUpdate] {
            XCTAssertTrue(LocalCastPlaintextMode.viewOnlyHost.allows(type))
            XCTAssertFalse(LocalCastPlaintextMode.protectedHost.allows(type))
            XCTAssertFalse(LocalCastPlaintextMode.viewer.allows(type))
        }
        for type in [LocalCastPacket.PacketType.clipboardUpdate, .clipboardFetchRequest, .clipboardActionResult,
                     .appListResponse, .authSuccess] {
            XCTAssertFalse(LocalCastPlaintextMode.protectedHost.allows(type))
            XCTAssertFalse(LocalCastPlaintextMode.viewOnlyHost.allows(type))
        }
        XCTAssertTrue(LocalCastPlaintextMode.protectedHost.allows(.authChallenge))
        XCTAssertTrue(LocalCastPlaintextMode.viewer.allows(.authComplete))
    }

    func testKeylessCommandsCannotClaimAViewerOrTriggerCapture() {
        var config = LocalCastConfiguration()
        config.requireAuthentication = false
        let host = TestHost(configuration: config)
        host.isRunning = true
        for type in controls {
            host.udpTransport(host.transport, didReceivePacket: packet(type), wasAuthenticated: false, from: endpoint)
        }
        XCTAssertFalse(host.hasActiveClient)
        XCTAssertEqual(host.starts, 0)
        host.udpTransport(host.transport, didReceivePacket: packet(.keyframeRequest), wasAuthenticated: false, from: endpoint)
        XCTAssertTrue(host.hasActiveClient)
        XCTAssertEqual(host.starts, 1)
        XCTAssertNil(host.clipboardEngine)
        host.udpTransport(host.transport, didReceivePacket: packet(.disconnect), wasAuthenticated: false, from: otherEndpoint)
        XCTAssertTrue(host.hasActiveClient)
        host.udpTransport(host.transport, didReceivePacket: packet(.disconnect), wasAuthenticated: false, from: endpoint)
        XCTAssertFalse(host.hasActiveClient)
    }

    func testReplayCannotMoveAnAuthenticatedConnectionOrDowngradeIt() {
        let host = TestHost(configuration: .default, password: "test")
        host.isRunning = true
        host.lastUserActivityDeclaration = .distantFuture
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        host.setActiveClient(endpoint: endpoint, connection: nil)
        let update = packet(.keyframeRequest, time: 4)
        host.udpTransport(host.transport, didReceivePacket: update, wasAuthenticated: true, from: endpoint)
        host.udpTransport(host.transport, didReceivePacket: update, wasAuthenticated: true, from: otherEndpoint)
        XCTAssertEqual(host.clientEndpoint, endpoint)
        XCTAssertEqual(host.starts, 1)
        host.udpTransport(host.transport, didReceivePacket: packet(.keyframeRequest, time: 5),
                          wasAuthenticated: true, from: otherEndpoint)
        XCTAssertEqual(host.clientEndpoint, otherEndpoint)
        host.udpTransport(host.transport, didReceivePacket: update, wasAuthenticated: true, from: endpoint)
        XCTAssertEqual(host.clientEndpoint, otherEndpoint, "A port change must preserve replay history")
        host.udpTransport(host.transport, didReceivePacket: packet(.disconnect), wasAuthenticated: false, from: otherEndpoint)
        XCTAssertTrue(host.hasActiveClient)
        XCTAssertEqual(host.starts, 2)
        host.udpTransport(host.transport, didReceivePacket: packet(.disconnect), wasAuthenticated: true, from: otherEndpoint)
        XCTAssertFalse(host.hasActiveClient)
    }

    func testProofBoundToPendingEndpointAttemptAndLifetime() throws {
        let request = SessionCrypto.authRequestPayload(nonce: SessionCrypto.generateNonce(), version: .current)
        let pending = try XCTUnwrap(HostPairing(request: request, password: "test", from: endpoint, now: 4))
        let proof = try XCTUnwrap(SessionCrypto.encrypt(Data("AUTH-OK".utf8), using: pending.key))
        XCTAssertTrue(pending.verifies(proof))
        XCTAssertTrue(pending.isCurrent(for: endpoint, now: 10))
        XCTAssertFalse(pending.isCurrent(for: otherEndpoint, now: 10))
        XCTAssertFalse(pending.isCurrent(for: endpoint, now: 20))
        XCTAssertFalse(pending.verifies(Data()))
        let replacement = try XCTUnwrap(HostPairing(request: request, password: "test", from: endpoint))
        XCTAssertFalse(replacement.verifies(proof))
    }

    func testReplayWindowAcceptsReorderingAndRejectsExpiredCopies() {
        var window = HostReplayWindow(capacity: 3)
        XCTAssertTrue(window.admit(packet(.inputEvent, time: 1)))
        XCTAssertFalse(window.admit(packet(.inputEvent, time: 1)))
        XCTAssertTrue(window.admit(packet(.clipboardUpdate, time: 3)))
        XCTAssertTrue(window.admit(packet(.qualityUpdate, time: 2)))
        XCTAssertFalse(window.admit(packet(.qualityUpdate, time: 2)))
        XCTAssertTrue(window.admit(packet(.clipboardUpdate, time: 4)))
        XCTAssertFalse(window.admit(packet(.inputEvent, time: 1)))
        XCTAssertFalse(window.admit(packet(.inputEvent, time: .nan)))
        XCTAssertTrue(window.admit(packet(.requestH264, time: 4)))
    }

    func testCodecFallbackStaysWithAuthenticatedSessionAndNeverPersists() async {
        var config = LocalCastConfiguration()
        config.codec = .hevc
        let encoder = TestEncoder()
        let host = TestHost(configuration: config, password: "test", encoder: encoder)
        host.isRunning = true
        host.setActiveClient(endpoint: endpoint, connection: nil)
        host.requestH264Fallback()
        await host.captureTransitions.run {}
        XCTAssertEqual(encoder.switches, 0)

        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        host.requestH264Fallback()
        host.requestH264Fallback()
        await host.captureTransitions.run {}
        XCTAssertEqual(encoder.switches, 1)
        XCTAssertEqual(host.effectiveCodec, .h264)
        XCTAssertEqual(host.configuration.codec, .hevc)
        host.udpTransport(host.transport, didReceivePacket: packet(.disconnect), wasAuthenticated: true, from: endpoint)
        XCTAssertEqual(host.effectiveCodec, .hevc)
        XCTAssertNil(host.sessionKey)
        XCTAssertEqual(host.authState, .waitingForAuth)
    }

    private func packet(_ type: LocalCastPacket.PacketType, time: TimeInterval = 0) -> LocalCastPacket {
        .init(type: type, sequenceNumber: 0, timestamp: time, payload: Data())
    }

    private final class TestHost: HostSession {
        var starts = 0
        override func beginCaptureForClient() { starts += 1 }
        override func forceInitialKeyframes() {}
    }

    private final class TestEncoder: VideoEncoder {
        var switches = 0
        override func switchToH264() -> Bool {
            switches += 1
            return true
        }
    }
}
