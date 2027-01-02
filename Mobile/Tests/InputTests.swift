import XCTest

final class InputTests: XCTestCase {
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
