import XCTest
import Network
@testable import TidalDrift

final class ViewerPipelineTests: XCTestCase {
    func testNoFalseAlarmsOnStaticDesktopOrWhenHidden() {
        var watch = PictureWatchdog()
        XCTAssertNil(watch.check(at: 60, paused: false, canChangeCodec: true))
        watch.received(at: 61)
        watch.producedPicture()
        XCTAssertNil(watch.check(at: 90, paused: true, canChangeCodec: true))
        XCTAssertNil(watch.check(at: 91, paused: false, canChangeCodec: true))
        watch.presented()
        XCTAssertNil(watch.check(at: 1000, paused: false, canChangeCodec: true))
    }

    func testPacketsAloneCannotResetDecoderRecovery() {
        var watch = PictureWatchdog()
        watch.received(at: 0)
        watch.received(at: 1)
        XCTAssertEqual(watch.check(at: 2, paused: false, canChangeCodec: true), .keyframe)
        watch.received(at: 3)
        XCTAssertEqual(watch.check(at: 4, paused: false, canChangeCodec: true), .resetDecoder)
        XCTAssertEqual(watch.check(at: 6, paused: false, canChangeCodec: true), .requestH264)
        XCTAssertNil(watch.check(at: 8, paused: false, canChangeCodec: true))
        XCTAssertEqual(watch.check(at: 10, paused: false, canChangeCodec: true), .stalled)
        XCTAssertNil(watch.check(at: 20, paused: false, canChangeCodec: true))
        watch.presented()
        watch.received(at: 21)
        XCTAssertEqual(watch.check(at: 23, paused: false, canChangeCodec: true), .keyframe)
        XCTAssertEqual(watch.check(at: 25, paused: false, canChangeCodec: true), .resetDecoder)
        XCTAssertEqual(watch.check(at: 27, paused: false, canChangeCodec: true), .resetDecoder)
    }

    func testPresentationStallRetriesMetalBeforeChangingTheDecoder() {
        var watch = PictureWatchdog()
        watch.received(at: 0)
        watch.producedPicture()
        XCTAssertEqual(watch.check(at: 2, paused: false, canChangeCodec: true), .redraw)
        XCTAssertEqual(watch.check(at: 4, paused: false, canChangeCodec: true), .resetRenderer)
        watch.producedPicture()
        XCTAssertEqual(watch.check(at: 6, paused: false, canChangeCodec: true), .resetRenderer)
        watch.presented()
        XCTAssertNil(watch.check(at: 15, paused: false, canChangeCodec: true))
    }

    func testNoCodecRequestWithoutControl() {
        var watch = PictureWatchdog()
        watch.received(at: 0)
        for tick in 1...10 {
            XCTAssertNotEqual(watch.check(at: Double(tick) * 2, paused: false, canChangeCodec: false), .requestH264)
        }
    }

    func testMediaRequiresTheCurrentEndpointAndEpochAndBoundsOutstandingBytes() {
        let input = ViewerMediaInput()
        let host = NWEndpoint.hostPort(host: "192.0.2.1", port: 5904)
        let other = NWEndpoint.hostPort(host: "192.0.2.2", port: 5904)
        XCTAssertEqual(input.admit(from: host, authenticated: false, size: 100), .rejected)
        input.reset(.authenticated, endpoint: host)
        XCTAssertEqual(input.admit(from: host, authenticated: false, size: 100), .rejected)
        XCTAssertEqual(input.admit(from: other, authenticated: true, size: 100), .rejected)
        guard case .accepted(let epoch) = input.admit(from: host, authenticated: true, size: 32 << 20) else {
            return XCTFail("Valid media was rejected")
        }
        XCTAssertEqual(input.admit(from: host, authenticated: true, size: 1), .overloaded)
        XCTAssertTrue(input.isCurrent(epoch))
        input.reset(.viewOnly, endpoint: host)
        XCTAssertFalse(input.isCurrent(epoch))
        input.finish(size: 32 << 20)
        for _ in 0..<16 {
            guard case .accepted = input.admit(from: host, authenticated: false, size: 1) else {
                return XCTFail("Valid view-only media was rejected")
            }
        }
        XCTAssertEqual(input.admit(from: host, authenticated: false, size: 1), .overloaded)
    }

    private final class RecordingTransport: UDPTransport {
        var sent: [LocalCastPacket] = []
        override func send(packet: LocalCastPacket, to endpoint: NWEndpoint, forcePlaintext: Bool = false,
                           isKeyFrame: Bool = false) { sent.append(packet) }
    }

    private let device = DiscoveredDevice(name: "Viewer test", hostname: "", ipAddress: "192.0.2.9")
    private var endpoint: NWEndpoint {
        .hostPort(host: .init(device.ipAddress), port: .init(rawValue: LocalCastConfiguration.hostPort)!)
    }

    @MainActor
    func testPlaintextPacketsDoNotEnableControlOrProduceAConnectedViewer() async throws {
        let wire = RecordingTransport()
        let session = ClientSession(device: device, transport: wire, eligibleAddresses: { $0 })
        try await session.connect()
        defer { session.disconnect() }
        for (type, payload) in [(LocalCastPacket.PacketType.heartbeat, Data([0, 15])),
                                (.videoFrame, Data([0, 1])), (.authSuccess, Data())] {
            session.udpTransport(wire, didReceivePacket: .init(type: type, sequenceNumber: 1,
                timestamp: 0, payload: payload), wasAuthenticated: false, from: endpoint)
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(session.isConnected)
        XCTAssertFalse(session.authenticated)
        XCTAssertFalse(session.remoteSupportsDrops)
        session.sendInput(.keyDown(keyCode: 1, modifiers: 0))
        session.requestAppList()
        session.requestStreamFullDisplay()
        session.sendWindowResize(width: 500, height: 600)
        XCTAssertTrue(wire.sent.allSatisfy { [.heartbeat, .keyframeRequest].contains($0.type) })
    }

    @MainActor
    func testPasswordRequiredPongAndWrongPasswordCanRetryInPlace() async throws {
        let wire = RecordingTransport()
        let session = ClientSession(device: device, transport: wire, eligibleAddresses: { $0 })
        try await session.connect()
        defer { session.disconnect() }
        let needed = expectation(description: "password requested")
        session.onAuthenticationFailed = { needed.fulfill() }
        session.udpTransport(wire, didReceivePacket: .init(type: .heartbeat, sequenceNumber: 1,
            timestamp: 0, payload: Data([0, HostAccess.requiresPasswordFlag])), wasAuthenticated: false, from: endpoint)
        await fulfillment(of: [needed], timeout: 1)
        let rejected = expectation(description: "password rejected")
        session.onAuthenticationFailed = { rejected.fulfill() }
        session.retryAuthentication(password: "incorrect")
        let first = try XCTUnwrap(wire.sent.last)
        XCTAssertEqual(first.type, .authRequest)
        let challenge = try XCTUnwrap(HostPairing(request: first.payload, password: "correct", from: endpoint))
        let oldReply = LocalCastPacket(type: .authChallenge, sequenceNumber: 0, timestamp: 0, payload: challenge.payload)
        session.udpTransport(wire, didReceivePacket: oldReply, wasAuthenticated: false, from: endpoint)
        await fulfillment(of: [rejected], timeout: 5)
        XCTAssertNil(wire.sessionKey)
        session.retryAuthentication(password: "correct")
        let second = try XCTUnwrap(wire.sent.last)
        XCTAssertNotEqual(first.payload, second.payload)
        let fresh = try XCTUnwrap(HostPairing(request: second.payload, password: "correct", from: endpoint))
        session.udpTransport(wire, didReceivePacket: oldReply, wasAuthenticated: false, from: endpoint)
        session.udpTransport(wire, didReceivePacket: .init(type: .authChallenge, sequenceNumber: 0,
            timestamp: 0, payload: fresh.payload), wasAuthenticated: false, from: endpoint)
        for _ in 0..<100 where wire.sessionKey == nil { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(fresh.verifies(try XCTUnwrap(wire.sent.last(where: { $0.type == .authComplete })).payload))
        XCTAssertFalse(session.authenticated)
        let confirmed = expectation(description: "host confirmed")
        session.onAuthenticated = { confirmed.fulfill() }
        session.udpTransport(wire, didReceivePacket: .init(type: .authSuccess, sequenceNumber: 0,
            timestamp: 0, payload: Data("AUTH-SUCCESS".utf8)), wasAuthenticated: true, from: endpoint)
        await fulfillment(of: [confirmed], timeout: 1)
        XCTAssertTrue(session.authenticated)
        XCTAssertFalse(session.isConnected, "A handshake does not confirm a displayed picture")
        XCTAssertFalse(session.canControl)
    }
}
