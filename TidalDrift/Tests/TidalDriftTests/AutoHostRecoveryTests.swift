import Security
import XCTest
@testable import TidalDrift

final class AutoHostRecoveryTests: XCTestCase {
    @MainActor
    func testWaitsForTrustThenStartsOnce() async {
        var refreshes = 0
        var waits = 0
        var starts = 0
        let failure = await AutoHostRecovery.run(hasPassword: { true }, refreshTrust: {
            refreshes += 1
            return refreshes == 3
        }, wait: {
            waits += 1
            XCTAssertEqual(starts, 0)
        }, start: {
            starts += 1
        })
        XCTAssertNil(failure)
        XCTAssertEqual(refreshes, 3)
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(starts, 1)
    }

    @MainActor
    func testMissingPasswordEndsQuietlyWithoutWaitingOrStarting() async {
        let failure = await AutoHostRecovery.run(
            hasPassword: { false },
            refreshTrust: { XCTFail("Should not refresh trust"); return false },
            wait: { XCTFail("Should not retry"); throw CancellationError() },
            start: { XCTFail("Should not start") }
        )
        XCTAssertNil(failure, "A missing host password must not become a launch error")
    }

    @MainActor
    func testKeychainReadErrorIsReported() async {
        let error = KeychainError.retrieveFailed(errSecInteractionNotAllowed)
        let failure = await AutoHostRecovery.run(
            hasPassword: { throw error },
            refreshTrust: { XCTFail("Should not refresh trust"); return true },
            wait: { XCTFail("Should not retry"); throw CancellationError() },
            start: { XCTFail("Should not start") }
        )
        XCTAssertEqual(failure, error.localizedDescription)
    }

    @MainActor
    func testStartFailureAfterRecoveryIsReportedOnce() async {
        let error = LocalCastError.connectionFailed("Port in use")
        var refreshes = 0
        var starts = 0
        let failure = await AutoHostRecovery.run(hasPassword: { true }, refreshTrust: {
            refreshes += 1
            return refreshes == 2
        }, wait: {}, start: {
            starts += 1
            throw error
        })
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(failure, error.localizedDescription)
    }

    @MainActor
    func testCancellationWhileWaitingPreventsAStart() async {
        var waits = 0
        let task = Task {
            await AutoHostRecovery.run(
                hasPassword: { true },
                refreshTrust: { waits > 0 },
                wait: {
                    waits += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                },
                start: { XCTFail("Should not start") }
            )
        }
        let failure = await task.value
        XCTAssertEqual(waits, 1)
        XCTAssertNil(failure)
    }

    @MainActor
    func testErrorsAfterCancellationAreNotReported() async {
        let task = Task {
            await AutoHostRecovery.run(
                hasPassword: { true },
                refreshTrust: { false },
                wait: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw LocalCastError.connectionFailed("Late failure")
                },
                start: { XCTFail("Should not start") }
            )
        }
        let failure = await task.value
        XCTAssertNil(failure)
    }
}
