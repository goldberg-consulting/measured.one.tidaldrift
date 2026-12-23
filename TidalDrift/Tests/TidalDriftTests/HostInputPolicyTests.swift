import Network
import XCTest
@testable import TidalDrift

final class HostInputPolicyTests: XCTestCase {
    private func isLocal(_ host: NWEndpoint.Host, addresses: [String] = []) -> Bool {
        HostSession.isLocalEndpoint(.hostPort(host: host, port: 57001), localAddresses: addresses)
    }

    func testSharedIPPrefixNeverSuppressesRemoteInput() {
        let addresses = ["192.168.1.2", "10.0.0.10"]
        XCTAssertFalse(isLocal("192.168.1.20", addresses: addresses))
        XCTAssertFalse(isLocal("::ffff:192.168.1.20", addresses: addresses))
        XCTAssertFalse(isLocal("fe80::1abc"))
        XCTAssertFalse(isLocal(.name("192.168.1.2.example", nil), addresses: addresses))
        XCTAssertTrue(isLocal("192.168.1.2", addresses: addresses))
        XCTAssertTrue(isLocal("::ffff:10.0.0.10", addresses: addresses))
    }

    func testLoopbackIncludesMappedAndScopedAddresses() {
        XCTAssertTrue(isLocal("127.0.0.1"))
        XCTAssertTrue(isLocal("127.0.0.42"))
        XCTAssertTrue(isLocal("::1"))
        XCTAssertTrue(isLocal("::ffff:127.0.0.1"))
        XCTAssertTrue(isLocal(.name("::1%lo0", nil)))
        XCTAssertTrue(isLocal(.name("::ffff:7f00:1%lo0", nil)))
        XCTAssertFalse(isLocal("2001:db8::1"))
        XCTAssertFalse(isLocal("::ffff:10.0.0.1"))
    }

    func testEquivalentIPv6SpellingsMatchOnlyOnTheSameLink() {
        let addresses = ["fe80:0:0:0:0:0:0:12%en0", "2001:db8::1"]
        XCTAssertTrue(isLocal(.name("fe80::12%en0", nil), addresses: addresses))
        XCTAssertFalse(isLocal(.name("fe80::12%en1", nil), addresses: addresses))
        XCTAssertFalse(isLocal(.name("fe80::123%en0", nil), addresses: addresses))
        XCTAssertTrue(isLocal("2001:db8:0:0:0:0:0:1", addresses: addresses))
    }

    func testPointerFloodLeavesRoomForClicksKeysAndReleases() {
        let limiter = InputRateLimiter(maxPerSecond: 120)
        let move = InputInjector.RemoteInput.mouseMove(x: 0.1, y: 0.2)
        let scroll = InputInjector.RemoteInput.scroll(deltaX: 0, deltaY: 1, precise: true)
        let accepted = (0..<120).filter { limiter.shouldAllow($0.isMultiple(of: 2) ? move : scroll, at: 10) }
        XCTAssertEqual(accepted.count, 106)
        XCTAssertTrue(limiter.shouldAllow(.mouseDown(button: 0, x: 0.1, y: 0.2), at: 10))
        for key in UInt16(1)...6 {
            XCTAssertTrue(limiter.shouldAllow(.keyDown(keyCode: key, modifiers: 0), at: 10))
        }
        XCTAssertFalse(limiter.shouldAllow(.keyDown(keyCode: 6, modifiers: 0), at: 10))
        XCTAssertTrue(limiter.shouldAllow(.mouseUp(button: 0, x: 0.1, y: 0.2), at: 10))
        for key in UInt16(1)...6 {
            XCTAssertTrue(limiter.shouldAllow(.keyUp(keyCode: key, modifiers: 0), at: 10))
        }
        XCTAssertFalse(limiter.shouldAllow(.keyUp(keyCode: 6, modifiers: 0), at: 10.9))
        XCTAssertTrue(limiter.shouldAllow(move, at: 11.01))
    }

    func testUnprioritizedBudgetStillUsesFullSlidingWindow() {
        let limiter = InputRateLimiter(maxPerSecond: 4)
        for time in [1.0, 1.2, 1.3, 1.4] { XCTAssertTrue(limiter.shouldAllow(at: time)) }
        XCTAssertFalse(limiter.shouldAllow(at: 1.9))
        XCTAssertTrue(limiter.shouldAllow(at: 2.1))
        XCTAssertFalse(limiter.shouldAllow(at: 2.11))
        XCTAssertTrue(limiter.shouldAllow(at: 2.21))
        let unlimited = InputRateLimiter(maxPerSecond: 0)
        for _ in 0..<1_000 { XCTAssertTrue(unlimited.shouldAllow(.mouseMove(x: 0, y: 0), at: 3)) }
    }
}
