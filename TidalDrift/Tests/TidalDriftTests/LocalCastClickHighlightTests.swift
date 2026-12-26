import AppKit
import CoreGraphics
import XCTest
@testable import TidalDrift

final class LocalCastClickHighlightTests: XCTestCase {

    // MARK: - Multi-click clickState & eventNumber

    func testSingleDoubleAndTripleClickSetMatchingClickStateOnDownDragAndUp() throws {
        var builder = RemotePointerEventBuilder(
            maxClickDistance: 5.0,
            doubleClickIntervalProvider: { 0.5 }
        )
        let origin = CGPoint(x: 320, y: 240)

        // Move first so cursor is already positioned at origin.
        let initialMoves = builder.makeMoveEvents(to: origin)
        XCTAssertEqual(initialMoves.count, 1)
        XCTAssertEqual(initialMoves[0].type, .mouseMoved)

        // Click 1: single click.
        let down1 = builder.makeMouseDownEvents(button: 0, at: origin, timestamp: 10.0)
        XCTAssertEqual(down1.count, 1, "No redundant mouseMoved when cursor is already at click point")
        XCTAssertEqual(down1[0].type, .leftMouseDown)
        XCTAssertEqual(down1[0].getIntegerValueField(.mouseEventClickState), 1)
        let eventNum1 = down1[0].getIntegerValueField(.mouseEventNumber)
        XCTAssertGreaterThan(eventNum1, 0)

        let up1 = builder.makeMouseUpEvents(button: 0, at: origin)
        XCTAssertEqual(up1.count, 1)
        XCTAssertEqual(up1[0].type, .leftMouseUp)
        XCTAssertEqual(up1[0].getIntegerValueField(.mouseEventClickState), 1, "mouseUp must carry clickState 1, never 0")
        XCTAssertEqual(up1[0].getIntegerValueField(.mouseEventNumber), eventNum1)

        // Click 2 within double-click interval and <= 5pt hand jitter: double-click (word highlight).
        let jittered = CGPoint(x: origin.x + 3, y: origin.y - 2)
        let down2 = builder.makeMouseDownEvents(button: 0, at: jittered, timestamp: 10.22)
        let down2Event = try XCTUnwrap(down2.last)
        XCTAssertEqual(down2Event.type, .leftMouseDown)
        XCTAssertEqual(down2Event.getIntegerValueField(.mouseEventClickState), 2)
        let eventNum2 = down2Event.getIntegerValueField(.mouseEventNumber)
        XCTAssertEqual(eventNum2, eventNum1 + 1)

        // Small micro-drag within threshold during double-click carries clickState 2.
        let microDrag = builder.makeMoveEvents(to: CGPoint(x: jittered.x + 1, y: jittered.y))
        XCTAssertEqual(microDrag.count, 1)
        XCTAssertEqual(microDrag[0].type, .leftMouseDragged)
        XCTAssertEqual(microDrag[0].getIntegerValueField(.mouseEventClickState), 2)
        XCTAssertEqual(microDrag[0].getIntegerValueField(.mouseEventNumber), eventNum2)

        let up2 = builder.makeMouseUpEvents(button: 0, at: CGPoint(x: jittered.x + 1, y: jittered.y))
        XCTAssertEqual(up2.count, 1)
        XCTAssertEqual(up2[0].type, .leftMouseUp)
        XCTAssertEqual(up2[0].getIntegerValueField(.mouseEventClickState), 2)
        XCTAssertEqual(up2[0].getIntegerValueField(.mouseEventNumber), eventNum2)

        // Click 3 within interval: triple-click (line/paragraph highlight).
        let down3 = builder.makeMouseDownEvents(button: 0, at: origin, timestamp: 10.42)
        let down3Event = try XCTUnwrap(down3.last)
        XCTAssertEqual(down3Event.getIntegerValueField(.mouseEventClickState), 3)
        let eventNum3 = down3Event.getIntegerValueField(.mouseEventNumber)
        XCTAssertEqual(eventNum3, eventNum2 + 1)

        let up3 = builder.makeMouseUpEvents(button: 0, at: origin)
        XCTAssertEqual(up3.count, 1)
        XCTAssertEqual(up3[0].getIntegerValueField(.mouseEventClickState), 3)
        XCTAssertEqual(up3[0].getIntegerValueField(.mouseEventNumber), eventNum3)
    }

    func testMultiClickResetsOnTimeoutDistanceMoveDragAndButtonChange() throws {
        var builder = RemotePointerEventBuilder(
            maxClickDistance: 5.0,
            doubleClickIntervalProvider: { 0.5 }
        )
        let p = CGPoint(x: 100, y: 100)

        // 1. Timeout resets clickCount back to 1.
        _ = builder.makeMouseDownEvents(button: 0, at: p, timestamp: 1.0)
        _ = builder.makeMouseUpEvents(button: 0, at: p)
        let afterTimeout = try XCTUnwrap(builder.makeMouseDownEvents(button: 0, at: p, timestamp: 1.6).last)
        XCTAssertEqual(afterTimeout.getIntegerValueField(.mouseEventClickState), 1)
        _ = builder.makeMouseUpEvents(button: 0, at: p)

        // 2. Clicking > 5pt away resets clickCount to 1.
        let farClick = try XCTUnwrap(builder.makeMouseDownEvents(button: 0, at: CGPoint(x: 110, y: 100), timestamp: 1.7).last)
        XCTAssertEqual(farClick.getIntegerValueField(.mouseEventClickState), 1)
        _ = builder.makeMouseUpEvents(button: 0, at: CGPoint(x: 110, y: 100))

        // 3. Moving away and returning within 0.5s resets clickCount to 1.
        _ = builder.makeMoveEvents(to: CGPoint(x: 200, y: 200))
        _ = builder.makeMoveEvents(to: CGPoint(x: 110, y: 100))
        let afterMoveAway = try XCTUnwrap(builder.makeMouseDownEvents(button: 0, at: CGPoint(x: 110, y: 100), timestamp: 1.8).last)
        XCTAssertEqual(afterMoveAway.getIntegerValueField(.mouseEventClickState), 1)
        _ = builder.makeMouseUpEvents(button: 0, at: CGPoint(x: 110, y: 100))

        // 4. Dragging past threshold invalidates multi-click even if next click lands at start point.
        _ = builder.makeMouseDownEvents(button: 0, at: p, timestamp: 2.0)
        _ = builder.makeMoveEvents(to: CGPoint(x: 160, y: 100))
        _ = builder.makeMouseUpEvents(button: 0, at: CGPoint(x: 160, y: 100))
        let afterDrag = try XCTUnwrap(builder.makeMouseDownEvents(button: 0, at: p, timestamp: 2.1).last)
        XCTAssertEqual(afterDrag.getIntegerValueField(.mouseEventClickState), 1)
        _ = builder.makeMouseUpEvents(button: 0, at: p)

        // 5. Different mouse button resets clickCount to 1.
        let rightClick = try XCTUnwrap(builder.makeMouseDownEvents(button: 1, at: p, timestamp: 2.2).last)
        XCTAssertEqual(rightClick.type, .rightMouseDown)
        XCTAssertEqual(rightClick.getIntegerValueField(.mouseEventClickState), 1)
        _ = builder.makeMouseUpEvents(button: 1, at: p)

        // 6. Reset clears click chain and held state.
        _ = builder.makeMouseDownEvents(button: 0, at: p, timestamp: 3.0)
        XCTAssertEqual(builder.heldButton, 0)
        builder.reset()
        XCTAssertNil(builder.heldButton)
        XCTAssertNil(builder.lastPointerPoint)
        let afterReset = try XCTUnwrap(builder.makeMouseDownEvents(button: 0, at: p, timestamp: 3.1).last)
        XCTAssertEqual(afterReset.getIntegerValueField(.mouseEventClickState), 1)
    }

    // MARK: - Pre-click Positioning, Drag Deltas, & Final Drag Synthesis

    func testMouseDownSynthesizesPreClickMoveWhenCursorNotYetAtTarget() {
        var builder = RemotePointerEventBuilder(doubleClickIntervalProvider: { 0.5 })

        // First ever click with no prior mouseMove emits mouseMoved + leftMouseDown.
        let first = builder.makeMouseDownEvents(button: 0, at: CGPoint(x: 200, y: 150), timestamp: 1.0)
        XCTAssertEqual(first.count, 2)
        XCTAssertEqual(first[0].type, .mouseMoved)
        XCTAssertEqual(first[0].location, CGPoint(x: 200, y: 150))
        XCTAssertEqual(first[1].type, .leftMouseDown)
        XCTAssertEqual(first[1].location, CGPoint(x: 200, y: 150))
        _ = builder.makeMouseUpEvents(button: 0, at: CGPoint(x: 200, y: 150))

        // Jumped click (e.g. preceding mouseMove packet dropped on UDP) emits move with exact delta first.
        let jumped = builder.makeMouseDownEvents(button: 0, at: CGPoint(x: 350, y: 200), timestamp: 2.0)
        XCTAssertEqual(jumped.count, 2)
        XCTAssertEqual(jumped[0].type, .mouseMoved)
        XCTAssertEqual(jumped[0].getIntegerValueField(.mouseEventDeltaX), 150)
        XCTAssertEqual(jumped[0].getIntegerValueField(.mouseEventDeltaY), 50)
        XCTAssertEqual(jumped[1].type, .leftMouseDown)
        XCTAssertEqual(jumped[1].getIntegerValueField(.mouseEventClickState), 1)
    }

    func testDragEmitsRealDeltasWithSubpixelAccumulationAndSynthesizesFinalDragBeforeMouseUp() throws {
        var builder = RemotePointerEventBuilder(doubleClickIntervalProvider: { 0.5 })
        let start = CGPoint(x: 100, y: 100)

        _ = builder.makeMoveEvents(to: start)
        let down = builder.makeMouseDownEvents(button: 0, at: start, timestamp: 1.0)
        let eventNum = try XCTUnwrap(down.last?.getIntegerValueField(.mouseEventNumber))

        // Slow sub-pixel drags (0.6pt x 5 = 3.0pt total) accumulate fractional remainders without loss.
        var totalDeltaX: Int64 = 0
        for step in 1...5 {
            let drag = builder.makeMoveEvents(to: CGPoint(x: 100.0 + Double(step) * 0.6, y: 100.0))
            XCTAssertEqual(drag.count, 1)
            XCTAssertEqual(drag[0].type, .leftMouseDragged)
            XCTAssertEqual(drag[0].getIntegerValueField(.mouseEventNumber), eventNum)
            totalDeltaX += drag[0].getIntegerValueField(.mouseEventDeltaX)
        }
        XCTAssertEqual(totalDeltaX, 3)

        // Simulate final mouseMove dropped over UDP: mouseUp lands at (260, 125).
        // Builder must synthesize a closing .leftMouseDragged before .leftMouseUp.
        let end = CGPoint(x: 260, y: 125)
        let release = builder.makeMouseUpEvents(button: 0, at: end)
        XCTAssertEqual(release.count, 2)
        XCTAssertEqual(release[0].type, .leftMouseDragged)
        XCTAssertEqual(release[0].location, end)
        XCTAssertEqual(release[0].getIntegerValueField(.mouseEventDeltaX), 157)
        XCTAssertEqual(release[0].getIntegerValueField(.mouseEventDeltaY), 25)
        XCTAssertEqual(release[0].getIntegerValueField(.mouseEventClickState), 1)
        XCTAssertEqual(release[0].getIntegerValueField(.mouseEventNumber), eventNum)

        XCTAssertEqual(release[1].type, .leftMouseUp)
        XCTAssertEqual(release[1].location, end)
        XCTAssertEqual(release[1].getIntegerValueField(.mouseEventClickState), 1)
        XCTAssertEqual(release[1].getIntegerValueField(.mouseEventNumber), eventNum)
    }

    func testHeldModifierFlagsPropagateToClickDragAndRelease() throws {
        var builder = RemotePointerEventBuilder(doubleClickIntervalProvider: { 0.5 })
        let modifiers: CGEventFlags = [.maskShift, .maskCommand]

        let down = builder.makeMouseDownEvents(button: 0, at: CGPoint(x: 50, y: 50), timestamp: 1.0, modifiers: modifiers)
        for event in down {
            XCTAssertTrue(event.flags.contains(.maskShift))
            XCTAssertTrue(event.flags.contains(.maskCommand))
        }

        let drag = builder.makeMoveEvents(to: CGPoint(x: 120, y: 50), modifiers: modifiers)
        XCTAssertTrue(try XCTUnwrap(drag.first).flags.contains(.maskShift))
        XCTAssertTrue(try XCTUnwrap(drag.first).flags.contains(.maskCommand))

        let up = builder.makeMouseUpEvents(button: 0, at: CGPoint(x: 120, y: 50), modifiers: modifiers)
        XCTAssertTrue(try XCTUnwrap(up.last).flags.contains(.maskShift))
        XCTAssertTrue(try XCTUnwrap(up.last).flags.contains(.maskCommand))
    }

    func testNormalizedCoordinateMappingStaysStrictlyInsideCaptureBounds() {
        let bounds = CGRect(x: 100, y: 50, width: 1920, height: 1080)
        XCTAssertEqual(InputInjector.mapNormalized(0, 0, into: bounds), CGPoint(x: 100, y: 50))
        XCTAssertEqual(InputInjector.mapNormalized(0.5, 0.5, into: bounds), CGPoint(x: 1060, y: 590))
        let maxEdge = InputInjector.mapNormalized(1.0, 1.0, into: bounds)
        XCTAssertLessThan(maxEdge.x, bounds.maxX)
        XCTAssertLessThan(maxEdge.y, bounds.maxY)
        XCTAssertEqual(maxEdge.x, bounds.maxX - 0.5, accuracy: 1e-6)
        XCTAssertEqual(maxEdge.y, bounds.maxY - 0.5, accuracy: 1e-6)
    }

    // MARK: - HostPointerSequencer (UDP reordering protection)

    func testHostPointerSequencerDropsStaleMovesWithoutEverDroppingClicksOrKeys() {
        var seq = HostPointerSequencer()

        // Normal move -> click -> drag -> release.
        XCTAssertTrue(seq.shouldAccept(.mouseMove(x: 0.2, y: 0.2), sequenceNumber: 10))
        XCTAssertTrue(seq.shouldAccept(.mouseDown(button: 0, x: 0.3, y: 0.3), sequenceNumber: 12))

        // Delayed pre-click move (seq 11 < 12) must be dropped so it cannot turn into a spurious drag!
        XCTAssertFalse(seq.shouldAccept(.mouseMove(x: 0.25, y: 0.25), sequenceNumber: 11))

        // Out-of-order move after a newer move is dropped.
        XCTAssertTrue(seq.shouldAccept(.mouseMove(x: 0.5, y: 0.3), sequenceNumber: 14))
        XCTAssertFalse(seq.shouldAccept(.mouseMove(x: 0.4, y: 0.3), sequenceNumber: 13))

        // mouseUp arrives ahead of final move: mouseUp accepted, late move dropped.
        XCTAssertTrue(seq.shouldAccept(.mouseUp(button: 0, x: 0.6, y: 0.3), sequenceNumber: 16))
        XCTAssertFalse(seq.shouldAccept(.mouseMove(x: 0.55, y: 0.3), sequenceNumber: 15))

        // Discrete clicks/keys are NEVER dropped even if a higher-sequence move arrived first.
        XCTAssertTrue(seq.shouldAccept(.mouseDown(button: 0, x: 0.6, y: 0.3), sequenceNumber: 15))
        XCTAssertTrue(seq.shouldAccept(.keyDown(keyCode: 8, modifiers: 0), sequenceNumber: 1))
        XCTAssertTrue(seq.shouldAccept(.scroll(deltaX: 0, deltaY: 1, precise: true), sequenceNumber: 1))

        // Sequence 0 (legacy/unsequenced) always passes.
        XCTAssertTrue(seq.shouldAccept(.mouseMove(x: 0.1, y: 0.1), sequenceNumber: 0))

        // Wraparound across UInt32.max preserves ordering.
        seq.reset()
        XCTAssertTrue(seq.shouldAccept(.mouseMove(x: 0.1, y: 0.1), sequenceNumber: UInt32.max))
        XCTAssertTrue(seq.shouldAccept(.mouseMove(x: 0.2, y: 0.2), sequenceNumber: 1))
        XCTAssertFalse(seq.shouldAccept(.mouseMove(x: 0.1, y: 0.1), sequenceNumber: UInt32.max))
    }

    // MARK: - Triple-sent Click Dedup & Rate Limiter Under Flood

    func testTripleSentClicksDedupOnceInReplayWindowAndRapidDoubleTripleClicksNeverStarve() {
        var replay = HostReplayWindow()
        let limiter = InputRateLimiter(maxPerSecond: 120)
        let move = InputInjector.RemoteInput.mouseMove(x: 0.5, y: 0.5)

        // Flood continuous pointer moves first.
        for ms in 0..<200 {
            _ = limiter.shouldAllow(move, at: 10.0 + Double(ms) * 0.001)
        }

        // Send a rapid triple-click (down1/up1/down2/up2/down3/up3), each triple-sent like ClientSession.
        var injectedClicks = 0
        var seq: UInt32 = 100
        let clickEvents: [InputInjector.RemoteInput] = [
            .mouseDown(button: 0, x: 0.5, y: 0.5),
            .mouseUp(button: 0, x: 0.5, y: 0.5),
            .mouseDown(button: 0, x: 0.5, y: 0.5),
            .mouseUp(button: 0, x: 0.5, y: 0.5),
            .mouseDown(button: 0, x: 0.5, y: 0.5),
            .mouseUp(button: 0, x: 0.5, y: 0.5)
        ]

        // Even when two rapid events share the exact same timestamp, distinct sequence numbers admit cleanly.
        for (idx, input) in clickEvents.enumerated() {
            seq += 1
            let packet = LocalCastPacket(
                type: .inputEvent,
                sequenceNumber: seq,
                timestamp: 1_700_000_000.0 + Double(idx / 2) * 0.05,
                payload: input.serialize()
            )
            var admittedCopies = 0
            for _ in 0..<3 where replay.admit(packet) {
                admittedCopies += 1
                XCTAssertTrue(limiter.shouldAllow(input, at: 10.2 + Double(idx) * 0.01))
                injectedClicks += 1
            }
            XCTAssertEqual(admittedCopies, 1, "Triple-sent click copy must be admitted exactly once")
        }
        XCTAssertEqual(injectedClicks, 6)
    }

    // MARK: - Drag Coalescing & Edge Clamping

    func testCoalescerFlushesFinalDragMoveImmediatelyBeforeMouseUp() {
        var emitted: [InputInjector.RemoteInput] = []
        let coalescer = ViewerInputCoalescer(flushIntervalSeconds: 0.05, queue: .main) { emitted.append($0) }

        coalescer.enqueue(.mouseMove(x: 0.2, y: 0.5))
        coalescer.enqueue(.mouseDown(button: 0, x: 0.2, y: 0.5))
        coalescer.enqueue(.mouseMove(x: 0.4, y: 0.5))
        coalescer.enqueue(.mouseMove(x: 0.7, y: 0.5))
        coalescer.enqueue(.mouseUp(button: 0, x: 0.7, y: 0.5))

        XCTAssertEqual(emitted.count, 4)
        if case .mouseMove(let x, _) = emitted[0] { XCTAssertEqual(x, 0.2, accuracy: 1e-9) } else { XCTFail("Expected pre-down move") }
        if case .mouseDown(0, let x, _) = emitted[1] { XCTAssertEqual(x, 0.2, accuracy: 1e-9) } else { XCTFail("Expected mouseDown") }
        if case .mouseMove(let x, _) = emitted[2] { XCTAssertEqual(x, 0.7, accuracy: 1e-9) } else { XCTFail("Expected coalesced drag move") }
        if case .mouseUp(0, let x, _) = emitted[3] { XCTAssertEqual(x, 0.7, accuracy: 1e-9) } else { XCTFail("Expected mouseUp") }
    }

    func testActiveRemoteDragClampsPastVideoEdgesWhileOverlayClicksStayLocal() {
        let videoRect = CGRect(x: 40, y: 20, width: 800, height: 600)

        // Past left & top (unflipped: top is maxY -> normalized y = 0).
        let topLeft = LocalCastDropCoordinates.clampedNormalized(CGPoint(x: -50, y: 700), videoRect: videoRect, flipped: false)
        XCTAssertEqual(topLeft, ClipboardDropPoint(x: 0, y: 0))

        // Past right & bottom (unflipped: bottom is minY -> normalized y = 1).
        let bottomRight = LocalCastDropCoordinates.clampedNormalized(CGPoint(x: 950, y: -30), videoRect: videoRect, flipped: false)
        XCTAssertEqual(bottomRight, ClipboardDropPoint(x: 1, y: 1))

        // Flipped coordinates preserve top-left origin directly.
        let flippedBottomRight = LocalCastDropCoordinates.clampedNormalized(CGPoint(x: 950, y: 700), videoRect: videoRect, flipped: true)
        XCTAssertEqual(flippedBottomRight, ClipboardDropPoint(x: 1, y: 1))

        // Routing continuesRemoteDrag is only true for an actively held remote button.
        var routing = ViewerInputRouting()
        XCTAssertFalse(routing.continuesRemoteDrag(for: .leftMouseDown))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .leftMouseDragged))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .mouseMoved))

        XCTAssertNotNil(routing.pointer(.leftMouseDown, at: CGPoint(x: 0.5, y: 0.5)))
        XCTAssertTrue(routing.continuesRemoteDrag(for: .leftMouseDragged))
        XCTAssertTrue(routing.continuesRemoteDrag(for: .leftMouseUp))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .rightMouseDragged))

        XCTAssertNotNil(routing.pointer(.leftMouseUp, at: CGPoint(x: 0.0, y: 0.5)))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .leftMouseDragged))
    }
}
