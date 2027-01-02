import XCTest

final class InputTests: XCTestCase {
    func testLocalCastForwardsCurrentFlagsOnRepeatAndRelease() {
        var keys = LocalCastHeldKeys()
        let shift = MacKey(code: 56, flags: MacKey.shift)
        XCTAssertEqual(keys.event(for: shift, down: true), shift)

        let first = MacKey(code: 0, flags: MacKey.shift)
        let repeatKey = MacKey(code: 0, flags: MacKey.command)
        XCTAssertEqual(keys.event(for: first, down: true), first)
        XCTAssertEqual(keys.event(for: repeatKey, down: true), repeatKey)
        let release = MacKey(code: 0, flags: MacKey.option)
        XCTAssertEqual(keys.event(for: release, down: false), release)

        let shiftRelease = MacKey(code: 56, flags: MacKey.shift | MacKey.control)
        XCTAssertEqual(keys.event(for: shiftRelease, down: false), MacKey(code: 56, flags: MacKey.control))
        XCTAssertTrue(keys.releaseAll().isEmpty)
    }

    func testLocalCastForcedReleasesHaveNoFlags() {
        var keys = LocalCastHeldKeys()
        _ = keys.event(for: MacKey(code: 60, flags: MacKey.shift), down: true)
        _ = keys.event(for: MacKey(code: 55, flags: MacKey.shift | MacKey.command), down: true)
        XCTAssertEqual(keys.releaseAll(), [MacKey(code: 55), MacKey(code: 60)])
        XCTAssertTrue(keys.releaseAll().isEmpty)
    }

    func testScreenSharingReleaseUsesOriginalKeysymAndKeepsSharedModifier() {
        var keys = RFBHeldKeys()
        let shift = RFBKeyMap.shiftLeft
        let a = MacKey(code: 0, flags: MacKey.shift)
        let b = MacKey(code: 11, flags: MacKey.shift)
        XCTAssertEqual(keys.events(for: a, down: true), [
            .init(down: true, keysym: shift), .init(down: true, keysym: 0x41)
        ])
        XCTAssertEqual(keys.events(for: b, down: true), [.init(down: true, keysym: 0x42)])
        XCTAssertEqual(keys.events(for: MacKey(code: a.code), down: false), [.init(down: false, keysym: 0x41)])
        XCTAssertEqual(keys.releaseAll(), [.init(down: false, keysym: 0x42), .init(down: false, keysym: shift)])
        XCTAssertTrue(keys.releaseAll().isEmpty)
    }

    func testScreenSharingKeyUpIsNotDroppedWhenNoPressWasTracked() {
        var keys = RFBHeldKeys()
        XCTAssertEqual(keys.events(for: MacKey(code: 53), down: false), [.init(down: false, keysym: 0xFF1B)])
    }

    // MARK: - Hardware keyboard

    func testHardwareKeysMapNavigationAndShortcuts() {
        XCTAssertEqual(HardwareKeyMap.key(usage: 0x29), MacKey(code: 53))
        XCTAssertEqual((0x4F...0x52).map { HardwareKeyMap.key(usage: $0)?.code }, [124, 123, 125, 126])
        XCTAssertEqual(HardwareKeyMap.key(usage: 0x06, characters: "c", base: "c", modifiers: MacKey.command),
                       MacKey(code: 8, flags: MacKey.command))
        XCTAssertEqual(HardwareKeyMap.key(usage: 0x2B, characters: "\t", base: "\t", modifiers: MacKey.command),
                       MacKey(code: 48, flags: MacKey.command))
        XCTAssertNil(HardwareKeyMap.key(usage: 0x66))
    }

    func testEveryMappedHardwareKeyWorksOverScreenSharing() {
        for usage in 0...0xFF {
            if let key = HardwareKeyMap.key(usage: usage) {
                XCTAssertNotNil(RFBKeyMap.keysym(for: key), "usage \(usage)")
            }
        }
        for (offset, letter) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
            XCTAssertEqual(HardwareKeyMap.key(usage: 0x04 + offset), MacKey.key(for: letter))
        }
    }

    func testHardwareKeysFollowLayoutAndCapsLock() {
        // AZERTY: the key in the Q position types "a".
        XCTAssertEqual(HardwareKeyMap.key(usage: 0x14, characters: "a", base: "a"), MacKey(code: 0))
        XCTAssertEqual(HardwareKeyMap.key(usage: 0x04, characters: "A", base: "a", capsLock: true),
                       MacKey(code: 0, flags: MacKey.shift))
        XCTAssertEqual(HardwareKeyMap.key(usage: 0x1E, characters: "!", base: "1", modifiers: MacKey.shift),
                       MacKey(code: 18, flags: MacKey.shift))
        XCTAssertEqual(HardwareKeyMap.key(usage: 0x1E, characters: "!", base: "!", modifiers: MacKey.shift | MacKey.command),
                       MacKey(code: 18, flags: MacKey.shift | MacKey.command))
        // Non-Latin layouts fall back to the physical position.
        XCTAssertEqual(HardwareKeyMap.key(usage: 0x04, characters: "ф", base: "ф"), MacKey(code: 0))
    }

    func testHeldHardwareKeysReleaseOnce() {
        var state = HardwareKeyState()
        let a = MacKey(code: 0, flags: MacKey.shift)
        let left = MacKey(code: 123)
        XCTAssertEqual(state.press(usage: 4, key: a), [.init(key: a, down: true)])
        _ = state.press(usage: 0x50, key: left)
        XCTAssertEqual(state.repeated(usage: 0x50), .init(key: left, down: true))
        XCTAssertEqual(state.releaseAll(), [.init(key: left, down: false), .init(key: MacKey(code: 0), down: false)])
        XCTAssertTrue(state.isEmpty)
        XCTAssertTrue(state.release(usage: 4).isEmpty)
        XCTAssertNil(state.repeated(usage: 0x50))
    }

    func testHardwareModifiersFollowLocalCastContract() {
        var state = HardwareKeyState()
        var stream = LocalCastHeldKeys()
        func wire(_ events: [HardwareKeyState.Event]) -> [HardwareKeyState.Event] {
            events.map { .init(key: stream.event(for: $0.key, down: $0.down), down: $0.down) }
        }
        let both = MacKey.shift | MacKey.command
        XCTAssertEqual(wire(state.pressModifier(usage: 0xE1, modifiers: 0)), [.init(key: MacKey(code: 56, flags: MacKey.shift), down: true)])
        XCTAssertEqual(wire(state.pressModifier(usage: 0xE7, modifiers: both)), [.init(key: MacKey(code: 55, flags: both), down: true)])
        XCTAssertTrue(state.pressModifier(usage: 0xE3, modifiers: both).isEmpty)
        XCTAssertTrue(state.releaseModifier(usage: 0xE7, modifiers: both).isEmpty)

        _ = wire(state.press(usage: 0x50, key: MacKey(code: 123, flags: both), modifiers: both))
        XCTAssertEqual(wire(state.releaseModifier(usage: 0xE1, modifiers: both)), [.init(key: MacKey(code: 56, flags: MacKey.command), down: false)])
        XCTAssertEqual(state.repeated(usage: 0x50)?.key, MacKey(code: 123, flags: MacKey.command))
        XCTAssertEqual(wire(state.releaseAll()), [.init(key: MacKey(code: 123), down: false), .init(key: MacKey(code: 55), down: false)])
        XCTAssertTrue(stream.releaseAll().isEmpty)
        XCTAssertTrue(state.releaseModifier(usage: 0xE3, modifiers: 0).isEmpty)
    }

    func testHardwareReleaseUsesCurrentFlags() {
        var state = HardwareKeyState()
        _ = state.pressModifier(usage: 0xE1, modifiers: MacKey.shift)
        _ = state.press(usage: 4, key: MacKey(code: 0, flags: MacKey.shift | MacKey.option), modifiers: MacKey.shift)
        _ = state.releaseModifier(usage: 0xE1, modifiers: 0)
        XCTAssertEqual(state.release(usage: 4, modifiers: 0), [.init(key: MacKey(code: 0, flags: MacKey.option), down: false)])
    }

    func testCommandPeriodKeepsCommand() {
        var state = HardwareKeyState()
        XCTAssertEqual(state.restoredModifiers(usage: 0x37, reported: 0), 0)
        _ = state.pressModifier(usage: 0xE3, modifiers: MacKey.command)
        XCTAssertEqual(state.restoredModifiers(usage: 0x37, reported: 0), MacKey.command)
        XCTAssertEqual(state.restoredModifiers(usage: 0x04, reported: 0), 0)
        _ = state.releaseModifier(usage: 0xE3, modifiers: 0)
        XCTAssertEqual(state.restoredModifiers(usage: 0x37, reported: 0), 0)
    }

    func testScreenSharingFollowsRollingModifierRelease() {
        var state = HardwareKeyState()
        var rfb = RFBKeyboardState()
        func wire(_ events: [HardwareKeyState.Event]) -> [RFBKeyMap.Event] {
            events.flatMap { rfb.events(for: $0.key, down: $0.down) }
        }
        let shift = RFBKeyMap.shiftLeft
        XCTAssertEqual(wire(state.pressModifier(usage: 0xE1, modifiers: MacKey.shift)), [.init(down: true, keysym: shift)])
        XCTAssertEqual(wire(state.press(usage: 4, key: MacKey(code: 0, flags: MacKey.shift), modifiers: MacKey.shift)),
                       [.init(down: true, keysym: 0x41)])
        XCTAssertEqual(wire([state.repeated(usage: 4)!]), [.init(down: true, keysym: 0x41)])
        XCTAssertEqual(wire(state.releaseModifier(usage: 0xE1, modifiers: 0)), [.init(down: false, keysym: shift)])
        XCTAssertEqual(wire([state.repeated(usage: 4)!]), [.init(down: false, keysym: 0x41), .init(down: true, keysym: 0x61)])
        XCTAssertEqual(wire(state.press(usage: 5, key: MacKey(code: 11), modifiers: 0)), [.init(down: true, keysym: 0x62)])
        XCTAssertEqual(wire(state.releaseAll()), [.init(down: false, keysym: 0x62), .init(down: false, keysym: 0x61)])
        XCTAssertTrue(rfb.releaseAll().isEmpty)
    }

    func testScreenSharingOneOffKeysUseOnlyTheirOwnModifiers() throws {
        var rfb = RFBKeyboardState()
        let command = RFBKeyMap.superLeft
        let copy = MacKey(code: 8, flags: MacKey.command)
        _ = rfb.events(for: MacKey(code: 55, flags: MacKey.command), down: true)
        let isolated: ([RFBKeyMap.Event]) -> [RFBKeyMap.Event] = {
            [.init(down: false, keysym: command)] + $0 + [.init(down: true, keysym: command)]
        }
        XCTAssertEqual(rfb.transient([copy]), isolated(RFBKeyMap.events(for: copy)))
        let text = try XCTUnwrap(RFBKeyMap.events(forText: "w"))
        XCTAssertEqual(rfb.transient(text), isolated(text))
        XCTAssertEqual(rfb.events(for: MacKey(code: 55), down: false), [.init(down: false, keysym: command)])

        _ = rfb.events(for: MacKey(code: 0, flags: MacKey.command), down: true)
        XCTAssertEqual(rfb.transient(text), [.init(down: false, keysym: command)] + text)
        XCTAssertEqual(rfb.releaseAll(), [.init(down: false, keysym: 0x61)])
        XCTAssertEqual(rfb.transient([copy]), RFBKeyMap.events(for: copy))
    }

    func testPerKeyModifiersDoNotLeakToOverlappingKeys() throws {
        let cases: [(MacKey, UInt32)] = [
            (try XCTUnwrap(HardwareKeyMap.key(usage: 0x04, characters: "A", base: "a", capsLock: true)), RFBKeyMap.shiftLeft),
            (MacKey(code: 0, flags: MacKey.command), RFBKeyMap.superLeft)
        ]
        let plain = try XCTUnwrap(HardwareKeyMap.key(usage: 0x1E, characters: "1", base: "1", capsLock: true))
        XCTAssertEqual(plain, MacKey(code: 18))
        for (first, modifier) in cases {
            var state = HardwareKeyState()
            var rfb = RFBKeyboardState()
            var localCast = LocalCastHeldKeys()
            var sent: [MacKey] = []
            func wire(_ events: [HardwareKeyState.Event]) -> [RFBKeyMap.Event] {
                sent += events.map { localCast.event(for: $0.key, down: $0.down) }
                return events.flatMap { rfb.events(for: $0.key, down: $0.down) }
            }
            let firstSym = try XCTUnwrap(RFBKeyMap.keysym(for: first))
            let press: [RFBKeyMap.Event] = [.init(down: true, keysym: modifier), .init(down: true, keysym: firstSym)]
            XCTAssertEqual(wire(state.press(usage: 0x04, key: first, modifiers: 0)), press)
            XCTAssertEqual(wire(state.press(usage: 0x1E, key: plain, modifiers: 0)),
                           [.init(down: false, keysym: modifier), .init(down: true, keysym: 0x31)])
            XCTAssertEqual(wire([try XCTUnwrap(state.repeated(usage: 0x04))]), press)
            XCTAssertEqual(wire([try XCTUnwrap(state.repeated(usage: 0x1E))]),
                           [.init(down: false, keysym: modifier), .init(down: true, keysym: 0x31)])
            XCTAssertEqual(sent, [first, plain, first, plain])
            _ = wire(state.releaseAll())
            XCTAssertTrue(rfb.releaseAll().isEmpty)
        }
    }

    @MainActor
    func testPasteNeverOverlapsHeldHardwareKeys() async throws {
        let plan = try PastePlan.make(String(repeating: "w", count: 24), accepts: PastePlan.acceptsMacKeys).get()
        var state = HardwareKeyState()
        var delivered = 0
        let paster = PasteController()
        paster.keysHeld = { !state.isEmpty }
        paster.wait = {}
        func start() -> Bool { paster.start(plan) { _ in delivered += 1; return true } }

        // A modifier already held refuses the paste.
        _ = state.pressModifier(usage: 0xE3, modifiers: MacKey.command)
        XCTAssertFalse(start())
        XCTAssertFalse(paster.isRunning)
        XCTAssertEqual(delivered, 0)
        _ = state.releaseModifier(usage: 0xE3, modifiers: 0)

        // A press between chunks cancels the rest.
        paster.wait = { paster.cancel() }
        XCTAssertTrue(start())
        await paster.task?.value
        XCTAssertEqual(delivered, 1)
        XCTAssertFalse(paster.isRunning)

        // A held key also stops delivery on its own.
        delivered = 0
        var outcome: Bool?
        paster.wait = { _ = state.pressModifier(usage: 0xE3, modifiers: MacKey.command) }
        XCTAssertTrue(paster.start(plan, deliver: { _ in delivered += 1; return true }, finished: { outcome = $0 }))
        await paster.task?.value
        XCTAssertEqual(delivered, 1)
        XCTAssertEqual(outcome, false)
    }

    func testInputLossReleasesHeldKeysWithoutKeyUp() {
        let center = NotificationCenter()
        let name = Notification.Name("disconnect")
        var state = HardwareKeyState()
        var released: [HardwareKeyState.Event] = []
        var observer: InputLossObserver? = InputLossObserver([name], center: center) { released += state.releaseAll() }
        _ = state.pressModifier(usage: 0xE3, modifiers: MacKey.command)
        _ = state.press(usage: 0x50, key: MacKey(code: 123, flags: MacKey.command), modifiers: MacKey.command)
        center.post(name: name, object: nil)
        XCTAssertEqual(released, [.init(key: MacKey(code: 123), down: false), .init(key: MacKey(code: 55), down: false)])
        XCTAssertNil(state.repeated(usage: 0x50))

        observer = nil
        _ = state.press(usage: 4, key: MacKey(code: 0))
        center.post(name: name, object: nil)
        XCTAssertNil(observer)
        XCTAssertEqual(released.count, 2)
    }

    func testAliasedHardwareKeysDoNotOverlap() {
        var state = HardwareKeyState()
        let enter = MacKey(code: 36)
        _ = state.press(usage: 0x28, key: enter)
        XCTAssertEqual(state.press(usage: 0x58, key: enter), [.init(key: enter, down: false), .init(key: enter, down: true)])
        XCTAssertTrue(state.release(usage: 0x28).isEmpty)
    }

    // MARK: - Pointer

    func testPointerThrottleAndScrollBounds() {
        var throttle = PointerThrottle()
        XCTAssertEqual(throttle.delay(at: 10), 0)
        XCTAssertGreaterThan(throttle.delay(at: 10.005), 0)
        XCTAssertEqual(throttle.delay(at: 10.1), 0)
        XCTAssertEqual(PointerScroll.bounded(.nan), 0)
        XCTAssertEqual(PointerScroll.bounded(-1e9), -PointerScroll.maxDelta)
        XCTAssertEqual(PointerScroll.wheel(3), PointerScroll.wheelStep)
        XCTAssertEqual(PointerScroll.wheel(-30), -2 * PointerScroll.wheelStep)
        XCTAssertEqual(PointerScroll.wheel(0), 0)
    }

    func testDeferredHoverKeepsSpacingForScreenSharing() {
        var throttle = PointerThrottle()
        XCTAssertEqual(throttle.delay(at: 0), 0)
        let deferred = 0.008 + throttle.delay(at: 0.008)
        XCTAssertEqual(throttle.delay(at: deferred), 0)
        let wait = throttle.delay(at: 0.024)
        XCTAssertGreaterThan(wait, 0)
        XCTAssertGreaterThanOrEqual(0.024 + wait - deferred, 0.012)
        XCTAssertEqual(throttle.delay(at: 0.024 + wait + 1e-9), 0)
    }

    func testDragOwnershipIsExclusive() {
        for (first, second) in [(DragOwnership.Owner.pointer, DragOwnership.Owner.touch), (.touch, .pointer)] {
            var ownership = DragOwnership()
            XCTAssertTrue(ownership.claim(first))
            XCTAssertFalse(ownership.claim(second))
            ownership.release(second)
            XCTAssertEqual(ownership.owner, first)
            ownership.release(first)
            XCTAssertTrue(ownership.claim(second))
        }
    }

    // MARK: - On-screen keys

    func testModifierTapIsOneShotAndDoubleTapLocks() {
        var latch = ModifierLatch()
        latch.tap(MacKey.command, at: 0)
        XCTAssertEqual(latch.consume(), MacKey.command)
        XCTAssertEqual(latch.active, 0)

        latch.tap(MacKey.shift, at: 1)
        latch.tap(MacKey.shift, at: 2)
        XCTAssertEqual(latch.state(of: MacKey.shift), .off)

        latch.tap(MacKey.shift, at: 3)
        latch.tap(MacKey.shift, at: 3.2)
        XCTAssertEqual(latch.state(of: MacKey.shift), .locked)
        latch.tap(MacKey.option, at: 3.3)
        XCTAssertEqual(latch.consume(), MacKey.shift | MacKey.option)
        XCTAssertEqual(latch.consume(), MacKey.shift)
        latch.tap(MacKey.shift, at: 3.4)
        XCTAssertEqual(latch.active, 0)
    }

    func testShortcuts() {
        XCTAssertEqual(MacShortcut.all.map(\.key), [8, 9, 48, 49].map { MacKey(code: $0, flags: MacKey.command) })
    }

    // MARK: - Paste

    func testPasteSplitsIntoBoundedChunks() throws {
        let text = String(repeating: "Hello, world!\r\n\t", count: 20)
        let plan = try PastePlan.make(text, accepts: PastePlan.acceptsMacKeys).get()
        XCTAssertGreaterThan(plan.chunks.count, 1)
        XCTAssertEqual(plan.chunks.joined(), text)
        XCTAssertTrue(plan.chunks.allSatisfy { !$0.isEmpty && $0.utf8.count <= 32 })

        let unicode = String(repeating: "héllo wörld 👍🏽 ", count: 5)
        let wide = try PastePlan.make(unicode, accepts: RFBKeyMap.acceptsPaste).get()
        XCTAssertEqual(wide.chunks.joined(), unicode)
        XCTAssertTrue(wide.chunks.allSatisfy { $0.utf8.count <= 32 })
    }

    func testPasteAcceptsLongLeadingGrapheme() throws {
        let coder = "\u{1F469}\u{200D}\u{1F4BB}"
        XCTAssertEqual(coder.utf8.count, 11)
        XCTAssertEqual(try PastePlan.make(coder, accepts: RFBKeyMap.acceptsPaste).get().chunks, [coder])
        XCTAssertEqual(try PastePlan.make(coder + coder + "a", accepts: RFBKeyMap.acceptsPaste).get().chunks, [coder, coder, "a"])
    }

    func testPasteRejectsWholeString() {
        let tail = String(repeating: "a", count: 100)
        XCTAssertEqual(PastePlan.make("", accepts: PastePlan.acceptsMacKeys), .failure(.empty))
        XCTAssertEqual(PastePlan.make(tail + "é", accepts: PastePlan.acceptsMacKeys), .failure(.unsupported))
        for bad in ["\u{1B}", "\u{08}", "\u{7F}", "\u{85}", "\u{202E}", "\u{E000}"] {
            XCTAssertEqual(PastePlan.make(tail + bad, accepts: RFBKeyMap.acceptsPaste), .failure(.unsupported))
        }
        let limit = String(repeating: "a", count: PastePlan.maxBytes)
        XCTAssertNoThrow(try PastePlan.make(limit, accepts: PastePlan.acceptsMacKeys).get())
        XCTAssertEqual(PastePlan.make(limit + "a", accepts: PastePlan.acceptsMacKeys), .failure(.tooLong))
    }

    @MainActor
    func testPasteSenderPacesAndStops() async throws {
        let plan = try PastePlan.make(String(repeating: "x", count: 24), accepts: PastePlan.acceptsMacKeys).get()
        var log: [String] = []
        let done = await PasteSender.send(plan, wait: { log.append("wait") }) { _ in log.append("send"); return true }
        XCTAssertTrue(done)
        XCTAssertEqual(log, ["send", "wait", "send", "wait", "send"])

        var attempts = 0
        let refused = await PasteSender.send(plan, wait: {}) { _ in attempts += 1; return attempts < 2 }
        XCTAssertFalse(refused)
        XCTAssertEqual(attempts, 2)

        attempts = 0
        let cancelled = await PasteSender.send(plan, wait: { throw CancellationError() }) { _ in attempts += 1; return true }
        XCTAssertFalse(cancelled)
        XCTAssertEqual(attempts, 1)
    }

    // MARK: - Gesture guide

    func testGestureGuideShowsOnce() throws {
        let suite = "InputTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(GestureGuide.claimFirstShowing(in: defaults))
        XCTAssertFalse(GestureGuide.claimFirstShowing(in: defaults))
    }

    func testGestureGuideMentionsThreeFingerScroll() {
        for mode in TouchInputMode.allCases {
            let text = GestureGuide.items(for: mode).map { "\($0.gesture) \($0.action)".lowercased() }
            XCTAssertTrue(text.contains { $0.contains("three") && $0.contains("scroll") && $0.contains("zoomed") })
            XCTAssertTrue(text.contains { $0.contains("two-finger tap") && $0.contains("right-click") })
        }
    }
}
