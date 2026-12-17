import XCTest
@testable import TidalDrift

@MainActor
final class TidalTransferRetryTests: XCTestCase {
    private let sources = [URL(fileURLWithPath: "/tmp/first"), URL(fileURLWithPath: "/tmp/second")]

    private func finalBatch(in queue: TidalTransferQueue) async throws -> TidalTransferQueue.Batch {
        for _ in 0..<200 {
            if let batch = queue.batches.first(where: { $0.state.isFinal }) { return batch }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TidalTransferChannel.Failure("The test queue didn’t finish.")
    }

    func testRetryCreatesOneFreshAttemptWithSameDestinationAndSources() async throws {
        let target = URL(fileURLWithPath: "/Volumes/Archive", isDirectory: true)
        var attempts = 0
        let queue = TidalTransferQueue { sources, destination, _ in
            XCTAssertEqual(sources, self.sources)
            XCTAssertEqual(destination.detail, target.path)
            attempts += 1
            if attempts == 1 { throw TidalTransferFolderCopy.Failure("Share temporarily unavailable") }
        }
        let first = try XCTUnwrap(queue.enqueue(sources, to: .folder(target)))
        let failure = try await finalBatch(in: queue)
        XCTAssertTrue(failure.canRetry)
        XCTAssertNil(failure.completedFolder)
        let next = try XCTUnwrap(queue.retry(first))
        XCTAssertNotEqual(first, next)
        XCTAssertNil(queue.retry(first))
        let finished = try await finalBatch(in: queue)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(finished.state, .finished)
        XCTAssertEqual(finished.completedFolder, target)
        XCTAssertNil(queue.retry(next))
    }

    func testRetryIsUnavailableAfterPartialOrUnconfirmedPublication() async throws {
        let peer = DiscoveredDevice(name: "Mac", hostname: "mac.local", ipAddress: "192.168.1.11")
        for target in [TidalTransferDestination.peer(peer), .folder(URL(fileURLWithPath: "/Volumes/Archive"))] {
            let queue = TidalTransferQueue { _, destination, _ in
                switch destination {
                case .folder: throw TidalTransferFolderCopy.PublicationFailure("One item published")
                case .peer: throw TidalTransferChannel.Unconfirmed()
                }
            }
            let id = try XCTUnwrap(queue.enqueue(sources, to: target))
            let failure = try await finalBatch(in: queue)
            XCTAssertFalse(failure.canRetry)
            XCTAssertNil(queue.retry(id))
            XCTAssertNil(failure.completedFolder)
        }
    }

    func testClearingHistoryDropsRetriableSelection() async throws {
        let target = DiscoveredDevice(name: "Mac", hostname: "mac.local", ipAddress: "192.168.1.11")
        let queue = TidalTransferQueue { _, _, _ in throw TidalTransferChannel.Failure("Unavailable") }
        let id = try XCTUnwrap(queue.enqueue(sources, to: .peer(target)))
        let failure = try await finalBatch(in: queue)
        XCTAssertTrue(failure.canRetry)
        queue.clearFinished()
        XCTAssertNil(queue.retry(id))
    }
}
