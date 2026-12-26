import XCTest
import Network
@testable import TidalDrift

final class NetworkTuningTests: XCTestCase {
    func testDefaultsLeaveExistingTransportUnchangedAndOldConfigsDecode() throws {
        XCTAssertFalse(NetworkTuning().enabled)
        XCTAssertTrue(NetworkTuning().diagnostics)
        let suite = "NetworkTuningTests.defaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fresh = NetworkTuning.load(from: defaults)
        XCTAssertEqual(fresh, .default)
        XCTAssertFalse(fresh.enabled)
        XCTAssertTrue(fresh.diagnostics)

        defaults.set(true, forKey: NetworkTuning.PreferenceKey.enabled)
        defaults.set(false, forKey: NetworkTuning.PreferenceKey.diagnostics)
        XCTAssertTrue(NetworkTuning.load(from: defaults).enabled)
        XCTAssertFalse(NetworkTuning.load(from: defaults).diagnostics)

        NetworkTuning.resetDefaults(in: defaults)
        XCTAssertEqual(NetworkTuning.load(from: defaults), .default)

        let data = try JSONEncoder().encode(LocalCastConfiguration())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "networkTuning")
        let old = try JSONSerialization.data(withJSONObject: json)
        XCTAssertNil(try JSONDecoder().decode(LocalCastConfiguration.self, from: old).networkTuning)
    }

    func testSharedBudgetIncludesFrameBoundaryAndDoesNotCatchUpAfterStall() {
        var budget = MediaPacingBudget(settings: .init(rateMbps: 100, burstKB: 16))
        budget.sent(bytes: 16_000, at: 1)
        XCTAssertEqual(budget.delay(at: 1), 0.00128, accuracy: 0.000001)
        // A second frame gets the same deadline, not a fresh burst allowance.
        XCTAssertGreaterThan(budget.delay(at: 1.001), 0)
        budget.sent(bytes: 16_000, at: 10)
        XCTAssertEqual(budget.delay(at: 10), 0.00128, accuracy: 0.000001)
    }

    func testAdaptationIsOptionalAndRecoversWithinConfiguredBounds() {
        var fixed = MediaPacingBudget(settings: .init(adaptive: false))
        fixed.feedback(incompleteFrames: 10)
        XCTAssertEqual(fixed.rateMbps, 500)
        var adaptive = MediaPacingBudget(settings: .init())
        for _ in 0..<100 { adaptive.feedback(incompleteFrames: 1) }
        XCTAssertEqual(adaptive.rateMbps, 125)
        for _ in 0..<100 { adaptive.feedback(incompleteFrames: 0) }
        XCTAssertEqual(adaptive.rateMbps, 500)
        let invalid = NetworkTuning(rateMbps: -1, burstKB: Int.max).validated
        XCTAssertEqual(invalid.rateMbps, 25)
        XCTAssertEqual(invalid.burstKB, 64)
    }

    @MainActor
    func testHigherUDPProbeRatesStillStayBelowTCPHeadroom() {
        XCTAssertEqual(SpeedTestService.udpRate(forTCPMbps: 2500, limitMbps: 500), 500)
        XCTAssertEqual(SpeedTestService.udpRate(forTCPMbps: 300, limitMbps: 1000), 150)
        XCTAssertEqual(SpeedTestService.udpRate(forTCPMbps: 10_000, limitMbps: Int.max), 1000)
    }

    private final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var packets: [UInt8] = []
        var times: [Double] = []
        func append(_ batch: [Data]) {
            lock.lock(); defer { lock.unlock() }
            packets += batch.map { $0[0] }
            times.append(ProcessInfo.processInfo.systemUptime)
        }
        func snapshot() -> ([UInt8], [Double]) {
            lock.lock(); defer { lock.unlock() }
            return (packets, times)
        }
    }

    // The scheduler only needs a stable connection identity and a readiness
    // signal. The send closure records batches without opening any sockets.
    private func connectionIdentity() -> NWConnection {
        NWConnection(host: "127.0.0.1", port: 15999, using: .udp)
    }

    func testSchedulerDiscardsUnreadyConnection() {
        let connection = connectionIdentity()
        let scheduler = MediaSendScheduler(settings: .init(enabled: true), send: { _, _ in
            XCTFail("A connection in setup cannot send media")
        }, dropped: { XCTFail("Unready is not queue overflow") }, recover: {})
        scheduler.enqueue([Data([1])], on: connection)
        scheduler.stop() // Flush enqueue and its initial drain before checking the result.
    }

    func testFramesShareOneOrderedBurstScheduleAndStopCancelsPendingWork() async {
        let connection = connectionIdentity()
        defer { connection.cancel() }
        let recorder = Recorder()
        let complete = expectation(description: "Two frames delivered")
        let scheduler = MediaSendScheduler(settings: .init(enabled: true, rateMbps: 25, burstKB: 4),
                                           isReady: { _ in true }, send: { batch, _ in
            recorder.append(batch)
            if recorder.snapshot().0.count == 24 { complete.fulfill() }
        }, dropped: { XCTFail("Unexpected queue overflow") }, recover: {})
        scheduler.enqueue(Array(repeating: Data(repeating: 1, count: 1000), count: 12), on: connection)
        scheduler.enqueue(Array(repeating: Data(repeating: 2, count: 1000), count: 12), on: connection)
        await fulfillment(of: [complete], timeout: 3)
        let (packets, times) = recorder.snapshot()
        XCTAssertEqual(packets, Array(repeating: UInt8(1), count: 12) + Array(repeating: UInt8(2), count: 12))
        XCTAssertEqual(times.count, 6)
        // Five gaps of 4 KB at 25 Mbps. Allow minor clock/scheduler precision variation.
        XCTAssertGreaterThanOrEqual((times.last ?? 0) - (times.first ?? 0), 0.006)
        scheduler.enqueue(Array(repeating: Data(repeating: 3, count: 1000), count: 1000), on: connection)
        scheduler.stop()
        let stoppedCount = recorder.snapshot().0.count
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(recorder.snapshot().0.count, stoppedCount)
    }

    func testOverflowIsReportedSeparatelyAndBounded() async {
        let connection = connectionIdentity()
        defer { connection.cancel() }
        let dropped = expectation(description: "Queue limit observed")
        let scheduler = MediaSendScheduler(settings: .init(enabled: true, rateMbps: 25),
                                           isReady: { _ in true }, send: { _, _ in },
                                           dropped: { dropped.fulfill() }, recover: {})
        scheduler.enqueue(Array(repeating: Data(count: 1000), count: 8000), on: connection)
        scheduler.enqueue(Array(repeating: Data(count: 1000), count: 100), on: connection)
        await fulfillment(of: [dropped], timeout: 3)
        scheduler.stop()
    }

    func testRecoveryRejectsPendingDeltaAndAdmitsRepairKeyFrame() async {
        let connection = connectionIdentity()
        defer { connection.cancel() }
        let recorder = Recorder()
        let dropped = expectation(description: "Overflow and pending delta skipped")
        dropped.expectedFulfillmentCount = 2
        let requested = expectation(description: "Refresh requested after accepted frame")
        let repaired = expectation(description: "Complete replacement keyframe transmitted")
        let resumed = expectation(description: "Next delta transmitted")
        let scheduler = MediaSendScheduler(settings: .init(enabled: true, rateMbps: 100, queueMilliseconds: 50),
                                           isReady: { _ in true }, send: { batch, _ in
            recorder.append(batch)
            if recorder.snapshot().0.count == 2000 { repaired.fulfill() }
            if batch.first?.first == 4 { resumed.fulfill() }
        }, dropped: { dropped.fulfill() }, recover: {
            XCTAssertEqual(recorder.snapshot().0.count, 1000)
            requested.fulfill()
        })
        defer { scheduler.stop() }
        let initial = Array(repeating: Data(repeating: 1, count: 1000), count: 1000)
        let delta = Array(repeating: Data(repeating: 2, count: 1000), count: 100)
        scheduler.enqueue(initial, on: connection)
        scheduler.enqueue(delta, on: connection)
        await fulfillment(of: [requested], timeout: 3)

        // A delta already in the encoder/transport can arrive before the forced
        // keyframe. Letting it in would leave too little room for this 1 MB repair.
        scheduler.enqueue(delta, on: connection)
        scheduler.enqueue(Array(repeating: Data(repeating: 3, count: 1000), count: 1000), on: connection, kind: .keyFrame)
        await fulfillment(of: [dropped, repaired], timeout: 3)
        scheduler.enqueue([Data([4])], on: connection)
        await fulfillment(of: [resumed], timeout: 3)
        XCTAssertEqual(recorder.snapshot().0, Array(repeating: 1, count: 1000) + Array(repeating: 3, count: 1000) + [4])
    }

}
