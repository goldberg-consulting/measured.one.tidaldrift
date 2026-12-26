import CoreGraphics
import Foundation

/// Client-side input coalescer for high-polling mice (250–1000 Hz) and 120 Hz
/// trackpads. Keeps latest pointer position and sums continuous scroll deltas
/// within a short tick window (default 2 ms / 500 Hz) while flushing immediately
/// before any discrete click, key, or scroll phase boundary so ordering and
/// responsiveness stay exact.
final class ViewerInputCoalescer {
    struct PendingPointer: Equatable {
        var dragButton: Int?
        var x: Double
        var y: Double
        var modifiers: UInt64

        func toRemoteInput() -> InputInjector.RemoteInput {
            if let dragButton {
                return .mouseDragged(button: dragButton, x: x, y: y, modifiers: modifiers)
            }
            return .mouseMove(x: x, y: y, modifiers: modifiers)
        }
    }

    struct PendingScroll: Equatable {
        var deltaX: Double
        var deltaY: Double
        var precise: Bool
        var position: CGPoint?
        var phase: UInt8
        var momentumPhase: UInt8

        func toRemoteInput() -> InputInjector.RemoteInput {
            .scroll(
                deltaX: deltaX,
                deltaY: deltaY,
                precise: precise,
                position: position,
                phase: phase,
                momentumPhase: momentumPhase
            )
        }
    }

    private let flushIntervalSeconds: TimeInterval
    private let emit: (InputInjector.RemoteInput) -> Void
    private let queue: DispatchQueue

    private var pendingPointer: PendingPointer?
    private var pendingScroll: PendingScroll?
    private var flushTimer: DispatchSourceTimer?

    init(
        flushIntervalSeconds: TimeInterval = 0.002,
        queue: DispatchQueue = .main,
        emit: @escaping (InputInjector.RemoteInput) -> Void
    ) {
        self.flushIntervalSeconds = max(0, flushIntervalSeconds)
        self.queue = queue
        self.emit = emit
    }

    deinit {
        flushTimer?.cancel()
    }

    func enqueue(_ input: InputInjector.RemoteInput) {
        switch input {
        case .mouseMove(let x, let y, let modifiers):
            enqueuePointer(dragButton: nil, x: x, y: y, modifiers: modifiers)

        case .mouseDragged(let button, let x, let y, let modifiers):
            enqueuePointer(dragButton: button, x: x, y: y, modifiers: modifiers)

        case .scroll(let deltaX, let deltaY, let precise, let position, let phase, let momentumPhase):
            let isBoundary = RemoteScrollPhase.isBoundary(phase) || RemoteScrollPhase.isBoundary(momentumPhase)
            if isBoundary {
                flush()
                emit(input)
                return
            }
            if var existing = pendingScroll,
               existing.precise == precise,
               existing.phase == phase,
               existing.momentumPhase == momentumPhase {
                existing.deltaX += deltaX
                existing.deltaY += deltaY
                if let position { existing.position = position }
                pendingScroll = existing
            } else {
                flushScroll()
                pendingScroll = PendingScroll(
                    deltaX: deltaX,
                    deltaY: deltaY,
                    precise: precise,
                    position: position,
                    phase: phase,
                    momentumPhase: momentumPhase
                )
            }
            if flushIntervalSeconds == 0 {
                flush()
            } else {
                scheduleFlushIfNeeded()
            }

        case .mouseDown, .mouseUp, .keyDown, .keyUp:
            // Discrete events must never reorder ahead of a buffered pointer
            // position or scroll delta; flush synchronously first.
            flush()
            emit(input)
        }
    }

    func flush() {
        cancelTimer()
        flushPointer()
        flushScroll()
    }

    func reset() {
        cancelTimer()
        pendingPointer = nil
        pendingScroll = nil
    }

    private func enqueuePointer(dragButton: Int?, x: Double, y: Double, modifiers: UInt64) {
        // Flush before switching between plain move and drag, or between
        // different dragged buttons, so drag buttonNumber is never lost.
        if let existing = pendingPointer, existing.dragButton != dragButton {
            flushPointer()
        }
        pendingPointer = PendingPointer(dragButton: dragButton, x: x, y: y, modifiers: modifiers)
        if flushIntervalSeconds == 0 {
            flush()
        } else {
            scheduleFlushIfNeeded()
        }
    }

    private func flushPointer() {
        guard let pointer = pendingPointer else { return }
        pendingPointer = nil
        emit(pointer.toRemoteInput())
    }

    private func flushScroll() {
        guard let scroll = pendingScroll else { return }
        pendingScroll = nil
        emit(scroll.toRemoteInput())
    }

    private func scheduleFlushIfNeeded() {
        guard flushTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let nanos = max(100_000, Int((flushIntervalSeconds * 1_000_000_000).rounded()))
        timer.schedule(deadline: .now() + .nanoseconds(nanos))
        timer.setEventHandler { [weak self] in
            self?.flush()
        }
        flushTimer = timer
        timer.resume()
    }

    private func cancelTimer() {
        flushTimer?.cancel()
        flushTimer = nil
    }
}
