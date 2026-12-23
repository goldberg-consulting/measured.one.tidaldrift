import XCTest
import Network
@testable import TidalDrift

final class MediaSchedulerRecoveryTests: XCTestCase {
    private typealias Kind = MediaSendScheduler.FrameKind

    // Pause the first burst until all enqueues are on the serial queue. This
    // leaves exactly one 1 KB fragment of picture 1 on either pacing profile.
    private func checkRecovery(settings: NetworkTuning = .init(),
                               queued: [(id: UInt8, kilobytes: Int, kind: Kind)],
                               expected: [UInt8], drops: Int, requests: Int = 0) {
        let connection = NWConnection(host: "127.0.0.1", port: 15999, using: .udp)
        defer { connection.cancel() }
        let ready = DispatchSemaphore(value: 0)
        let done = expectation(description: "Resumed media or requested a fresh picture")
        var sent: [UInt8] = []
        var skipped = 0
        var requested = 0
        let scheduler = MediaSendScheduler(settings: settings, isReady: { _ in true }, send: { batch, _ in
            if sent.isEmpty { XCTAssertEqual(ready.wait(timeout: .now() + 2), .success) }
            sent.append(contentsOf: batch.map { $0[0] })
            if sent.last == 9 { done.fulfill() }
        }, dropped: { skipped += 1 }, recover: {
            requested += 1
            done.fulfill()
        })
        func fragments(_ id: UInt8, _ count: Int) -> [Data] {
            Array(repeating: Data(repeating: id, count: 1_000), count: count)
        }
        scheduler.enqueue(fragments(1, 5), on: connection, kind: .keyFrame,
                          pacing: .init(batchSize: 4, gapMicros: 700))
        for frame in queued {
            scheduler.enqueue(fragments(frame.id, frame.kilobytes), on: connection, kind: frame.kind)
        }
        ready.signal()
        wait(for: [done], timeout: 3)
        scheduler.stop()
        XCTAssertEqual(sent, [1, 1, 1, 1, 1] + expected)
        XCTAssertEqual(skipped, drops)
        XCTAssertEqual(requested, requests)
    }

    func testKeyFrameCausingOverflowReplacesOnlyUnstartedPictures() {
        // One more KB would exceed the default 8 MB queue.
        checkRecovery(queued: [(2, 4_000, .dependent), (3, 3_998, .dependent),
                               (4, 2, .keyFrame), (9, 1, .dependent)],
                      expected: [4, 4, 9], drops: 2)
    }

    func testKeyFrameDuringDrainSupersedesBacklogAndResumesDeltas() {
        // The 156,250 byte pacing budget overflows at picture 3.
        checkRecovery(settings: .init(enabled: true, rateMbps: 25, burstKB: 4, queueMilliseconds: 50),
                      queued: [(2, 150, .dependent), (3, 10, .dependent), (4, 1, .dependent),
                               (5, 1, .refinement), (6, 1, .keyFrame), (9, 1, .dependent)],
                      expected: [6, 9], drops: 4)
    }

    func testKeyFrameCannotDisplacePartialPictureOrExceedHardCap() {
        // The new picture fits alone. Retain both older pictures because
        // its bytes plus the unsent tail exceed the cap.
        checkRecovery(queued: [(2, 1, .dependent), (3, 8_000, .keyFrame), (4, 1, .dependent)],
                      expected: [2], drops: 2, requests: 1)
    }
}
