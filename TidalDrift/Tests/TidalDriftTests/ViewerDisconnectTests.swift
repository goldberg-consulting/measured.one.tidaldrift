import CryptoKit
import Network
import XCTest
@testable import TidalDrift

final class ViewerDisconnectTests: XCTestCase {
    private static let bye = LocalCastPacket(type: .disconnect, sequenceNumber: 0, timestamp: 12, payload: Data())

    /// A deterministic send queue. Network.framework can complete the local
    /// send even if the datagram is later lost. Model those events separately.
    private final class Socket {
        var datagrams = [Data]()
        var completions = [() -> Void]()
        var timers = [Int: () -> Void]()
        var cancellations = 0

        func disconnect(key: SymmetricKey?) throws {
            let drain = try XCTUnwrap(ViewerDisconnectDrain(packet: ViewerDisconnectTests.bye, key: key,
                send: { data, completed in
                    self.datagrams.append(data)
                    self.completions.append(completed)
                }, cancel: { self.cancellations += 1 }))
            drain.start { delay, action in self.timers[delay] = action }
            // No viewer, session or caller retains the drain after this method.
        }

        func fire(at delay: Int) throws {
            let action = try XCTUnwrap(timers.removeValue(forKey: delay))
            action()
        }
    }

    private final class Host: UDPTransportDelegate {
        var accepted = [LocalCastPacket]()
        var replay = HostReplayWindow()
        func udpTransport(_ transport: UDPTransport, didReceivePacket packet: LocalCastPacket,
                          wasAuthenticated: Bool, from endpoint: NWEndpoint) {
            XCTAssertTrue(wasAuthenticated)
            if replay.admit(packet) { accepted.append(packet) }
        }
    }

    func testLostFirstDatagramStillDeliversOneAuthenticatedDisconnect() throws {
        let socket = Socket()
        let host = Host()
        let receiver = UDPTransport(plaintextMode: .protectedHost)
        receiver.delegate = host
        receiver.sessionKey = SessionCrypto.generateSessionKey()
        try socket.disconnect(key: receiver.sessionKey)
        XCTAssertEqual(socket.datagrams.count, 1)
        try XCTUnwrap(socket.completions.first)() // Locally processed, lost on the link.
        XCTAssertEqual(socket.cancellations, 0)

        let peer = NWEndpoint.hostPort(host: "127.0.0.1", port: 55555)
        for delay in [20, 50] {
            try socket.fire(at: delay)
            let datagram = try XCTUnwrap(socket.datagrams.last)
            XCTAssertEqual(datagram, socket.datagrams.first)
            receiver.handleReceivedData(datagram, from: peer)
        }
        XCTAssertEqual(socket.datagrams.count, 3)
        XCTAssertEqual(host.accepted.map { $0.serialize() }, [Self.bye.serialize()])
        XCTAssertEqual(socket.cancellations, 0)
        socket.completions[2]()
        XCTAssertEqual(socket.cancellations, 0)
        socket.completions[1]()
        XCTAssertEqual(socket.cancellations, 1)
        try socket.fire(at: 150)
        XCTAssertEqual(socket.cancellations, 1)
    }

    func testMissingCompletionsTimeOutAndLateCallbacksAreInert() throws {
        let socket = Socket()
        try socket.disconnect(key: SessionCrypto.generateSessionKey())
        try socket.fire(at: 20)
        try socket.fire(at: 50)
        XCTAssertEqual(socket.cancellations, 0)
        try socket.fire(at: 150)
        XCTAssertEqual(socket.cancellations, 1)
        socket.completions.forEach { $0() }
        XCTAssertEqual(socket.cancellations, 1)
    }

    func testKeylessViewerNeverRetriesAPreviousDeparture() throws {
        let socket = Socket()
        try socket.disconnect(key: nil)
        XCTAssertEqual(socket.datagrams.count, 1)
        XCTAssertEqual(Array(socket.timers.keys), [150])
        let payload = Data(try XCTUnwrap(socket.datagrams.first).dropFirst(10))
        XCTAssertEqual(SessionCrypto.unwrapPlaintext(payload), Self.bye.serialize())
        try XCTUnwrap(socket.completions.first)()
        XCTAssertEqual(socket.cancellations, 1)
        try socket.fire(at: 150)
        XCTAssertEqual(socket.datagrams.count, 1)
        XCTAssertEqual(socket.cancellations, 1)
    }

    // MARK: Manual reconnect

    private let peer = DiscoveredDevice(name: "Studio", hostname: "studio.local", ipAddress: "192.168.1.30",
                                        services: [.localCast])

    func testDisconnectCauses() {
        XCTAssertEqual(ViewerDisconnectCause.afterRecovery(hasTrustedNetwork: true), .recoveryAbandoned)
        XCTAssertEqual(ViewerDisconnectCause.afterRecovery(hasTrustedNetwork: false), .networkUnavailable)
        func deadline(_ elapsed: TimeInterval = 61, heartbeat: Bool = false, auth: Bool = false,
                      wasLive: Bool = false) -> ViewerDisconnectCause? {
            .afterDeadline(elapsed: elapsed, isConnected: false, hasHeartbeat: heartbeat,
                           hasAuthError: auth, hasBeenConnected: wasLive)
        }
        XCTAssertEqual(deadline(), .noResponse)
        XCTAssertNil(deadline(30))
        XCTAssertNil(deadline(heartbeat: true))
        XCTAssertNil(deadline(auth: true))
        XCTAssertNil(deadline(wasLive: true))
        XCTAssertTrue(ViewerDisconnectCause.recoveryAbandoned.message(hostName: "Studio").contains("Studio"))
    }

    func testReconnectOfferedOnlyAfterGivingUp() {
        let session = ClientSession(device: peer)
        session.connectionPhase = .reconnecting
        XCTAssertNil(session.reconnectableCause)
        session.disconnectCause = .recoveryAbandoned
        XCTAssertNil(session.reconnectableCause)
        session.connectionPhase = .disconnected
        XCTAssertEqual(session.reconnectableCause, .recoveryAbandoned)

        session.disconnectCause = .noResponse
        session.connectionPhase = .firewallBlocked
        XCTAssertEqual(session.reconnectableCause, .noResponse)
        session.connectionPhase = .waitingForVideo
        XCTAssertNil(session.reconnectableCause, "A late answer from the host withdraws Reconnect")

        let closed = ClientSession(device: peer)
        closed.disconnect()
        XCTAssertNil(closed.reconnectableCause)
    }

    @MainActor
    private final class Harness {
        var connects: [DiscoveredDevice] = []
        var closed = false
        var detachedFailures = 0
        var preflightError: Error?
        var connectError: Error?
        var closesOnConnect = true

        func controller(_ device: DiscoveredDevice) -> ViewerReconnectController {
            ViewerReconnectController(device: device, environment: .init(
                preflight: { if let error = self.preflightError { throw error } },
                resolve: { $0 },
                connect: { device in
                    self.connects.append(device)
                    if self.closesOnConnect { self.closed = true }
                    if let error = self.connectError { throw error }
                },
                isClosed: { self.closed },
                close: { self.closed = true },
                reportDetachedFailure: { _, _ in self.detachedFailures += 1 }
            ))
        }
    }

    @MainActor
    func testReconnectOpensOneSession() async {
        let harness = Harness()
        harness.closesOnConnect = false
        let controller = harness.controller(peer)
        let first = controller.reconnect()
        XCTAssertTrue(controller.isReconnecting)
        XCTAssertNil(controller.reconnect())
        await first?.value
        XCTAssertNil(controller.reconnect())
        XCTAssertEqual(harness.connects.map(\.id), [peer.id])
        XCTAssertTrue(harness.closed)
    }

    @MainActor
    func testReconnectFailures() async {
        let harness = Harness()
        let controller = harness.controller(peer)
        harness.preflightError = LocalCastError.connectionFailed("blocked")
        await controller.reconnect()?.value
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertTrue(harness.connects.isEmpty)
        XCTAssertFalse(harness.closed)

        harness.preflightError = nil
        harness.connectError = LocalCastError.hostNotReady
        await controller.reconnect()?.value
        XCTAssertEqual(harness.connects.count, 1)
        XCTAssertEqual(harness.detachedFailures, 1)
        XCTAssertFalse(controller.isReconnecting)
    }

    @MainActor
    func testClosingBeforeConnectCancelsReconnect() async {
        let harness = Harness()
        let controller = harness.controller(peer)
        let task = controller.reconnect()
        controller.close()
        await task?.value
        XCTAssertTrue(harness.connects.isEmpty)
    }

    func testReconnectUsesCurrentAddress() {
        let moved = DiscoveredDevice(name: "Studio", hostname: "studio.local", ipAddress: "192.168.1.44",
                                     services: [.localCast])
        XCTAssertEqual(ViewerReconnectController.currentDevice(for: peer, in: [moved]).ipAddress, "192.168.1.44")
        XCTAssertEqual(ViewerReconnectController.currentDevice(for: peer, in: []).ipAddress, "192.168.1.30")
    }
}
