import XCTest
@testable import TidalDrift

final class StreamingBitratePolicyTests: XCTestCase {
    func testOneSecondCleanReportsDoNotKeepDeferringRecovery() {
        var policy = StreamingBitratePolicy()
        policy.observe(droppedFrames: 7, at: 0, enabled: true)
        XCTAssertEqual(policy.scale, 0.8)
        for (index, expected) in [0.8, 0.8, 0.9, 0.9, 0.9, 1.0].enumerated() {
            policy.observe(droppedFrames: 0, at: Double(index + 1), enabled: true)
            XCTAssertEqual(policy.scale, expected, accuracy: 1e-10)
        }
    }

    func testStartupGraceAndCooldownDoNotHideFurtherLoss() {
        var policy = StreamingBitratePolicy(graceUntil: 4)
        policy.observe(droppedFrames: 1, at: 3, enabled: true)
        XCTAssertEqual(policy.scale, 1)
        policy.observe(droppedFrames: 1, at: 4, enabled: true)
        policy.observe(droppedFrames: 1, at: 4.25, enabled: true)
        XCTAssertEqual(policy.scale, 0.8)
        policy.observe(droppedFrames: 0, at: 6.5, enabled: true)
        XCTAssertEqual(policy.scale, 0.8)
        policy.observe(droppedFrames: 0, at: 6.75, enabled: true)
        XCTAssertEqual(policy.scale, 0.9)
        policy.observe(droppedFrames: 2, at: 7, enabled: true)
        XCTAssertEqual(policy.scale, 0.72, accuracy: 1e-10)
    }

    func testSustainedLossRespectsFloorAndRecoversFromLastLoss() {
        var policy = StreamingBitratePolicy()
        for second in 0...12 {
            policy.observe(droppedFrames: 10, at: Double(second), enabled: true)
        }
        XCTAssertEqual(policy.scale, 0.25)
        policy.observe(droppedFrames: 0, at: 14, enabled: true)
        XCTAssertEqual(policy.scale, 0.25)
        policy.observe(droppedFrames: 0, at: 15, enabled: true)
        XCTAssertEqual(policy.scale, 0.35)
    }

    func testNeitherCleanReportsNorDisablingAdaptationUndoCapacityCut() {
        var policy = StreamingBitratePolicy()
        policy.cutForCapacity()
        policy.observe(droppedFrames: 1, at: 1, enabled: true)
        XCTAssertEqual(policy.scale, 0.64, accuracy: 1e-10)
        for second in 2...12 {
            policy.observe(droppedFrames: 0, at: Double(second), enabled: true)
        }
        XCTAssertEqual(policy.scale, 0.8)
        policy.observe(droppedFrames: 1, at: 13, enabled: true)
        policy.observe(droppedFrames: 1, at: 14, enabled: false)
        XCTAssertEqual(policy.scale, 0.8)
        policy.cutForCapacity()
        policy.observe(droppedFrames: 0, at: 17, enabled: false)
        XCTAssertEqual(policy.scale, 0.64, accuracy: 1e-10)
    }

    func testOversized5KFramesStepDownTo4KBefore1440p() {
        XCTAssertEqual(StreamingBitratePolicy.nextDimension(below: .max), 3840)
        XCTAssertEqual(StreamingBitratePolicy.nextDimension(below: 5120), 3840)
        XCTAssertEqual(StreamingBitratePolicy.nextDimension(below: 3840), 2560)
        XCTAssertEqual(StreamingBitratePolicy.nextDimension(below: 3456), 2560)
        XCTAssertNil(StreamingBitratePolicy.nextDimension(below: 1280))
    }
}
