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
}
