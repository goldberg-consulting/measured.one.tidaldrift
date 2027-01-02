import XCTest
import CoreGraphics
@testable import TidalDrift

final class RemoteKeyboardTapTests: XCTestCase {
    private struct ForwardedKey: Equatable {
        let keyCode: UInt16
        let modifiers: UInt64
        let down: Bool
    }

    private func makeKeyEvent(
        keyCode: UInt16,
        keyDown: Bool,
        flags: CGEventFlags
    ) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: keyDown))
        event.flags = flags
        return event
    }

    func test_classifySpacesShortcut_handlesArrowFlagsAndModifierCombinations() {
        let arrowAutoFlags: CGEventFlags = [.maskNumericPad, .maskSecondaryFn]

        for keyCode: UInt16 in [123, 124, 126] {
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union(.maskControl),
                    keepLocal: true
                ),
                .passThroughLocal
            )

            // Caps Lock must not break bare Control + Arrow Space switching.
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union([.maskControl, .maskAlphaShift]),
                    keepLocal: true
                ),
                .passThroughLocal
            )

            let expectedStripped = UInt64(
                CGEventFlags([.maskControl, .maskSecondaryFn]).rawValue
            )
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union([.maskControl, .maskShift]),
                    keepLocal: true
                ),
                .forwardRemoteSpaceSwitch(modifiers: expectedStripped)
            )

            // Extra chord modifiers (Option/Command) stay untouched for remote apps.
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union([.maskControl, .maskAlternate]),
                    keepLocal: true
                ),
                .none
            )
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union([.maskControl, .maskCommand]),
                    keepLocal: true
                ),
                .none
            )
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union([.maskControl, .maskShift, .maskAlternate]),
                    keepLocal: true
                ),
                .none
            )
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union([.maskControl, .maskShift, .maskCommand]),
                    keepLocal: true
                ),
                .none
            )
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union(.maskShift),
                    keepLocal: true
                ),
                .none
            )

            // Disabled mode forwards everything untouched.
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union(.maskControl),
                    keepLocal: false
                ),
                .none
            )
            XCTAssertEqual(
                RemoteKeyboardTap.classifySpacesShortcut(
                    keyCode: keyCode,
                    flags: arrowAutoFlags.union([.maskControl, .maskShift]),
                    keepLocal: false
                ),
                .none
            )
        }

        // Control + Down (125) is not part of Space switching.
        XCTAssertEqual(
            RemoteKeyboardTap.classifySpacesShortcut(
                keyCode: 125,
                flags: arrowAutoFlags.union(.maskControl),
                keepLocal: true
            ),
            .none
        )
        XCTAssertEqual(
            RemoteKeyboardTap.classifySpacesShortcut(
                keyCode: 125,
                flags: arrowAutoFlags.union([.maskControl, .maskShift]),
                keepLocal: true
            ),
            .none
        )
    }

    @MainActor
    func test_bareControlSpaceArrowsPassThroughLocallyAndReleaseHeldControl() throws {
        let tap = RemoteKeyboardTap()
        tap.shouldCapture = { true }
        tap.shouldKeepSpacesShortcutsLocal = { true }

        var forwarded: [ForwardedKey] = []
        tap.onKey = { keyCode, modifiers, down in
            forwarded.append(ForwardedKey(keyCode: keyCode, modifiers: modifiers, down: down))
        }

        let ctrlMask = UInt64(CGEventFlags.maskControl.rawValue)

        for keyCode: UInt16 in [123, 124, 126] {
            forwarded.removeAll()

            // Press left Control (59) -> forwarded to host.
            let ctrlDown = try makeKeyEvent(keyCode: 59, keyDown: true, flags: .maskControl)
            XCTAssertNil(tap.handle(type: .flagsChanged, event: ctrlDown))
            XCTAssertEqual(forwarded, [ForwardedKey(keyCode: 59, modifiers: ctrlMask, down: true)])

            // Press Control + Arrow -> passes through locally and releases Control on host.
            let arrowFlags: CGEventFlags = [.maskControl, .maskNumericPad, .maskSecondaryFn]
            let arrowDown = try makeKeyEvent(keyCode: keyCode, keyDown: true, flags: arrowFlags)
            XCTAssertNotNil(tap.handle(type: .keyDown, event: arrowDown))
            XCTAssertEqual(forwarded, [
                ForwardedKey(keyCode: 59, modifiers: ctrlMask, down: true),
                ForwardedKey(keyCode: 59, modifiers: 0, down: false)
            ])

            // Release Arrow while Control is still held -> also passes through locally.
            let arrowUp = try makeKeyEvent(keyCode: keyCode, keyDown: false, flags: arrowFlags)
            XCTAssertNotNil(tap.handle(type: .keyUp, event: arrowUp))
            XCTAssertEqual(forwarded.count, 2)
        }

        // Releasing Control before Arrow still lets the matching Arrow key-up pass through locally.
        forwarded.removeAll()
        let ctrlDown = try makeKeyEvent(keyCode: 59, keyDown: true, flags: .maskControl)
        XCTAssertNil(tap.handle(type: .flagsChanged, event: ctrlDown))
        let rightDown = try makeKeyEvent(
            keyCode: 124,
            keyDown: true,
            flags: [.maskControl, .maskNumericPad, .maskSecondaryFn]
        )
        XCTAssertNotNil(tap.handle(type: .keyDown, event: rightDown))
        let ctrlUp = try makeKeyEvent(keyCode: 59, keyDown: false, flags: [])
        XCTAssertNil(tap.handle(type: .flagsChanged, event: ctrlUp))
        let rightUpAfterCtrlUp = try makeKeyEvent(
            keyCode: 124,
            keyDown: false,
            flags: [.maskNumericPad, .maskSecondaryFn]
        )
        XCTAssertNotNil(tap.handle(type: .keyUp, event: rightUpAfterCtrlUp))
        XCTAssertFalse(forwarded.contains(where: { $0.keyCode == 124 }))
    }

    @MainActor
    func test_controlShiftSpaceArrowsForwardAsCleanControlArrowsAndReleaseShift() throws {
        let tap = RemoteKeyboardTap()
        tap.shouldCapture = { true }
        tap.shouldKeepSpacesShortcutsLocal = { true }

        var forwarded: [ForwardedKey] = []
        tap.onKey = { keyCode, modifiers, down in
            forwarded.append(ForwardedKey(keyCode: keyCode, modifiers: modifiers, down: down))
        }

        let ctrlMask = UInt64(CGEventFlags.maskControl.rawValue)
        let ctrlShiftMask = UInt64(CGEventFlags([.maskControl, .maskShift]).rawValue)
        let strippedArrowMods = UInt64(CGEventFlags([.maskControl, .maskSecondaryFn]).rawValue)

        for (shiftKeyCode, arrowKeyCode): (UInt16, UInt16) in [(56, 123), (56, 124), (60, 126)] {
            forwarded.removeAll()

            let ctrlDown = try makeKeyEvent(keyCode: 59, keyDown: true, flags: .maskControl)
            XCTAssertNil(tap.handle(type: .flagsChanged, event: ctrlDown))

            let shiftDown = try makeKeyEvent(
                keyCode: shiftKeyCode,
                keyDown: true,
                flags: [.maskControl, .maskShift]
            )
            XCTAssertNil(tap.handle(type: .flagsChanged, event: shiftDown))

            let arrowFlags: CGEventFlags = [.maskControl, .maskShift, .maskNumericPad, .maskSecondaryFn]
            let arrowDown = try makeKeyEvent(keyCode: arrowKeyCode, keyDown: true, flags: arrowFlags)
            XCTAssertNil(tap.handle(type: .keyDown, event: arrowDown))

            let arrowUp = try makeKeyEvent(keyCode: arrowKeyCode, keyDown: false, flags: arrowFlags)
            XCTAssertNil(tap.handle(type: .keyUp, event: arrowUp))

            XCTAssertEqual(forwarded, [
                ForwardedKey(keyCode: 59, modifiers: ctrlMask, down: true),
                ForwardedKey(keyCode: shiftKeyCode, modifiers: ctrlShiftMask, down: true),
                ForwardedKey(keyCode: shiftKeyCode, modifiers: strippedArrowMods, down: false),
                ForwardedKey(keyCode: arrowKeyCode, modifiers: strippedArrowMods, down: true),
                ForwardedKey(keyCode: arrowKeyCode, modifiers: strippedArrowMods, down: false)
            ])
            XCTAssertEqual(strippedArrowMods & UInt64(CGEventFlags.maskShift.rawValue), 0)

            // Clean up Control for the next iteration.
            let ctrlUp = try makeKeyEvent(keyCode: 59, keyDown: false, flags: [])
            XCTAssertNil(tap.handle(type: .flagsChanged, event: ctrlUp))
        }
    }

    @MainActor
    func test_controlShiftRemoteSpaceSwitchHandlesShiftReleasedBeforeArrow() throws {
        let tap = RemoteKeyboardTap()
        tap.shouldCapture = { true }
        tap.shouldKeepSpacesShortcutsLocal = { true }

        var forwarded: [ForwardedKey] = []
        tap.onKey = { keyCode, modifiers, down in
            forwarded.append(ForwardedKey(keyCode: keyCode, modifiers: modifiers, down: down))
        }

        let strippedMods = UInt64(CGEventFlags([.maskControl, .maskSecondaryFn]).rawValue)

        let ctrlDown = try makeKeyEvent(keyCode: 59, keyDown: true, flags: .maskControl)
        XCTAssertNil(tap.handle(type: .flagsChanged, event: ctrlDown))
        let shiftDown = try makeKeyEvent(keyCode: 56, keyDown: true, flags: [.maskControl, .maskShift])
        XCTAssertNil(tap.handle(type: .flagsChanged, event: shiftDown))

        let rightDown = try makeKeyEvent(
            keyCode: 124,
            keyDown: true,
            flags: [.maskControl, .maskShift, .maskNumericPad, .maskSecondaryFn]
        )
        XCTAssertNil(tap.handle(type: .keyDown, event: rightDown))

        // User releases Shift before releasing Right Arrow.
        let shiftUp = try makeKeyEvent(keyCode: 56, keyDown: false, flags: .maskControl)
        XCTAssertNil(tap.handle(type: .flagsChanged, event: shiftUp))

        // Right Arrow key-up now carries only Control, but must still finish on the remote host
        // rather than being treated as a local Space switch.
        let rightUp = try makeKeyEvent(
            keyCode: 124,
            keyDown: false,
            flags: [.maskControl, .maskNumericPad, .maskSecondaryFn]
        )
        XCTAssertNil(tap.handle(type: .keyUp, event: rightUp))

        XCTAssertEqual(
            forwarded.last,
            ForwardedKey(keyCode: 124, modifiers: strippedMods, down: false)
        )
    }

    @MainActor
    func test_whenLocalSpacesDisabledAllControlArrowsForwardUnmodified() throws {
        let tap = RemoteKeyboardTap()
        tap.shouldCapture = { true }
        tap.shouldKeepSpacesShortcutsLocal = { false }

        var forwarded: [ForwardedKey] = []
        tap.onKey = { keyCode, modifiers, down in
            forwarded.append(ForwardedKey(keyCode: keyCode, modifiers: modifiers, down: down))
        }

        let ctrlRight = try makeKeyEvent(
            keyCode: 124,
            keyDown: true,
            flags: [.maskControl, .maskNumericPad, .maskSecondaryFn]
        )
        XCTAssertNil(tap.handle(type: .keyDown, event: ctrlRight))

        let ctrlShiftRight = try makeKeyEvent(
            keyCode: 124,
            keyDown: true,
            flags: [.maskControl, .maskShift, .maskNumericPad, .maskSecondaryFn]
        )
        XCTAssertNil(tap.handle(type: .keyDown, event: ctrlShiftRight))

        XCTAssertEqual(forwarded, [
            ForwardedKey(
                keyCode: 124,
                modifiers: UInt64(CGEventFlags([.maskControl, .maskSecondaryFn]).rawValue),
                down: true
            ),
            ForwardedKey(
                keyCode: 124,
                modifiers: UInt64(CGEventFlags([.maskControl, .maskShift, .maskSecondaryFn]).rawValue),
                down: true
            )
        ])
    }

    @MainActor
    func test_controlOptionArrowsAndControlDownRemainUnmodifiedWhenLocalSpacesActive() throws {
        let tap = RemoteKeyboardTap()
        tap.shouldCapture = { true }
        tap.shouldKeepSpacesShortcutsLocal = { true }

        var forwarded: [ForwardedKey] = []
        tap.onKey = { keyCode, modifiers, down in
            forwarded.append(ForwardedKey(keyCode: keyCode, modifiers: modifiers, down: down))
        }

        let ctrlOptLeft = try makeKeyEvent(
            keyCode: 123,
            keyDown: true,
            flags: [.maskControl, .maskAlternate, .maskNumericPad, .maskSecondaryFn]
        )
        XCTAssertNil(tap.handle(type: .keyDown, event: ctrlOptLeft))

        let ctrlDownArrow = try makeKeyEvent(
            keyCode: 125,
            keyDown: true,
            flags: [.maskControl, .maskNumericPad, .maskSecondaryFn]
        )
        XCTAssertNil(tap.handle(type: .keyDown, event: ctrlDownArrow))

        XCTAssertEqual(forwarded, [
            ForwardedKey(
                keyCode: 123,
                modifiers: UInt64(CGEventFlags([.maskControl, .maskAlternate, .maskSecondaryFn]).rawValue),
                down: true
            ),
            ForwardedKey(
                keyCode: 125,
                modifiers: UInt64(CGEventFlags([.maskControl, .maskSecondaryFn]).rawValue),
                down: true
            )
        ])
    }
}
