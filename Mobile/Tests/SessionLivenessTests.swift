import XCTest
import Foundation

final class SessionLivenessTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func pong(sent: TimeInterval, sequence: UInt32?) -> LocalCastPacket {
        LocalCastPacket(type: .heartbeat, sequenceNumber: 0,
                        timestamp: start.addingTimeInterval(sent).timeIntervalSince1970,
                        payload: IdlePicture.pong(flags: 0, capabilities: 1, idleSequence: sequence))
    }

    func testMatchingPongsKeepAStillPictureAndInputLive() {
        var picture = LocalCastPictureLiveness()
        picture.recordPicture(sequence: 42, at: start)
        for second in 1...30 {
            let now = start.addingTimeInterval(Double(second))
            picture.recordPong(pong(sent: Double(second) - 0.1, sequence: 42), at: now)
            XCTAssertTrue(picture.allowsInput(at: now))
            XCTAssertFalse(picture.isStalled(at: now))
            XCTAssertEqual(picture.check(at: now, waitingSince: start), .wait)
        }
    }

    func testOrdinaryWrongOrStalePongsCannotHideRealStall() {
        var picture = LocalCastPictureLiveness()
        picture.recordPicture(sequence: 42, at: start)
        let now = start.addingTimeInterval(5)
        picture.recordPong(pong(sent: 4.9, sequence: nil), at: now)
        picture.recordPong(pong(sent: 4.9, sequence: 41), at: now)
        picture.recordPong(pong(sent: 3, sequence: 42), at: now)
        picture.recordPong(pong(sent: 6, sequence: 42), at: now)
        XCTAssertFalse(picture.allowsInput(at: now))
        XCTAssertTrue(picture.isStalled(at: now))
        XCTAssertEqual(picture.check(at: now, waitingSince: start), .request)
        XCTAssertEqual(picture.check(at: start.addingTimeInterval(6), waitingSince: start), .wait)
        XCTAssertEqual(picture.check(at: start.addingTimeInterval(10), waitingSince: start), .timeout)
    }

    func testGapRequiresANewDecodedPicture() {
        var picture = LocalCastPictureLiveness()
        picture.recordPong(pong(sent: 0, sequence: 42), at: start)
        XCTAssertFalse(picture.allowsInput(at: start))
        picture.recordPicture(sequence: 42, at: start)
        picture.invalidatePicture()
        let now = start.addingTimeInterval(5)
        picture.recordPong(pong(sent: 4.9, sequence: 42), at: now)
        XCTAssertFalse(picture.allowsInput(at: now))
        XCTAssertTrue(picture.isStalled(at: now))
        picture.recordPicture(sequence: 43, at: now)
        XCTAssertTrue(picture.allowsInput(at: now))
        XCTAssertFalse(picture.isStalled(at: now))
        XCTAssertEqual(picture.check(at: now, waitingSince: start), .wait)
    }

    func testWakeStatusAndConnectionDeadline() {
        XCTAssertEqual(SessionLiveness.localCastConnection(after: 9.9), .connecting)
        XCTAssertEqual(SessionLiveness.localCastConnection(after: 10), .waking)
        XCTAssertEqual(SessionLiveness.localCastConnection(after: 59.9), .waking)
        XCTAssertEqual(SessionLiveness.localCastConnection(after: 60), .timedOut)
    }
}
