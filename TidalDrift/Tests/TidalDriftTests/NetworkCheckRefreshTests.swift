import AppKit
import XCTest
@testable import TidalDrift

@MainActor
final class NetworkCheckRefreshTests: XCTestCase {
    private final class KeyPanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private final class Runs: @unchecked Sendable {
        private let lock = NSLock()
        private var inputs: [Int] = []
        private var active = 0
        private var peak = 0
        let gate = DispatchSemaphore(value: 0)

        var seen: [Int] { lock.withLock { inputs } }
        var maxConcurrent: Int { lock.withLock { peak } }

        func run(_ input: Int) -> Int {
            lock.withLock { inputs.append(input); active += 1; peak = max(peak, active) }
            _ = gate.wait(timeout: .now() + 5)
            lock.withLock { active -= 1 }
            return input
        }
    }

    private func panel<T: NSPanel>(_ type: T.Type, level: NSWindow.Level) -> T {
        let panel = T(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = level
        panel.isReleasedWhenClosed = false
        return panel
    }

    private final class FakeService: ObservableObject {
        @Published private var pending = false
        var isRecovering: Bool { pending }
        func setPending(_ value: Bool) { pending = value }
    }

    private func nextTurn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    func testPrivatePublishedChangesRefreshAfterTheyApply() async {
        let service = FakeService()
        var seen: [Bool] = []
        let observer = NetworkCheckChangeObserver([service.objectWillChange.eraseToAnyPublisher()]) {
            seen.append(service.isRecovering)
        }
        await nextTurn()
        XCTAssertEqual(seen, [false])

        service.setPending(true)
        service.setPending(true)
        XCTAssertEqual(seen, [false])
        await nextTurn()
        XCTAssertEqual(seen, [false, true])

        service.setPending(false)
        await nextTurn()
        XCTAssertEqual(seen, [false, true, false])
        withExtendedLifetime(observer) {}
    }

    func testEachMenuOpenRefreshesOnce() {
        _ = NSApplication.shared
        let center = NotificationCenter()
        var opens = 0
        let observer = NetworkCheckMenuOpenObserver(center: center) { opens += 1 }
        let menu = panel(KeyPanel.self, level: .statusBar)

        center.post(name: NSWindow.didBecomeKeyNotification, object: menu)
        XCTAssertEqual(opens, 1)
        center.post(name: NSWindow.didResignKeyNotification, object: menu)
        center.post(name: NSWindow.didBecomeKeyNotification, object: menu)
        XCTAssertEqual(opens, 2)

        center.post(name: NSWindow.didBecomeKeyNotification, object: panel(KeyPanel.self, level: .floating))
        center.post(name: NSWindow.didBecomeKeyNotification, object: panel(NSPanel.self, level: .statusBar))
        XCTAssertEqual(opens, 2)
        withExtendedLifetime(observer) {}
    }

    func testOverlappingRequestsShareOneInspection() async {
        let runs = Runs()
        var delivered: [Int] = []
        let inspector = NetworkCheckInspector<Int, Int>(work: { runs.run($0) }, deliver: { delivered.append($0) })
        let first = inspector.request(1)
        let second = inspector.request(1)
        runs.gate.signal()
        await first.value
        await second.value
        XCTAssertEqual(runs.seen, [1])
        XCTAssertEqual(delivered, [1])

        runs.gate.signal()
        await inspector.request(1).value
        XCTAssertEqual(runs.seen, [1, 1], "A later request starts a fresh inspection")
    }

    func testChangesDuringInspectionShareOneFollowUp() async {
        let runs = Runs()
        var delivered: [Int] = []
        let inspector = NetworkCheckInspector<Int, Int>(work: { runs.run($0) }, deliver: { delivered.append($0) })
        let task = inspector.request(1)
        inspector.request(1, rerun: true)
        inspector.request(2)
        inspector.request(3)
        for _ in 0..<4 { runs.gate.signal() }
        await task.value
        XCTAssertEqual(runs.seen, [1, 3])
        XCTAssertEqual(delivered, [1, 3])
        XCTAssertEqual(runs.maxConcurrent, 1)
    }
}
