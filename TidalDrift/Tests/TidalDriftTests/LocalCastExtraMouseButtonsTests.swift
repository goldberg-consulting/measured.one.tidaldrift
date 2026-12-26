import AppKit
import CoreGraphics
import XCTest
@testable import TidalDrift

final class LocalCastExtraMouseButtonsTests: XCTestCase {
    private let pointA = CGPoint(x: 0.25, y: 0.75)
    private let pointB = CGPoint(x: 0.60, y: 0.40)

    // MARK: - Viewer event mask & NSEvent capture

    func test_viewerMouseEventMask_includesOtherMouseDownUpAndDragged() {
        let mask = LocalCastViewerWindowController.capturedMouseEventMask
        XCTAssertTrue(mask.contains(.otherMouseDown))
        XCTAssertTrue(mask.contains(.otherMouseUp))
        XCTAssertTrue(mask.contains(.otherMouseDragged))
        XCTAssertTrue(mask.contains(.leftMouseDown))
        XCTAssertTrue(mask.contains(.rightMouseDown))
        XCTAssertTrue(mask.contains(.mouseMoved))
        XCTAssertTrue(mask.contains(.scrollWheel))
    }

    func test_viewerInputRouting_preservesExtraMouseButtonNumbersClickCountAndModifiers() {
        var routing = ViewerInputRouting()
        let cmdShift = CGEventFlags([.maskCommand, .maskShift]).rawValue

        for button in [2, 3, 4, 5, InputInjector.RemoteInput.maxMouseButton] {
            let down = routing.pointer(
                .otherMouseDown,
                buttonNumber: button,
                clickCount: 2,
                modifiers: cmdShift,
                at: pointA
            )
            XCTAssertEqual(
                down,
                .mouseDown(button: button, x: pointA.x, y: pointA.y, clickCount: 2, modifiers: cmdShift)
            )

            let drag = routing.pointer(
                .otherMouseDragged,
                buttonNumber: button,
                modifiers: cmdShift,
                at: pointB
            )
            XCTAssertEqual(
                drag,
                .mouseDragged(button: button, x: pointB.x, y: pointB.y, modifiers: cmdShift)
            )

            let up = routing.pointer(
                .otherMouseUp,
                buttonNumber: button,
                clickCount: 2,
                modifiers: cmdShift,
                at: pointB
            )
            XCTAssertEqual(
                up,
                .mouseUp(button: button, x: pointB.x, y: pointB.y, clickCount: 2, modifiers: cmdShift)
            )
        }
    }

    func test_viewerInputRouting_rejectsInvalidOtherMouseButtonsAndTracksSimultaneousButtons() {
        var routing = ViewerInputRouting()

        XCTAssertNil(routing.pointer(.otherMouseDown, buttonNumber: -1, at: pointA))
        XCTAssertNil(routing.pointer(.otherMouseDown, buttonNumber: 0, at: pointA))
        XCTAssertNil(routing.pointer(.otherMouseDown, buttonNumber: 1, at: pointA))
        XCTAssertNil(routing.pointer(.otherMouseDown, buttonNumber: InputInjector.RemoteInput.maxMouseButton + 1, at: pointA))

        // Holding left (0) and Back (3) together must track each independently.
        XCTAssertEqual(
            routing.pointer(.leftMouseDown, at: pointA),
            .mouseDown(button: 0, x: pointA.x, y: pointA.y)
        )
        XCTAssertEqual(
            routing.pointer(.otherMouseDown, buttonNumber: 3, at: pointA),
            .mouseDown(button: 3, x: pointA.x, y: pointA.y)
        )
        XCTAssertEqual(
            routing.pointer(.otherMouseDragged, buttonNumber: 3, at: pointB),
            .mouseDragged(button: 3, x: pointB.x, y: pointB.y)
        )
        // Releasing button 3 over local chrome (nil) releases at last video point, keeping button 0 held.
        XCTAssertEqual(
            routing.pointer(.otherMouseUp, buttonNumber: 3, at: nil),
            .mouseUp(button: 3, x: pointB.x, y: pointB.y)
        )
        XCTAssertNil(routing.pointer(.otherMouseDragged, buttonNumber: 3, at: pointA))
        XCTAssertEqual(
            routing.pointer(.leftMouseDragged, at: pointA),
            .mouseDragged(button: 0, x: pointA.x, y: pointA.y)
        )

        // Pressing Forward (4) and losing capture releases both 0 and 4.
        XCTAssertEqual(
            routing.pointer(.otherMouseDown, buttonNumber: 4, at: pointA),
            .mouseDown(button: 4, x: pointA.x, y: pointA.y)
        )
        XCTAssertEqual(
            routing.releaseAll(),
            [
                .mouseUp(button: 0, x: pointA.x, y: pointA.y),
                .mouseUp(button: 4, x: pointA.x, y: pointA.y)
            ]
        )
        XCTAssertTrue(routing.releaseAll().isEmpty)
    }

    func test_viewerInputRouting_nsEventAdapterHandlesMouseMovedAndExtraButtonsSafely() throws {
        var routing = ViewerInputRouting()

        // Plain mouseMoved NSEvent must not crash reading buttonNumber/clickCount.
        let moveCG = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: CGPoint(x: 10, y: 10),
            mouseButton: .left
        ))
        let moveNS = try XCTUnwrap(NSEvent(cgEvent: moveCG))
        XCTAssertEqual(routing.pointer(event: moveNS, at: pointA), .mouseMove(x: pointA.x, y: pointA.y))

        let cmdFlag = CGEventFlags.maskCommand.rawValue
        for button in [2, 3, 4, 5] {
            let downCG = try XCTUnwrap(InputInjector.makeMouseEvent(
                type: .otherMouseDown,
                button: button,
                location: CGPoint(x: 20, y: 20),
                clickCount: 2,
                modifiers: cmdFlag
            ))
            let dragCG = try XCTUnwrap(InputInjector.makeMouseEvent(
                type: .otherMouseDragged,
                button: button,
                location: CGPoint(x: 30, y: 30),
                modifiers: cmdFlag
            ))
            let upCG = try XCTUnwrap(InputInjector.makeMouseEvent(
                type: .otherMouseUp,
                button: button,
                location: CGPoint(x: 30, y: 30),
                clickCount: 2,
                modifiers: cmdFlag
            ))

            let downNS = try XCTUnwrap(NSEvent(cgEvent: downCG))
            let dragNS = try XCTUnwrap(NSEvent(cgEvent: dragCG))
            let upNS = try XCTUnwrap(NSEvent(cgEvent: upCG))

            XCTAssertEqual(
                routing.pointer(event: downNS, at: pointA),
                .mouseDown(button: button, x: pointA.x, y: pointA.y, clickCount: 2, modifiers: cmdFlag)
            )
            XCTAssertEqual(
                routing.pointer(event: dragNS, at: pointB),
                .mouseDragged(button: button, x: pointB.x, y: pointB.y, modifiers: cmdFlag)
            )
            XCTAssertEqual(
                routing.pointer(event: upNS, at: pointB),
                .mouseUp(button: button, x: pointB.x, y: pointB.y, clickCount: 2, modifiers: cmdFlag)
            )
        }
    }

    // MARK: - Wire encoding, decoding, and backward compatibility

    func test_remoteInput_wireRoundTrip_extraMouseButtonsClickCountAndModifiers() {
        let mods = CGEventFlags([.maskCommand, .maskAlternate]).rawValue

        for button in [0, 1, 2, 3, 4, 5, 31] {
            // Default single click without modifiers stays compact (18 bytes) for backward compatibility.
            let compactDown = InputInjector.RemoteInput.mouseDown(button: button, x: 0.25, y: 0.75)
            let compactDownData = compactDown.serialize()
            XCTAssertEqual(compactDownData.count, 18)
            XCTAssertEqual(InputInjector.RemoteInput.deserialize(compactDownData), compactDown)

            let compactUp = InputInjector.RemoteInput.mouseUp(button: button, x: 0.25, y: 0.75)
            let compactUpData = compactUp.serialize()
            XCTAssertEqual(compactUpData.count, 18)
            XCTAssertEqual(InputInjector.RemoteInput.deserialize(compactUpData), compactUp)

            // Extended clickCount / modifiers appends 10 bytes (28 bytes total) with identical 18-byte prefix.
            let extendedDown = InputInjector.RemoteInput.mouseDown(
                button: button, x: 0.25, y: 0.75, clickCount: 2, modifiers: mods
            )
            let extendedDownData = extendedDown.serialize()
            XCTAssertEqual(extendedDownData.count, 28)
            XCTAssertEqual(extendedDownData.prefix(18), compactDownData)
            XCTAssertEqual(InputInjector.RemoteInput.deserialize(extendedDownData), extendedDown)

            let extendedUp = InputInjector.RemoteInput.mouseUp(
                button: button, x: 0.25, y: 0.75, clickCount: 3, modifiers: mods
            )
            let extendedUpData = extendedUp.serialize()
            XCTAssertEqual(extendedUpData.count, 28)
            XCTAssertEqual(extendedUpData.prefix(18), compactUpData)
            XCTAssertEqual(InputInjector.RemoteInput.deserialize(extendedUpData), extendedUp)

            // Drag preserves buttonNumber and modifiers while keeping legacy 17-byte Tag 1 prefix.
            let drag = InputInjector.RemoteInput.mouseDragged(button: button, x: 0.5, y: 0.25, modifiers: mods)
            let dragData = drag.serialize()
            XCTAssertEqual(dragData.count, 26)
            XCTAssertEqual(dragData.prefix(17), InputInjector.RemoteInput.mouseMove(x: 0.5, y: 0.25).serialize())
            XCTAssertEqual(InputInjector.RemoteInput.deserialize(dragData), drag)

            // Non-zero-startIndex slices decode identically.
            let framed = Data([0xDE, 0xAD]) + dragData
            XCTAssertEqual(InputInjector.RemoteInput.deserialize(framed[2...]), drag)
        }

        // Plain mouseMove without modifiers stays 17 bytes; with modifiers uses 0xFF sentinel (26 bytes).
        let plainMove = InputInjector.RemoteInput.mouseMove(x: 0.1, y: 0.9)
        XCTAssertEqual(plainMove.serialize().count, 17)
        XCTAssertEqual(InputInjector.RemoteInput.deserialize(plainMove.serialize()), plainMove)

        let modMove = InputInjector.RemoteInput.mouseMove(x: 0.1, y: 0.9, modifiers: mods)
        let modMoveData = modMove.serialize()
        XCTAssertEqual(modMoveData.count, 26)
        XCTAssertEqual(modMoveData[17], 0xFF)
        XCTAssertEqual(InputInjector.RemoteInput.deserialize(modMoveData), modMove)
    }

    func test_remoteInput_wireBackwardCompatibilityAndTruncationValidation() {
        // Legacy 17-byte mobile/old-client mouseMove and 18-byte mouseDown/mouseUp.
        var legacyMove = Data([1])
        for value in [0.5, 0.25] {
            withUnsafeBytes(of: value.bitPattern.bigEndian) { legacyMove.append(contentsOf: $0) }
        }
        XCTAssertEqual(legacyMove.count, 17)
        XCTAssertEqual(InputInjector.RemoteInput.deserialize(legacyMove), .mouseMove(x: 0.5, y: 0.25))

        var legacyRightDown = Data([2, 1])
        for value in [0.5, 0.25] {
            withUnsafeBytes(of: value.bitPattern.bigEndian) { legacyRightDown.append(contentsOf: $0) }
        }
        XCTAssertEqual(legacyRightDown.count, 18)
        XCTAssertEqual(
            InputInjector.RemoteInput.deserialize(legacyRightDown),
            .mouseDown(button: 1, x: 0.5, y: 0.25, clickCount: 1, modifiers: 0)
        )

        // Truncated extended drag (18...25 bytes) must be rejected.
        let fullDrag = InputInjector.RemoteInput.mouseDragged(button: 3, x: 0.5, y: 0.5).serialize()
        for count in 18..<26 {
            XCTAssertNil(InputInjector.RemoteInput.deserialize(Data(fullDrag.prefix(count))))
        }

        // Out-of-range drag button (32...0xFE) must be rejected.
        var badDrag = fullDrag
        badDrag[17] = UInt8(InputInjector.RemoteInput.maxMouseButton + 1)
        XCTAssertNil(InputInjector.RemoteInput.deserialize(badDrag))
        badDrag[17] = 0xFE
        XCTAssertNil(InputInjector.RemoteInput.deserialize(badDrag))

        // Truncated extended mouseDown/mouseUp (19...27 bytes) must be rejected.
        let fullDown = InputInjector.RemoteInput.mouseDown(
            button: 4, x: 0.5, y: 0.5, clickCount: 2, modifiers: CGEventFlags.maskShift.rawValue
        ).serialize()
        for count in 19..<28 {
            XCTAssertNil(InputInjector.RemoteInput.deserialize(Data(fullDown.prefix(count))))
        }
    }

    // MARK: - Coalescer and rate limiter preservation

    func test_viewerInputCoalescer_preservesExtraMouseClicksAndDragButtonNumbers() {
        var emitted: [InputInjector.RemoteInput] = []
        let coalescer = ViewerInputCoalescer(flushIntervalSeconds: 0.05, queue: .main) { emitted.append($0) }
        let shift = CGEventFlags.maskShift.rawValue

        // Move -> Back button press flushes move first and emits button 3 immediately.
        coalescer.enqueue(.mouseMove(x: 0.1, y: 0.2))
        coalescer.enqueue(.mouseDown(button: 3, x: 0.1, y: 0.2, clickCount: 1, modifiers: shift))
        XCTAssertEqual(emitted, [
            .mouseMove(x: 0.1, y: 0.2),
            .mouseDown(button: 3, x: 0.1, y: 0.2, clickCount: 1, modifiers: shift)
        ])

        // Rapid drags on button 3 coalesce while preserving button 3 and modifiers.
        emitted.removeAll()
        coalescer.enqueue(.mouseDragged(button: 3, x: 0.2, y: 0.2, modifiers: shift))
        coalescer.enqueue(.mouseDragged(button: 3, x: 0.3, y: 0.25, modifiers: shift))
        XCTAssertTrue(emitted.isEmpty)

        // Switching to a drag on button 4 flushes button 3's drag instead of overwriting its buttonNumber.
        coalescer.enqueue(.mouseDragged(button: 4, x: 0.4, y: 0.3))
        XCTAssertEqual(emitted, [
            .mouseDragged(button: 3, x: 0.3, y: 0.25, modifiers: shift)
        ])

        // Button 4 release flushes button 4's drag first, then emits mouseUp(button: 4) immediately.
        emitted.removeAll()
        coalescer.enqueue(.mouseUp(button: 4, x: 0.4, y: 0.3))
        XCTAssertEqual(emitted, [
            .mouseDragged(button: 4, x: 0.4, y: 0.3),
            .mouseUp(button: 4, x: 0.4, y: 0.3)
        ])

        // Rapid extra-button clicks (middle, back, forward, button 5) are never dropped.
        emitted.removeAll()
        for button in [2, 3, 4, 5] {
            coalescer.enqueue(.mouseDown(button: button, x: 0.5, y: 0.5))
            coalescer.enqueue(.mouseUp(button: button, x: 0.5, y: 0.5))
        }
        XCTAssertEqual(emitted.count, 8)
        XCTAssertEqual(emitted[0], .mouseDown(button: 2, x: 0.5, y: 0.5))
        XCTAssertEqual(emitted[2], .mouseDown(button: 3, x: 0.5, y: 0.5))
        XCTAssertEqual(emitted[4], .mouseDown(button: 4, x: 0.5, y: 0.5))
        XCTAssertEqual(emitted[6], .mouseDown(button: 5, x: 0.5, y: 0.5))
    }

    func test_inputRateLimiter_neverStarvesExtraMouseClicksDuringDragFlood() {
        let limiter = InputRateLimiter(maxPerSecond: 120)
        let drag = InputInjector.RemoteInput.mouseDragged(button: 3, x: 0.4, y: 0.6)

        // Exhaust the continuous token bucket with a 1000 Hz drag flood.
        var acceptedDrags = 0
        for ms in 0..<200 {
            if limiter.shouldAllow(drag, at: 20.0 + Double(ms) * 0.001) {
                acceptedDrags += 1
            }
        }
        XCTAssertGreaterThan(acceptedDrags, 15)

        // Discrete presses and releases for middle, back, forward, and button 5 must still pass.
        for button in [2, 3, 4, 5] {
            XCTAssertTrue(
                limiter.shouldAllow(.mouseDown(button: button, x: 0.4, y: 0.6), at: 20.1),
                "otherMouseDown for button \(button) must not be starved by pointer/drag flood"
            )
            XCTAssertTrue(
                limiter.shouldAllow(.mouseUp(button: button, x: 0.4, y: 0.6), at: 20.1),
                "otherMouseUp for button \(button) must not be starved by pointer/drag flood"
            )
        }
    }

    // MARK: - InputInjector CGEvent construction

    func test_inputInjector_buildsCGEventsWithExactButtonNumberClickStateAndModifiers() throws {
        let injector = InputInjector()
        injector.captureBounds = CGRect(x: 100, y: 200, width: 1000, height: 500)
        let expectedLocation = CGPoint(x: 350, y: 575) // x=0.25, y=0.75 in bounds
        let rawModifiers: UInt64 = 0xFFFF_0000_0000_0001
            | CGEventFlags.maskCommand.rawValue
            | CGEventFlags.maskShift.rawValue

        for button in [2, 3, 4, 5] {
            let downEvent = try XCTUnwrap(injector.makeMouseEvent(
                for: .mouseDown(button: button, x: 0.25, y: 0.75, clickCount: 2, modifiers: rawModifiers)
            ))
            XCTAssertEqual(downEvent.type, .otherMouseDown)
            XCTAssertEqual(downEvent.location, expectedLocation)
            XCTAssertEqual(downEvent.getIntegerValueField(.mouseEventButtonNumber), Int64(button))
            XCTAssertEqual(downEvent.getIntegerValueField(.mouseEventClickState), 2)
            XCTAssertEqual(downEvent.flags, [.maskCommand, .maskShift])

            let dragEvent = try XCTUnwrap(injector.makeMouseEvent(
                for: .mouseDragged(button: button, x: 0.6, y: 0.4, modifiers: rawModifiers)
            ))
            XCTAssertEqual(dragEvent.type, .otherMouseDragged)
            XCTAssertEqual(dragEvent.location, CGPoint(x: 700, y: 400))
            XCTAssertEqual(dragEvent.getIntegerValueField(.mouseEventButtonNumber), Int64(button))
            XCTAssertEqual(dragEvent.flags, [.maskCommand, .maskShift])

            let upEvent = try XCTUnwrap(injector.makeMouseEvent(
                for: .mouseUp(button: button, x: 0.6, y: 0.4, clickCount: 2, modifiers: rawModifiers)
            ))
            XCTAssertEqual(upEvent.type, .otherMouseUp)
            XCTAssertEqual(upEvent.location, CGPoint(x: 700, y: 400))
            XCTAssertEqual(upEvent.getIntegerValueField(.mouseEventButtonNumber), Int64(button))
            XCTAssertEqual(upEvent.getIntegerValueField(.mouseEventClickState), 2)
            XCTAssertEqual(upEvent.flags, [.maskCommand, .maskShift])
        }

        // Left (0) and right (1) still construct native left/right CGEvents with click state.
        let leftDown = try XCTUnwrap(injector.makeMouseEvent(
            for: .mouseDown(button: 0, x: 0.25, y: 0.75, clickCount: 3)
        ))
        XCTAssertEqual(leftDown.type, .leftMouseDown)
        XCTAssertEqual(leftDown.getIntegerValueField(.mouseEventButtonNumber), 0)
        XCTAssertEqual(leftDown.getIntegerValueField(.mouseEventClickState), 3)

        let rightDown = try XCTUnwrap(injector.makeMouseEvent(
            for: .mouseDown(button: 1, x: 0.25, y: 0.75, clickCount: 1)
        ))
        XCTAssertEqual(rightDown.type, .rightMouseDown)
        XCTAssertEqual(rightDown.getIntegerValueField(.mouseEventButtonNumber), 1)

        // Out-of-range button numbers are rejected cleanly.
        XCTAssertNil(injector.makeMouseEvent(for: .mouseDown(button: -1, x: 0.5, y: 0.5)))
        XCTAssertNil(injector.makeMouseEvent(for: .mouseDown(button: InputInjector.RemoteInput.maxMouseButton + 1, x: 0.5, y: 0.5)))
    }

    func test_inputInjector_promotesLegacyMouseMoveDuringHeldExtraButtonsAndTracksMultiButtonRelease() throws {
        let injector = InputInjector()
        injector.captureBounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)

        // Hold left (0), then hold Back (3). Legacy mouseMove promotes to button 3 drag.
        _ = try XCTUnwrap(injector.makeMouseEvent(for: .mouseDown(button: 0, x: 0.1, y: 0.1)))
        _ = try XCTUnwrap(injector.makeMouseEvent(for: .mouseDown(button: 3, x: 0.1, y: 0.1)))

        let drag3 = try XCTUnwrap(injector.makeMouseEvent(for: .mouseMove(x: 0.2, y: 0.2)))
        XCTAssertEqual(drag3.type, .otherMouseDragged)
        XCTAssertEqual(drag3.getIntegerValueField(.mouseEventButtonNumber), 3)

        // Releasing Back (3) leaves left (0) held, so legacy mouseMove falls back to leftMouseDragged.
        _ = try XCTUnwrap(injector.makeMouseEvent(for: .mouseUp(button: 3, x: 0.2, y: 0.2)))
        let drag0 = try XCTUnwrap(injector.makeMouseEvent(for: .mouseMove(x: 0.3, y: 0.3)))
        XCTAssertEqual(drag0.type, .leftMouseDragged)
        XCTAssertEqual(drag0.getIntegerValueField(.mouseEventButtonNumber), 0)

        // Releasing left (0) returns to plain mouseMoved.
        _ = try XCTUnwrap(injector.makeMouseEvent(for: .mouseUp(button: 0, x: 0.3, y: 0.3)))
        let plainMove = try XCTUnwrap(injector.makeMouseEvent(for: .mouseMove(x: 0.4, y: 0.4)))
        XCTAssertEqual(plainMove.type, .mouseMoved)
    }
}
