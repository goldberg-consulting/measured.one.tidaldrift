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
}
