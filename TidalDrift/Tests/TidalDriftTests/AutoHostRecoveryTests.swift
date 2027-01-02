import XCTest
@testable import TidalDrift

final class AutoHostRecoveryTests: XCTestCase {
    @MainActor
    func testWaitsForTrustThenStartsOnce() async throws {
        var refreshes = 0
        var waits = 0
        var starts = 0
        try await AutoHostRecovery.run(hasPassword: { true }, refreshTrust: {
            refreshes += 1
            return refreshes == 3
        }, wait: {
            waits += 1
            XCTAssertEqual(starts, 0)
        }, start: {
            starts += 1
        })
        XCTAssertEqual(refreshes, 3)
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(starts, 1)
    }

    @MainActor
    func testMissingPasswordDoesNotWaitOrStart() async {
        do {
            try await AutoHostRecovery.run(
                hasPassword: { false },
                refreshTrust: { XCTFail("Should not refresh trust"); return true },
                wait: { XCTFail("Should not retry") },
                start: { XCTFail("Should not start") }
            )
            XCTFail("Expected missing password error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("password"))
        }
    }

    @MainActor
    func testCancellationWhileWaitingPreventsAStart() async {
        let task = Task {
            try await AutoHostRecovery.run(
                hasPassword: { true },
                refreshTrust: { false },
                wait: { withUnsafeCurrentTask { $0?.cancel() }; try Task.checkCancellation() },
                start: { XCTFail("Should not start") }
            )
        }
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
