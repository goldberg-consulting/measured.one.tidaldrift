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

        // Small micro-drag within threshold during double-click carries clickState 2 (both legacy move & explicit drag).
        let microDrag = builder.makeDragEvents(button: 0, to: CGPoint(x: jittered.x + 1, y: jittered.y))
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

    func testMultiClickResetsOnTimeoutDistanceMoveDragButtonChangeAndResetClickChain() throws {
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
        _ = builder.makeDragEvents(button: 0, to: CGPoint(x: 160, y: 100))
        _ = builder.makeMouseUpEvents(button: 0, at: CGPoint(x: 160, y: 100))
        let afterDrag = try XCTUnwrap(builder.makeMouseDownEvents(button: 0, at: p, timestamp: 2.1).last)
        XCTAssertEqual(afterDrag.getIntegerValueField(.mouseEventClickState), 1)
        _ = builder.makeMouseUpEvents(button: 0, at: p)

        // 5. Different mouse button (including extra button 3) resets clickCount to 1.
        let backClick = try XCTUnwrap(builder.makeMouseDownEvents(button: 3, at: p, timestamp: 2.2).last)
        XCTAssertEqual(backClick.type, .otherMouseDown)
        XCTAssertEqual(backClick.getIntegerValueField(.mouseEventButtonNumber), 3)
        XCTAssertEqual(backClick.getIntegerValueField(.mouseEventClickState), 1)
        _ = builder.makeMouseUpEvents(button: 3, at: p)

        // 6. Explicit resetClickChain forces next rapid click to 1.
        _ = builder.makeMouseDownEvents(button: 0, at: p, timestamp: 2.5)
        _ = builder.makeMouseUpEvents(button: 0, at: p)
        builder.resetClickChain()
        let afterChainReset = try XCTUnwrap(builder.makeMouseDownEvents(button: 0, at: p, timestamp: 2.6).last)
        XCTAssertEqual(afterChainReset.getIntegerValueField(.mouseEventClickState), 1)
        _ = builder.makeMouseUpEvents(button: 0, at: p)

        // 7. Full reset clears click chain and held state.
        _ = builder.makeMouseDownEvents(button: 0, at: p, timestamp: 3.0)
        XCTAssertEqual(builder.heldButton, 0)
        builder.reset()
        XCTAssertNil(builder.heldButton)
        XCTAssertTrue(builder.heldButtons.isEmpty)
        XCTAssertNil(builder.lastPointerPoint)
        let afterReset = try XCTUnwrap(builder.makeMouseDownEvents(button: 0, at: p, timestamp: 3.1).last)
        XCTAssertEqual(afterReset.getIntegerValueField(.mouseEventClickState), 1)
    }

    // MARK: - Pre-click Positioning, Drag Deltas, & Final Drag Synthesis

    func testMouseDownSynthesizesPreClickMoveWhenCursorNotYetAtTarget() {
        var builder = RemotePointerEventBuilder(doubleClickIntervalProvider: { 0.5 })

        let first = builder.makeMouseDownEvents(button: 0, at: CGPoint(x: 200, y: 150), timestamp: 1.0)
        XCTAssertEqual(first.count, 2)
        XCTAssertEqual(first[0].type, .mouseMoved)
        XCTAssertEqual(first[0].location, CGPoint(x: 200, y: 150))
        XCTAssertEqual(first[1].type, .leftMouseDown)
        XCTAssertEqual(first[1].location, CGPoint(x: 200, y: 150))
        _ = builder.makeMouseUpEvents(button: 0, at: CGPoint(x: 200, y: 150))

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

        var totalDeltaX: Int64 = 0
        for step in 1...5 {
            let drag = builder.makeDragEvents(button: 0, to: CGPoint(x: 100.0 + Double(step) * 0.6, y: 100.0))
            XCTAssertEqual(drag.count, 1)
            XCTAssertEqual(drag[0].type, .leftMouseDragged)
            XCTAssertEqual(drag[0].getIntegerValueField(.mouseEventNumber), eventNum)
            totalDeltaX += drag[0].getIntegerValueField(.mouseEventDeltaX)
        }
        XCTAssertEqual(totalDeltaX, 3)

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

    // MARK: - Explicit Modifier Flag Clearing & Propagation

    func testModifiersZeroExplicitlyClearsFlagsAndHeldModifiersPropagate() throws {
        let source = CGEventSource(stateID: .privateState)
        let modifiers: CGEventFlags = [.maskShift, .maskCommand]
        var builder = RemotePointerEventBuilder(doubleClickIntervalProvider: { 0.5 })

        // With modifiers: flags must carry exact requested mask.
        let modDown = builder.makeMouseDownEvents(
            button: 0,
            at: CGPoint(x: 50, y: 50),
            timestamp: 1.0,
            modifiers: modifiers,
            source: source
        )
        for event in modDown {
            XCTAssertEqual(event.flags, modifiers)
        }

        let modDrag = builder.makeDragEvents(
            button: 0,
            to: CGPoint(x: 120, y: 50),
            modifiers: modifiers,
            source: source
        )
        XCTAssertEqual(try XCTUnwrap(modDrag.first).flags, modifiers)

        let modUp = builder.makeMouseUpEvents(
            button: 0,
            at: CGPoint(x: 120, y: 50),
            modifiers: modifiers,
            source: source
        )
        XCTAssertEqual(try XCTUnwrap(modUp.last).flags, modifiers)

        // With modifiers == 0: flags must be explicitly cleared to empty `[]` on every mouse event type.
        let plainMove = try XCTUnwrap(InputInjector.makeMouseEvent(
            type: .mouseMoved, button: 0, location: CGPoint(x: 80, y: 80), modifiers: 0, source: source
        ))
        XCTAssertEqual(plainMove.flags, [])

        let plainDown = builder.makeMouseDownEvents(
            button: 0,
            at: CGPoint(x: 200, y: 200),
            timestamp: 2.0,
            modifiers: [],
            source: source
        )
        for event in plainDown {
            XCTAssertEqual(event.flags, [], "Unmodified mouse events must explicitly clear CGEventFlags")
        }

        let plainDrag = builder.makeDragEvents(
            button: 0,
            to: CGPoint(x: 240, y: 200),
            modifiers: [],
            source: source
        )
        XCTAssertEqual(try XCTUnwrap(plainDrag.first).flags, [])

        let plainUp = builder.makeMouseUpEvents(
            button: 0,
            at: CGPoint(x: 240, y: 200),
            modifiers: [],
            source: source
        )
        XCTAssertEqual(try XCTUnwrap(plainUp.last).flags, [])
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

    // MARK: - Window Activation Decision Logic

    private func makeWindow(
        id: CGWindowID,
        pid: pid_t,
        bounds: CGRect,
        alpha: Double = 1.0,
        layer: Int = 0,
        bundleID: String? = "com.example.app",
        isRegular: Bool = true
    ) -> RemoteWindowActivator.WindowInfo {
        RemoteWindowActivator.WindowInfo(
            id: id,
            ownerPID: pid,
            bounds: bounds,
            alpha: alpha,
            layer: layer,
            bundleIdentifier: bundleID,
            isRegularApp: isRegular
        )
    }

    func testWindowActivatorActivatesBackgroundAppAndRaisesSameAppBackgroundWindow() {
        let frontAppPID: pid_t = 100
        let backAppPID: pid_t = 200
        let ownPID: pid_t = 999

        let frontWin = makeWindow(id: 10, pid: frontAppPID, bounds: CGRect(x: 0, y: 25, width: 600, height: 500), bundleID: "com.apple.Safari")
        let sameAppBackWin = makeWindow(id: 11, pid: frontAppPID, bounds: CGRect(x: 400, y: 25, width: 600, height: 500), bundleID: "com.apple.Safari")
        let otherAppWin = makeWindow(id: 20, pid: backAppPID, bounds: CGRect(x: 800, y: 25, width: 600, height: 500), bundleID: "com.apple.Terminal")
        let windows = [frontWin, sameAppBackWin, otherAppWin]

        // 1. Clicking already-frontmost window is a no-op.
        XCTAssertNil(RemoteWindowActivator.decideActivation(for: .init(
            point: CGPoint(x: 100, y: 100),
            button: 0,
            modifiers: [],
            hasHeldButtons: false,
            windows: windows,
            frontmostPID: frontAppPID,
            ownPID: ownPID
        )))

        // 2. Clicking a background window of the SAME frontmost app raises it without reactivating app.
        XCTAssertEqual(
            RemoteWindowActivator.decideActivation(for: .init(
                point: CGPoint(x: 700, y: 100),
                button: 0,
                modifiers: [],
                hasHeldButtons: false,
                windows: windows,
                frontmostPID: frontAppPID,
                ownPID: ownPID
            )),
            RemoteWindowActivator.ActivationDecision(
                targetPID: frontAppPID,
                targetWindowID: 11,
                needsAppActivation: false,
                needsWindowRaise: true
            )
        )

        // 3. Clicking a non-frontmost regular app's window activates app AND raises window.
        XCTAssertEqual(
            RemoteWindowActivator.decideActivation(for: .init(
                point: CGPoint(x: 1100, y: 100),
                button: 0,
                modifiers: [],
                hasHeldButtons: false,
                windows: windows,
                frontmostPID: frontAppPID,
                ownPID: ownPID
            )),
            RemoteWindowActivator.ActivationDecision(
                targetPID: backAppPID,
                targetWindowID: 20,
                needsAppActivation: true,
                needsWindowRaise: true
            )
        )

        // 4. CapsLock alone does not suppress window activation.
        XCTAssertNotNil(RemoteWindowActivator.decideActivation(for: .init(
            point: CGPoint(x: 1100, y: 100),
            button: 0,
            modifiers: [.maskAlphaShift],
            hasHeldButtons: false,
            windows: windows,
            frontmostPID: frontAppPID,
            ownPID: ownPID
        )))
    }

    func testWindowActivatorRespectsCmdClickSystemChromeDesktopOwnOverlayAndNonLeftButtons() {
        let frontAppPID: pid_t = 100
        let backAppPID: pid_t = 200
        let ownPID: pid_t = 999

        let menuBar = makeWindow(id: 1, pid: 50, bounds: CGRect(x: 0, y: 0, width: 1920, height: 25), layer: 24, bundleID: "com.apple.systemuiserver", isRegular: false)
        let dock = makeWindow(id: 2, pid: 51, bounds: CGRect(x: 300, y: 1000, width: 1320, height: 80), layer: 20, bundleID: "com.apple.dock", isRegular: false)
        let controlCenter = makeWindow(id: 3, pid: 52, bounds: CGRect(x: 1500, y: 25, width: 320, height: 400), layer: 25, bundleID: "com.apple.controlcenter", isRegular: false)
        let popupMenu = makeWindow(id: 4, pid: frontAppPID, bounds: CGRect(x: 900, y: 100, width: 200, height: 250), layer: 101, bundleID: "com.apple.Safari")
        let ownOverlay = makeWindow(id: 5, pid: ownPID, bounds: CGRect(x: 50, y: 50, width: 300, height: 200), layer: 0, bundleID: "com.goldbergconsulting.tidaldrift")
        let invisibleHelper = makeWindow(id: 6, pid: frontAppPID, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), alpha: 0.0, layer: 0)
        let tinyHelper = makeWindow(id: 7, pid: frontAppPID, bounds: CGRect(x: 1200, y: 200, width: 1, height: 1), alpha: 1.0, layer: 0)
        let backAppWin = makeWindow(id: 20, pid: backAppPID, bounds: CGRect(x: 0, y: 0, width: 1850, height: 1080), layer: 0, bundleID: "com.apple.Terminal")
        let windows = [menuBar, dock, controlCenter, popupMenu, ownOverlay, invisibleHelper, tinyHelper, backAppWin]

        let backPoint = CGPoint(x: 1200, y: 200)

        // Cmd-click, Shift-click, Option-click, Ctrl-click suppress activation.
        for modifier in [CGEventFlags.maskCommand, .maskShift, .maskAlternate, .maskControl] {
            XCTAssertNil(RemoteWindowActivator.decideActivation(for: .init(
                point: backPoint,
                button: 0,
                modifiers: modifier,
                hasHeldButtons: false,
                windows: windows,
                frontmostPID: frontAppPID,
                ownPID: ownPID
            )))
        }

        // Right-click, middle-click, Back/Forward buttons never activate.
        for button in [1, 2, 3, 4] {
            XCTAssertNil(RemoteWindowActivator.decideActivation(for: .init(
                point: backPoint,
                button: button,
                modifiers: [],
                hasHeldButtons: false,
                windows: windows,
                frontmostPID: frontAppPID,
                ownPID: ownPID
            )))
        }

        // Chording while another button is held suppresses activation.
        XCTAssertNil(RemoteWindowActivator.decideActivation(for: .init(
            point: backPoint,
            button: 0,
            modifiers: [],
            hasHeldButtons: true,
            windows: windows,
            frontmostPID: frontAppPID,
            ownPID: ownPID
        )))

        // Menu bar, Dock, Control Center, pop-up menu, TidalDrift's own window, and empty Desktop do NOT activate backAppWin.
        let excludedPoints = [
            CGPoint(x: 500, y: 12),    // menu bar
            CGPoint(x: 700, y: 1040),  // Dock
            CGPoint(x: 1600, y: 200),  // Control Center
            CGPoint(x: 950, y: 150),   // pop-up menu
            CGPoint(x: 150, y: 100),   // TidalDrift's own window
            CGPoint(x: 1900, y: 500)   // empty Desktop space
        ]
        for excludedPoint in excludedPoints {
            XCTAssertNil(RemoteWindowActivator.decideActivation(for: .init(
                point: excludedPoint,
                button: 0,
                modifiers: [],
                hasHeldButtons: false,
                windows: windows,
                frontmostPID: frontAppPID,
                ownPID: ownPID
            )), "Must not activate background window under \(excludedPoint)")
        }

        // Transparent and 1x1 helper windows do not block activating the real background window at `backPoint`.
        XCTAssertEqual(
            RemoteWindowActivator.decideActivation(for: .init(
                point: backPoint,
                button: 0,
                modifiers: [],
                hasHeldButtons: false,
                windows: windows,
                frontmostPID: frontAppPID,
                ownPID: ownPID
            ))?.targetPID,
            backAppPID
        )
    }

    func testInputInjectorResetsClickStateOnActivatingClickAndPreservesCmdClick() throws {
        var activationCalls: [(point: CGPoint, button: Int, modifiers: CGEventFlags, hasHeld: Bool)] = []
        var shouldActivateNext = true
        let injector = InputInjector { point, button, modifiers, hasHeld in
            activationCalls.append((point, button, modifiers, hasHeld))
            guard button == 0,
                  !hasHeld,
                  modifiers.intersection(RemoteWindowActivator.suppressingModifiers).isEmpty else {
                return false
            }
            return shouldActivateNext
        }
        injector.captureBounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)

        // Rapid retry click (viewer sent clickCount = 3) activating a background window must reset clickState to 1.
        let activatingDown = injector.makeMouseEvents(
            for: .mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 3, modifiers: 0),
            timestamp: 10.0,
            activateWindow: true
        )
        let downEvent = try XCTUnwrap(activatingDown.last)
        XCTAssertEqual(activationCalls.count, 1)
        XCTAssertEqual(activationCalls[0].point, CGPoint(x: 500, y: 500))
        XCTAssertEqual(downEvent.type, .leftMouseDown)
        XCTAssertEqual(downEvent.getIntegerValueField(.mouseEventClickState), 1)
        XCTAssertEqual(downEvent.flags, [])

        // Matching mouseUp must also carry clickState 1 (not 3).
        let activatingUp = injector.makeMouseEvents(
            for: .mouseUp(button: 0, x: 0.5, y: 0.5, clickCount: 3, modifiers: 0),
            timestamp: 10.05
        )
        XCTAssertEqual(try XCTUnwrap(activatingUp.last).getIntegerValueField(.mouseEventClickState), 1)
        XCTAssertEqual(try XCTUnwrap(activatingUp.last).flags, [])

        // Once the window is frontmost (activator returns false), a follow-up click within double-click interval counts as 2.
        shouldActivateNext = false
        let secondDown = injector.makeMouseEvents(
            for: .mouseDown(button: 0, x: 0.5, y: 0.5, clickCount: 2, modifiers: 0),
            timestamp: 10.20,
            activateWindow: true
        )
        XCTAssertEqual(try XCTUnwrap(secondDown.last).getIntegerValueField(.mouseEventClickState), 2)
        _ = injector.makeMouseEvents(for: .mouseUp(button: 0, x: 0.5, y: 0.5, clickCount: 2, modifiers: 0))

        // Cmd-click on an inactive window does NOT activate and preserves `.maskCommand`.
        shouldActivateNext = true
        let cmdDown = injector.makeMouseEvents(
            for: .mouseDown(button: 0, x: 0.2, y: 0.2, clickCount: 2, modifiers: CGEventFlags.maskCommand.rawValue),
            timestamp: 11.0,
            activateWindow: true
        )
        let cmdEvent = try XCTUnwrap(cmdDown.last)
        XCTAssertEqual(cmdEvent.flags, [.maskCommand])
        XCTAssertEqual(cmdEvent.getIntegerValueField(.mouseEventClickState), 2)
    }

    // MARK: - HostPointerSequencer (UDP reordering protection)

    func testHostPointerSequencerDropsStaleMovesAndDragsWithoutDroppingClicksOrKeys() {
        var seq = HostPointerSequencer()

        XCTAssertTrue(seq.shouldAccept(.mouseMove(x: 0.2, y: 0.2), sequenceNumber: 10))
        XCTAssertTrue(seq.shouldAccept(.mouseDown(button: 0, x: 0.3, y: 0.3), sequenceNumber: 12))

        // Delayed pre-click move (seq 11 < 12) must be dropped so it cannot turn into a spurious drag.
        XCTAssertFalse(seq.shouldAccept(.mouseMove(x: 0.25, y: 0.25), sequenceNumber: 11))

        // Explicit drags (including extra mouse buttons) advance the watermark and drop stale out-of-order drags.
        XCTAssertTrue(seq.shouldAccept(.mouseDragged(button: 3, x: 0.5, y: 0.3), sequenceNumber: 14))
        XCTAssertFalse(seq.shouldAccept(.mouseDragged(button: 3, x: 0.4, y: 0.3), sequenceNumber: 13))

        // mouseUp arrives ahead of final drag: mouseUp accepted, late drag/move dropped.
        XCTAssertTrue(seq.shouldAccept(.mouseUp(button: 3, x: 0.6, y: 0.3), sequenceNumber: 16))
        XCTAssertFalse(seq.shouldAccept(.mouseDragged(button: 3, x: 0.55, y: 0.3), sequenceNumber: 15))
        XCTAssertFalse(seq.shouldAccept(.mouseMove(x: 0.55, y: 0.3), sequenceNumber: 15))

        // Discrete clicks/keys/scrolls are NEVER dropped even if a higher-sequence move arrived first.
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

        for ms in 0..<200 {
            _ = limiter.shouldAllow(move, at: 10.0 + Double(ms) * 0.001)
        }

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
        coalescer.enqueue(.mouseDragged(button: 0, x: 0.4, y: 0.5))
        coalescer.enqueue(.mouseDragged(button: 0, x: 0.7, y: 0.5))
        coalescer.enqueue(.mouseUp(button: 0, x: 0.7, y: 0.5))

        XCTAssertEqual(emitted.count, 4)
        if case .mouseMove(let x, _, _) = emitted[0] { XCTAssertEqual(x, 0.2, accuracy: 1e-9) } else { XCTFail("Expected pre-down move") }
        if case .mouseDown(0, let x, _, _, _) = emitted[1] { XCTAssertEqual(x, 0.2, accuracy: 1e-9) } else { XCTFail("Expected mouseDown") }
        if case .mouseDragged(0, let x, _, _) = emitted[2] { XCTAssertEqual(x, 0.7, accuracy: 1e-9) } else { XCTFail("Expected coalesced drag") }
        if case .mouseUp(0, let x, _, _, _) = emitted[3] { XCTAssertEqual(x, 0.7, accuracy: 1e-9) } else { XCTFail("Expected mouseUp") }
    }

    func testActiveRemoteDragClampsPastVideoEdgesForPrimaryAndExtraButtonsWhileOverlayClicksStayLocal() {
        let videoRect = CGRect(x: 40, y: 20, width: 800, height: 600)

        let topLeft = LocalCastDropCoordinates.clampedNormalized(CGPoint(x: -50, y: 700), videoRect: videoRect, flipped: false)
        XCTAssertEqual(topLeft, ClipboardDropPoint(x: 0, y: 0))

        let bottomRight = LocalCastDropCoordinates.clampedNormalized(CGPoint(x: 950, y: -30), videoRect: videoRect, flipped: false)
        XCTAssertEqual(bottomRight, ClipboardDropPoint(x: 1, y: 1))

        let flippedBottomRight = LocalCastDropCoordinates.clampedNormalized(CGPoint(x: 950, y: 700), videoRect: videoRect, flipped: true)
        XCTAssertEqual(flippedBottomRight, ClipboardDropPoint(x: 1, y: 1))

        var routing = ViewerInputRouting()
        XCTAssertFalse(routing.continuesRemoteDrag(for: .leftMouseDown))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .leftMouseDragged))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .mouseMoved))

        XCTAssertNotNil(routing.pointer(.leftMouseDown, at: CGPoint(x: 0.5, y: 0.5)))
        XCTAssertTrue(routing.continuesRemoteDrag(for: .leftMouseDragged))
        XCTAssertTrue(routing.continuesRemoteDrag(for: .leftMouseUp))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .rightMouseDragged))

        // Extra mouse button drag clamping tracks button number independently.
        XCTAssertNotNil(routing.pointer(.otherMouseDown, buttonNumber: 3, at: CGPoint(x: 0.5, y: 0.5)))
        XCTAssertTrue(routing.continuesRemoteDrag(for: .otherMouseDragged, buttonNumber: 3))
        XCTAssertTrue(routing.continuesRemoteDrag(for: .otherMouseUp, buttonNumber: 3))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .otherMouseDragged, buttonNumber: 4))

        XCTAssertNotNil(routing.pointer(.otherMouseUp, buttonNumber: 3, at: CGPoint(x: 1.0, y: 0.5)))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .otherMouseDragged, buttonNumber: 3))

        XCTAssertNotNil(routing.pointer(.leftMouseUp, at: CGPoint(x: 0.0, y: 0.5)))
        XCTAssertFalse(routing.continuesRemoteDrag(for: .leftMouseDragged))
    }
}
