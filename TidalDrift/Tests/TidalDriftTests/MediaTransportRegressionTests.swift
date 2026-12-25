import XCTest
import Network
@testable import TidalDrift

final class MediaTransportRegressionTests: XCTestCase {
    private final class Receiver: UDPTransportDelegate {
        let transport = UDPTransport()
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 15999)
        let payload: Data
        var sequences: [UInt32] = []
        var losses = 0

        init(bytes: Int = 5000) {
            payload = Data(repeating: 42, count: bytes)
            transport.sessionKey = SessionCrypto.generateSessionKey()
            transport.dropToNewestEnabled = true
            transport.delegate = self
        }

        func datagrams(_ sequence: UInt32, from sender: UDPTransport) throws -> [Data] {
            let packet = LocalCastPacket(type: .videoFrame, sequenceNumber: sequence, timestamp: 1, payload: payload)
            let key = try XCTUnwrap(transport.sessionKey)
            let wire = try XCTUnwrap(SessionCrypto.encrypt(packet.serialize(), using: key))
            return try XCTUnwrap(sender.fragment(wire, droppable: true)).datagrams
        }

        func receive(_ data: Data) {
            transport.handleReceivedData(data, from: endpoint)
        }

        func udpTransport(_ transport: UDPTransport, didReceivePacket packet: LocalCastPacket,
                          wasAuthenticated: Bool, from endpoint: NWEndpoint) {
            XCTAssertTrue(wasAuthenticated)
            XCTAssertEqual(packet.payload, payload)
            sequences.append(packet.sequenceNumber)
        }

        func udpTransportDidLoseFrames(_ transport: UDPTransport) { losses += 1 }
    }

    func testTrailingParityAndDuplicatesDoNotReopenDeliveredVideo() throws {
        let sender = UDPTransport()
        sender.fecEnabled = true
        let receiver = Receiver()
        for sequence in UInt32(1)...140 {
            let frame = try receiver.datagrams(sequence, from: sender)
            XCTAssertEqual(frame.count, 6) // Four data fragments, P and Q.
            frame.forEach(receiver.receive)
            if sequence == 1 { frame.forEach(receiver.receive) }
            receiver.receive(frame[0])
        }
        XCTAssertEqual(receiver.sequences, Array(UInt32(1)...140))
        XCTAssertEqual(receiver.losses, 0)
        XCTAssertEqual(receiver.transport.takeFECRecovered(), 0)
    }

    func testRecoveredDataMayArriveLateAndActualLossStillSignals() throws {
        let sender = UDPTransport()
        sender.fecEnabled = true
        let receiver = Receiver()
        let first = try receiver.datagrams(1, from: sender)
        first.dropFirst(2).forEach(receiver.receive)
        XCTAssertEqual(receiver.sequences, [1])
        XCTAssertEqual(receiver.transport.takeFECRecovered(), 2)
        first.prefix(2).forEach(receiver.receive)
        let lost = try receiver.datagrams(2, from: sender)
        lost.dropFirst(3).forEach(receiver.receive)
        for sequence in UInt32(3)...10 {
            try receiver.datagrams(sequence, from: sender).forEach(receiver.receive)
        }
        XCTAssertEqual(receiver.sequences, [1] + Array(UInt32(3)...10))
        XCTAssertEqual(receiver.losses, 1)
    }

    func testTwoLossesPerBlockAcrossFullAndPartialParityGroups() throws {
        let sender = UDPTransport()
        sender.fecEnabled = true
        let receiver = Receiver(bytes: 1390 * 32 + 5000)
        let frame = try receiver.datagrams(1, from: sender)
        XCTAssertEqual(frame.count, 42) // Two full groups of 18, then four data and two parity.
        // Drop two data fragments from each FEC block (block 0: 0 & 15, block 1: 17 & 30, block 2: 32 & 33).
        let droppedFragments: Set<UInt16> = [0, 15, 17, 30, 32, 33]
        for data in frame {
            let fragmentIndex = (UInt16(data[4]) << 8) | UInt16(data[5])
            if !droppedFragments.contains(fragmentIndex) {
                receiver.receive(data)
            }
        }
        XCTAssertEqual(receiver.sequences, [1])
        XCTAssertEqual(receiver.transport.takeFECRecovered(), 6)
        XCTAssertEqual(receiver.losses, 0)
    }

    func testInterleavedFECSurvivesEightConsecutiveDatagramBurstLoss() throws {
        let sender = UDPTransport()
        sender.fecEnabled = true
        // 4 full blocks (64 data fragments) + 4 P + 4 Q = 72 datagrams.
        let receiver = Receiver(bytes: 1390 * 63 + 800)
        let sampleFrame = try receiver.datagrams(1, from: sender)
        XCTAssertEqual(sampleFrame.count, 72)

        // Verify column-by-column interleaving across the 4-block group:
        // first 4 datagrams must be slot 0 of blocks 0, 1, 2, 3 (indices 0, 16, 32, 48).
        let firstFourIndices = sampleFrame.prefix(4).map { (UInt16($0[4]) << 8) | UInt16($0[5]) }
        XCTAssertEqual(firstFourIndices, [0, 16, 32, 48])

        // Drop 8 consecutive datagrams across data slots, data->P boundary, and P->Q boundary.
        let burstStarts = [0, 7, 24, 56, 60, 64]
        for (offset, start) in burstStarts.enumerated() {
            let sequence = UInt32(offset + 1)
            let frame = try receiver.datagrams(sequence, from: sender)
            let droppedRange = start..<min(start + 8, frame.count)
            for (index, datagram) in frame.enumerated() where !droppedRange.contains(index) {
                receiver.receive(datagram)
            }
        }
        XCTAssertEqual(receiver.sequences, (1...burstStarts.count).map(UInt32.init))
        XCTAssertEqual(receiver.losses, 0)
    }

    func testFinalShortFragmentIsRecoverableSingleAndDoubleLoss() throws {
        let sender = UDPTransport()
        sender.fecEnabled = true
        // 5000 bytes -> 4 data fragments (3x1390 + 1 short final) + P + Q = 6 datagrams.
        // Index 3 is the final short data fragment; 4 is P; 5 is Q (carrying length trailer).
        let receiver = Receiver(bytes: 5000)

        // Single loss: drop only the final short fragment (index 3).
        let single = try receiver.datagrams(1, from: sender)
        XCTAssertEqual(single.count, 6)
        for (i, d) in single.enumerated() where i != 3 { receiver.receive(d) }
        XCTAssertEqual(receiver.sequences, [1])
        XCTAssertEqual(receiver.transport.takeFECRecovered(), 1)
        XCTAssertEqual(receiver.losses, 0)

        // Double loss: drop an earlier fragment (index 1) AND the final short fragment (index 3).
        let doubleLoss = try receiver.datagrams(2, from: sender)
        for (i, d) in doubleLoss.enumerated() where i != 1 && i != 3 { receiver.receive(d) }
        XCTAssertEqual(receiver.sequences, [1, 2])
        XCTAssertEqual(receiver.transport.takeFECRecovered(), 2)
        XCTAssertEqual(receiver.losses, 0)

        // Loss of final fragment AND Q parity (index 3 and index 5): length unknown, must not corrupt.
        let unrecoverable = try receiver.datagrams(3, from: sender)
        for (i, d) in unrecoverable.enumerated() where i != 3 && i != 5 { receiver.receive(d) }
        XCTAssertEqual(receiver.sequences, [1, 2])
    }

    func testNewSessionMayReuseFrameIdentifiers() throws {
        let receiver = Receiver()
        receiver.transport.dropToNewestEnabled = false
        for sequence: UInt32 in [1, 2] {
            let sender = UDPTransport()
            sender.fecEnabled = true
            receiver.transport.sessionKey = SessionCrypto.generateSessionKey()
            let frame = try receiver.datagrams(sequence, from: sender)
            frame.forEach(receiver.receive)
            frame.forEach(receiver.receive)
        }
        XCTAssertEqual(receiver.sequences, [1, 2])
    }

    func testProfileBurstTimingSurvivesOrderingAndLiveProfileSwitches() throws {
        let sender = UDPTransport()
        sender.fecEnabled = false
        func pacing(_ size: Int) throws -> MediaSendScheduler.ProfilePacing {
            try XCTUnwrap(sender.fragment(Data(count: size), droppable: true)).pacing
        }
        XCTAssertEqual(try pacing(10_000), .immediate)
        XCTAssertEqual(try pacing(30_000), .init(batchSize: 16, gapMicros: 700))
        sender.notePacingTelemetry(droppedPerSec: 1)
        XCTAssertEqual(try pacing(30_000), .init(batchSize: 16, gapMicros: 1050))
        sender.setFastLAN(true, jumbo: false)
        XCTAssertEqual(try pacing(30_000), .immediate)
        XCTAssertEqual(try pacing(400_000), .init(batchSize: 64, gapMicros: 250))
        sender.pacingBypassed = true
        XCTAssertEqual(try pacing(400_000), .immediate)
    }

    func testDefaultPacingKeepsSmallDeltasBehindTheWholeKeyframe() {
        let connection = NWConnection(host: "127.0.0.1", port: 15999, using: .udp)
        defer { connection.cancel() }
        let finished = expectation(description: "Delta arrived")
        var batches: [[UInt8]] = []
        let scheduler = MediaSendScheduler(settings: .init(), isReady: { _ in true }, send: { batch, _ in
            batches.append(batch.map { $0[0] })
            if batch.first?.first == 2 { finished.fulfill() }
        }, dropped: { XCTFail("Unexpected drop") }, recover: { XCTFail("Unexpected recovery") })
        scheduler.enqueue(Array(repeating: Data([1]), count: 33), on: connection, kind: .keyFrame,
                          pacing: .init(batchSize: 16, gapMicros: 700))
        scheduler.enqueue([Data([2])], on: connection)
        wait(for: [finished], timeout: 3)
        scheduler.stop()
        XCTAssertEqual(batches.map(\.count), [16, 16, 1, 1])
        XCTAssertEqual(batches.flatMap { $0 }, Array(repeating: 1, count: 33) + [2])
    }

    func testRefinementsYieldToVideoAndSkipWithoutDemandingAKeyframe() {
        let connection = NWConnection(host: "127.0.0.1", port: 15999, using: .udp)
        defer { connection.cancel() }
        let ready = DispatchSemaphore(value: 0)
        let finished = expectation(description: "Patch completed after the video")
        var sent: [UInt8] = []
        var drops = 0
        let scheduler = MediaSendScheduler(settings: .init(), isReady: { _ in true }, send: { batch, _ in
            sent += batch.map { $0[0] }
            if sent.count == 1 { XCTAssertEqual(ready.wait(timeout: .now() + 2), .success) }
            if sent.count == 4 { finished.fulfill() }
        }, dropped: { drops += 1 }, recover: { XCTFail("A skipped refinement must not force a keyframe") })
        scheduler.enqueue(Array(repeating: Data([1]), count: 3), on: connection, kind: .refinement,
                          pacing: .init(batchSize: 1, gapMicros: 700))
        scheduler.enqueue([Data([2])], on: connection, kind: .refinement)
        scheduler.enqueue([Data([3])], on: connection)
        scheduler.enqueue([Data([4])], on: connection, kind: .refinement)
        ready.signal()
        wait(for: [finished], timeout: 3)
        scheduler.stop()
        XCTAssertEqual(sent, [1, 3, 1, 1])
        XCTAssertEqual(drops, 2)
    }
}
