import XCTest
@testable import TidalDrift

final class MediaReorderBufferTests: XCTestCase {
    private let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
    private var window = MediaReorderBuffer.Window()

    private func video(_ sequence: UInt32, header: UInt8 = 0x41) -> LocalCastPacket {
        LocalCastPacket(type: .videoFrame, sequenceNumber: sequence, timestamp: 0,
                        payload: Data([0, 0, 0, 1, header, 1]))
    }

    private func tile(_ sequence: UInt32) -> LocalCastPacket {
        LocalCastPacket(type: .tileUpdate, sequenceNumber: sequence, timestamp: 0, payload: Data([1]))
    }

    private func begin(_ sequence: UInt32) {
        window.insert(video(sequence, header: 0x67), at: start)
        XCTAssertEqual(window.pop(at: start)?.packet.sequenceNumber, sequence)
        XCTAssertNil(window.deadline)
    }

    func testInitialKeyframeOvertakenByTileAndDeltaRestoresDecodeOrder() {
        window.insert(tile(92), at: start)
        window.insert(video(91), at: start)
        XCTAssertNil(window.pop(at: start))
        window.insert(video(90, header: 0x40), at: start)
        for sequence: UInt32 in [90, 91, 92] {
            let next = window.pop(at: start)
            XCTAssertEqual(next?.packet.sequenceNumber, sequence)
            XCTAssertEqual(next?.gapBefore, false)
        }
        XCTAssertNil(window.deadline)
    }

    func testFreshKeyframeSupersedesPendingOlderUpdates() {
        window.insert(tile(7), at: start)
        window.insert(video(10, header: 0x67), at: start)
        XCTAssertEqual(window.pop(at: start)?.packet.sequenceNumber, 10)
        XCTAssertNil(window.deadline)
    }

    func testMissingInitialKeyframeSignalsOneGapAndIgnoresControlPackets() {
        window.insert(LocalCastPacket(type: .heartbeat, sequenceNumber: 32, timestamp: 0, payload: Data()), at: start)
        XCTAssertNil(window.deadline)
        window.insert(video(0), at: start)
        window.insert(tile(.max), at: start)
        let deadline = start + .milliseconds(30)
        let first = window.pop(at: deadline)
        XCTAssertEqual(first?.packet.sequenceNumber, .max)
        XCTAssertEqual(first?.gapBefore, true)
        let second = window.pop(at: deadline)
        XCTAssertEqual(second?.packet.sequenceNumber, 0)
        XCTAssertEqual(second?.gapBefore, false)
        XCTAssertNil(window.deadline)
    }

    func testDuplicateAndLatePacketsCannotRewindTheDecoderOrExtendDeadline() {
        begin(10)
        window.insert(video(12), at: start)
        window.insert(video(12), at: start + .milliseconds(25))
        XCTAssertNil(window.pop(at: start + .milliseconds(29)))
        let next = window.pop(at: start + .milliseconds(30))
        XCTAssertEqual(next?.packet.sequenceNumber, 12)
        XCTAssertEqual(next?.gapBefore, true)
        window.insert(video(11), at: start + .milliseconds(33))
        window.insert(video(12), at: start + .milliseconds(34))
        XCTAssertNil(window.deadline)
    }

    func testReorderAcrossWrapAfterALossKeepsIntactRun() {
        begin(.max - 2)
        window.insert(tile(0), at: start)
        window.insert(video(.max), at: start + .milliseconds(25))
        let deadline = start + .milliseconds(30)
        let repaired = window.pop(at: deadline)
        XCTAssertEqual(repaired?.packet.sequenceNumber, .max)
        XCTAssertEqual(repaired?.gapBefore, true)
        let next = window.pop(at: deadline)
        XCTAssertEqual(next?.packet.sequenceNumber, 0)
        XCTAssertEqual(next?.gapBefore, false)
        window.insert(video(.max), at: deadline)
        XCTAssertNil(window.deadline)
    }

    func testMissingSequenceFilledBeforeDeadlineFlushesContiguousFramesOnly() {
        begin(30)
        window.insert(video(34), at: start)
        window.insert(tile(32), at: start)
        XCTAssertNil(window.pop(at: start))
        window.insert(video(31), at: start)
        XCTAssertEqual(window.pop(at: start)?.packet.sequenceNumber, 31)
        XCTAssertEqual(window.pop(at: start)?.packet.sequenceNumber, 32)
        XCTAssertNil(window.pop(at: start))
        XCTAssertEqual(window.pop(at: start + .milliseconds(30))?.packet.sequenceNumber, 34)
        XCTAssertNil(window.deadline)
    }

    func testPacketAndByteLimitsAdvanceToNearestSequenceUnderPressure() {
        for limits in [MediaReorderBuffer.Window(maxPackets: 1), MediaReorderBuffer.Window(maxBytes: 6)] {
            window = limits
            begin(1)
            window.insert(video(5), at: start)
            XCTAssertNil(window.pop(at: start))
            window.insert(video(3), at: start)
            let next = window.pop(at: start)
            XCTAssertEqual(next?.packet.sequenceNumber, 3)
            XCTAssertEqual(next?.gapBefore, true)
            XCTAssertNil(window.pop(at: start))
            window.insert(tile(4), at: start)
            XCTAssertEqual(window.pop(at: start)?.packet.sequenceNumber, 4)
            XCTAssertEqual(window.pop(at: start)?.packet.sequenceNumber, 5)
            XCTAssertNil(window.deadline)
        }
    }

    func testLargeJumpAndAmbiguousDistance() {
        begin(4)
        window.insert(video(5 + (1 << 31)), at: start)
        XCTAssertNil(window.deadline)
        window.insert(video(1_000_000), at: start)
        XCTAssertEqual(window.pop(at: start + .seconds(1))?.packet.sequenceNumber, 1_000_000)
        XCTAssertNil(window.deadline)
    }

    func testResetDiscardsWorkAndAllowsNewCounter() {
        let queue = DispatchQueue(label: "test.reorder.reset")
        queue.sync {
            var seen: [UInt32] = []
            let buffer = MediaReorderBuffer(queue: queue) { packet, _ in seen.append(packet.sequenceNumber) }
            buffer.insert(video(100, header: 0x67))
            buffer.insert(tile(102))
            buffer.reset()
            buffer.insert(video(1, header: 0x40))
            XCTAssertEqual(seen, [100, 1])
        }
    }

    func testStaticScreenAfterLossWakesWithoutAnotherPacket() {
        let queue = DispatchQueue(label: "test.reorder.expiry")
        let fired = expectation(description: "Last update released")
        let buffer = MediaReorderBuffer(queue: queue) { packet, gap in
            dispatchPrecondition(condition: .onQueue(queue))
            if packet.sequenceNumber == 6 {
                XCTAssertTrue(gap)
                fired.fulfill()
            }
        }
        queue.sync {
            buffer.insert(video(4, header: 0x67))
            buffer.insert(tile(6))
        }
        wait(for: [fired], timeout: 2)
        queue.sync { buffer.reset() }
    }
}
