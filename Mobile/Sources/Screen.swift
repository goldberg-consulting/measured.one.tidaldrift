import SwiftUI
import MetalKit
import CoreImage
import UIKit

enum FrameImage {
    case pixelBuffer(CVPixelBuffer)
    case ciImage(CIImage, width: Int, height: Int)

    var size: CGSize {
        switch self {
        case .pixelBuffer(let buffer):
            return CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        case .ciImage(_, let width, let height):
            return CGSize(width: width, height: height)
        }
    }

    var ciImage: CIImage {
        switch self {
        case .pixelBuffer(let buffer):
            return CIImage(cvPixelBuffer: buffer)
        case .ciImage(let image, _, _):
            return image
        }
    }
}

final class FrameStore {
    private let lock = NSLock()
    private var frame: FrameImage?
    private var revision = 0

    func push(_ next: CVPixelBuffer) {
        lock.withLock {
            frame = .pixelBuffer(next)
            revision &+= 1
        }
    }

    func push(_ next: CIImage, width: Int, height: Int) {
        lock.withLock {
            frame = .ciImage(next, width: width, height: height)
            revision &+= 1
        }
    }

    func latest() -> (FrameImage?, Int) {
        lock.withLock { (frame, revision) }
    }
}

final class ViewportController: ObservableObject {
    @Published private(set) var zoom: CGFloat = 1.0
    @Published private(set) var isZoomed: Bool = false
    @Published private(set) var zoomLabel: String = "Fit"
    @Published private(set) var nativeZoomScale: CGFloat = 1.0
    @Published private(set) var hasDistinctNativeZoom: Bool = false
    @Published private(set) var activePreset: ZoomPreset? = .fit
    @Published private(set) var transientZoomToast: String?
    @Published var touchMode: TouchInputMode {
        didSet {
            guard touchMode != oldValue else { return }
            onTouchModeChanged?(touchMode)
        }
    }

    @Published var showsGestureGuide = false

    fileprivate var onApplyPreset: ((ZoomPreset) -> Void)?
    fileprivate var onRevealCursor: (() -> Void)?
    fileprivate var onTouchModeChanged: ((TouchInputMode) -> Void)?

    private var lastPublishedZoomHundredths = 100
    private var toastWorkItem: DispatchWorkItem?

    init(touchMode: TouchInputMode = .direct) {
        self.touchMode = touchMode
    }

    func applyPreset(_ preset: ZoomPreset) {
        onApplyPreset?(preset)
    }

    func resetZoom() {
        onApplyPreset?(.fit)
    }

    func revealCursor() {
        onRevealCursor?()
    }

    fileprivate func showToast(_ text: String) {
        toastWorkItem?.cancel()
        transientZoomToast = text
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.25)) {
                self?.transientZoomToast = nil
            }
        }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15, execute: work)
    }

    fileprivate func sync(from viewport: ViewportTransform, screenScale: CGFloat) {
        let hundredths = Int((viewport.zoom * 100).rounded())
        let native = viewport.nativePixelZoom(screenScale: screenScale)
        let distinctNative = viewport.hasDistinctNativeZoom(screenScale: screenScale)
        let preset = viewport.activePreset(screenScale: screenScale)
        let zoomed = viewport.isZoomed
        let label = viewport.zoomLabel

        let nativeChanged = abs(native - nativeZoomScale) > 0.02 || distinctNative != hasDistinctNativeZoom
        let zoomChanged = hundredths != lastPublishedZoomHundredths || zoomed != isZoomed || preset != activePreset || label != zoomLabel
        guard zoomChanged || nativeChanged else { return }

        lastPublishedZoomHundredths = hundredths
        let apply = { [weak self] in
            guard let self else { return }
            self.zoom = viewport.zoom
            self.isZoomed = zoomed
            self.zoomLabel = label
            self.nativeZoomScale = native
            self.hasDistinctNativeZoom = distinctNative
            self.activePreset = preset
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
}

struct MacScreen: UIViewRepresentable {
    let stream: RemoteSession
    @ObservedObject var controller: ViewportController
    let onUserInteraction: () -> Void

    func makeUIView(context: Context) -> Display {
        Display(stream: stream, controller: controller, onUserInteraction: onUserInteraction)
    }

    func updateUIView(_ view: Display, context: Context) {
        view.onUserInteraction = onUserInteraction
        view.syncControlState()
    }

    static func dismantleUIView(_ view: Display, coordinator: ()) {
        view.releaseTransientInputs()
    }

    final class Display: MTKView, MTKViewDelegate, UIGestureRecognizerDelegate {
        let stream: RemoteSession
        private let controller: ViewportController
        var onUserInteraction: () -> Void

        private let graphics: CIContext?
        private let commands: MTLCommandQueue?
        private let colorSpace = CGColorSpaceCreateDeviceRGB()

        private var shown = -1
        private var viewport = ViewportTransform()
        private var viewportDirty = true
        private var animation: ViewportAnimation?
        private var deceleration: ViewportDeceleration?
        private var lastTickTime: CFTimeInterval = 0

        private var cursorNormalized = CGPoint(x: 0.5, y: 0.5)
        private var activeDirectDrag = false
        private var activeTrackpadDrag = false
        private var activeRemoteScroll = false
        private var activeScrollAnchor = CGPoint(x: 0.5, y: 0.5)
        private var lastPinchCentroid: CGPoint = .zero
        private var lastLongPressLocation: CGPoint = .zero
        private var wasControlEnabled = false

        private var pointerTouch: UITouch?
        private var dragOwner = DragOwnership()
        private var pointerRightButton = false
        private var hoverThrottle = PointerThrottle()
        private var pendingHover: DispatchWorkItem?
        private var pointerScrollGesture: UIPanGestureRecognizer!
        private var wheelScrollGesture: UIPanGestureRecognizer!
        private var pinchFromTrackpad = false

        private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
        private let cursorOverlay = CursorOverlayView()

        private var pinchGesture: UIPinchGestureRecognizer!
        private var singleTapGesture: UITapGestureRecognizer!
        private var viewOnlyDoubleTapGesture: UITapGestureRecognizer!
        private var twoFingerTapGesture: UITapGestureRecognizer!
        private var twoFingerDoubleTapGesture: UITapGestureRecognizer!
        private var longPressGesture: UILongPressGestureRecognizer!
        private var singleFingerPanGesture: UIPanGestureRecognizer!
        private var twoFingerPanGesture: UIPanGestureRecognizer!
        private var threeFingerPanGesture: UIPanGestureRecognizer!

        private var screenScale: CGFloat {
            window?.screen.scale ?? contentScaleFactor
        }

        init(stream: RemoteSession, controller: ViewportController, onUserInteraction: @escaping () -> Void) {
            self.stream = stream
            self.controller = controller
            self.onUserInteraction = onUserInteraction
            let gpu = MTLCreateSystemDefaultDevice()
            let queue = gpu?.makeCommandQueue()
            self.commands = queue
            self.graphics = queue.map { CIContext(mtlCommandQueue: $0, options: [.cacheIntermediates: false]) }
            super.init(frame: .zero, device: gpu)

            backgroundColor = .black
            clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            clipsToBounds = true
            framebufferOnly = false
            isMultipleTouchEnabled = true
            delegate = self

            cursorOverlay.isUserInteractionEnabled = false
            addSubview(cursorOverlay)

            installGestures()
            bindController()
            syncControlState()
        }

        required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let screen = window?.screen {
                contentScaleFactor = screen.scale
                preferredFramesPerSecond = screen.maximumFramesPerSecond
            }
            viewportDirty = true
            controller.sync(from: viewport, screenScale: screenScale)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            cursorOverlay.frame = bounds
            if bounds.size != viewport.viewportSize && bounds.width > 0 && bounds.height > 0 {
                animation = nil
                deceleration = nil
                viewport = viewport.updating(viewportSize: bounds.size, contentSize: viewport.contentSize)
                viewportDirty = true
                updateCursorVisual()
                controller.sync(from: viewport, screenScale: screenScale)
            }
        }

        private func bindController() {
            controller.onApplyPreset = { [weak self] preset in
                self?.applyZoomPreset(preset)
            }
            controller.onRevealCursor = { [weak self] in
                self?.revealCursorAnimated()
            }
            controller.onTouchModeChanged = { [weak self] _ in
                self?.releaseTransientInputs()
                self?.updateCursorVisual()
            }
        }

        func syncControlState() {
            let enabled = stream.control
            if wasControlEnabled && !enabled {
                releaseTransientInputs()
            }
            wasControlEnabled = enabled
            viewOnlyDoubleTapGesture.isEnabled = !enabled
            updateCursorVisual()
        }

        fileprivate func releaseTransientInputs() {
            pendingHover?.cancel()
            pendingHover = nil
            releasePointerButton()
            if activeDirectDrag || activeTrackpadDrag {
                stream.mouseUp(at: cursorNormalized, right: false)
                activeDirectDrag = false
                activeTrackpadDrag = false
                dragOwner.release(.touch)
                cursorOverlay.setMouseDown(false)
            }
            if activeRemoteScroll {
                stream.scroll(
                    deltaX: 0,
                    deltaY: 0,
                    at: activeScrollAnchor,
                    precise: true,
                    phase: Pairing.ScrollPhase.cancelled
                )
                activeRemoteScroll = false
            }
        }

        private func installGestures() {
            pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            pinchGesture.delegate = self

            singleTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
            singleTapGesture.numberOfTapsRequired = 1
            singleTapGesture.numberOfTouchesRequired = 1
            singleTapGesture.delegate = self

            viewOnlyDoubleTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleQuickZoomTap(_:)))
            viewOnlyDoubleTapGesture.numberOfTapsRequired = 2
            viewOnlyDoubleTapGesture.numberOfTouchesRequired = 1
            viewOnlyDoubleTapGesture.delegate = self

            twoFingerTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
            twoFingerTapGesture.numberOfTapsRequired = 1
            twoFingerTapGesture.numberOfTouchesRequired = 2
            twoFingerTapGesture.delegate = self

            twoFingerDoubleTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleQuickZoomTap(_:)))
            twoFingerDoubleTapGesture.numberOfTapsRequired = 2
            twoFingerDoubleTapGesture.numberOfTouchesRequired = 2
            twoFingerDoubleTapGesture.delegate = self

            longPressGesture = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPressGesture.minimumPressDuration = 0.42
            longPressGesture.allowableMovement = 14
            longPressGesture.delegate = self

            singleFingerPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleSingleFingerPan(_:)))
            singleFingerPanGesture.minimumNumberOfTouches = 1
            singleFingerPanGesture.maximumNumberOfTouches = 1
            singleFingerPanGesture.delegate = self

            twoFingerPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
            twoFingerPanGesture.minimumNumberOfTouches = 2
            twoFingerPanGesture.maximumNumberOfTouches = 2
            twoFingerPanGesture.delegate = self

            threeFingerPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleThreeFingerPan(_:)))
            threeFingerPanGesture.minimumNumberOfTouches = 3
            threeFingerPanGesture.maximumNumberOfTouches = 3
            threeFingerPanGesture.delegate = self

            // Keep single-finger tap zero-latency for macOS double-clicks.
            singleTapGesture.require(toFail: longPressGesture)
            singleTapGesture.require(toFail: twoFingerTapGesture)
            singleTapGesture.require(toFail: twoFingerDoubleTapGesture)
            twoFingerTapGesture.require(toFail: twoFingerDoubleTapGesture)
            singleFingerPanGesture.require(toFail: longPressGesture)

            for gesture in [
                pinchGesture!,
                singleTapGesture!,
                viewOnlyDoubleTapGesture!,
                twoFingerTapGesture!,
                twoFingerDoubleTapGesture!,
                longPressGesture!,
                singleFingerPanGesture!,
                twoFingerPanGesture!,
                threeFingerPanGesture!
            ] {
                addGestureRecognizer(gesture)
            }

            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
            addGestureRecognizer(hover)

            // These recognizers take scroll events only; touches stay with the gestures above.
            pointerScrollGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePointerScroll(_:)))
            pointerScrollGesture.allowedScrollTypesMask = .continuous
            wheelScrollGesture = UIPanGestureRecognizer(target: self, action: #selector(handleWheelScroll(_:)))
            wheelScrollGesture.allowedScrollTypesMask = .discrete
            for gesture in [pointerScrollGesture!, wheelScrollGesture!] {
                gesture.allowedTouchTypes = []
                gesture.delegate = self
                addGestureRecognizer(gesture)
            }
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // With control, mouse and trackpad clicks go straight to the touch handlers below.
            if touch.type == .indirectPointer { return !stream.control }
            return dragOwner.owner != .pointer
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Allow pinch to preempt two-finger pan seamlessly without fighting.
            if (gestureRecognizer === pinchGesture && otherGestureRecognizer === twoFingerPanGesture) ||
                (gestureRecognizer === twoFingerPanGesture && otherGestureRecognizer === pinchGesture) {
                return true
            }
            return false
        }

        // MARK: - Zoom & Viewport Actions

        private func cancelMotion() {
            animation = nil
            deceleration = nil
        }

        private func animateViewport(to target: ViewportTransform, duration: CFTimeInterval = 0.22) {
            deceleration = nil
            let clampedTarget = target.clamped()
            animation = ViewportAnimation(from: viewport, to: clampedTarget, startTime: CACurrentMediaTime(), duration: duration)
            viewportDirty = true
        }

        private func applyZoomPreset(_ preset: ZoomPreset) {
            guard viewport.isValid else { return }
            let targetZoom = viewport.presetZoom(for: preset, screenScale: screenScale)
            let anchor: CGPoint
            if preset == .fit {
                anchor = CGPoint(x: bounds.midX, y: bounds.midY)
            } else if let cursorPoint = viewport.normalizedToViewport(cursorNormalized), bounds.contains(cursorPoint) {
                anchor = cursorPoint
            } else {
                anchor = CGPoint(x: bounds.midX, y: bounds.midY)
            }
            let target = viewport.zooming(to: targetZoom, around: anchor)
            animateViewport(to: target)
            lightHaptic.impactOccurred(intensity: 0.55)
            switch preset {
            case .fit: controller.showToast("Fit")
            case .twoX: controller.showToast("2.0x")
            case .native: controller.showToast(String(format: "1:1 · %.1fx", targetZoom))
            }
        }

        private func revealCursorAnimated() {
            guard viewport.isValid, viewport.isZoomed, bounds.width > 0, bounds.height > 0 else { return }
            let target = viewport.panningToReveal(normalized: cursorNormalized, inside: bounds, margin: 36)
            if target != viewport {
                animateViewport(to: target, duration: 0.18)
            }
        }

        // MARK: - Mouse and trackpad

        @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
            guard stream.control, pointerTouch == nil, !activeDirectDrag, !activeTrackpadDrag else { return }
            switch gesture.state {
            case .began, .changed:
                guard let point = viewport.viewportToNormalized(gesture.location(in: self)) else { return }
                movePointer(to: point)
            default:
                flushHover()
            }
        }

        private func movePointer(to point: CGPoint) {
            cursorNormalized = point
            updateCursorVisual()
            let wait = hoverThrottle.delay(at: CACurrentMediaTime())
            if wait == 0 {
                pendingHover?.cancel()
                pendingHover = nil
                stream.moveMouse(to: point)
            } else if pendingHover == nil {
                scheduleHover(after: wait)
            }
        }

        private func scheduleHover(after wait: TimeInterval) {
            let work = DispatchWorkItem { [weak self] in self?.flushHover() }
            pendingHover = work
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        }

        private func flushHover() {
            guard let work = pendingHover else { return }
            work.cancel()
            pendingHover = nil
            guard stream.control else { return }
            let now = CACurrentMediaTime()
            let wait = hoverThrottle.delay(at: now)
            guard wait == 0 else {
                scheduleHover(after: wait)
                return
            }
            stream.moveMouse(to: cursorNormalized)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard stream.control, let touch = touches.first(where: { $0.type == .indirectPointer }) else {
                super.touchesBegan(touches, with: event)
                return
            }
            guard let point = viewport.viewportToNormalized(touch.location(in: self)),
                  dragOwner.claim(.pointer) else { return }
            cancelMotion()
            pendingHover?.cancel()
            pendingHover = nil
            onUserInteraction()
            pointerTouch = touch
            pointerRightButton = event?.buttonMask.contains(.secondary) ?? false
            cursorNormalized = point
            updateCursorVisual()
            if controller.touchMode == .trackpad { cursorOverlay.setMouseDown(true) }
            stream.mouseDown(at: point, right: pointerRightButton)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = pointerTouch, touches.contains(touch) else {
                super.touchesMoved(touches, with: event)
                return
            }
            if let point = viewport.viewportToNormalized(touch.location(in: self), clampToBounds: true) {
                movePointer(to: point)
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = pointerTouch, touches.contains(touch) else {
                super.touchesEnded(touches, with: event)
                return
            }
            if let point = viewport.viewportToNormalized(touch.location(in: self), clampToBounds: true) {
                cursorNormalized = point
                updateCursorVisual()
            }
            releasePointerButton()
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = pointerTouch, touches.contains(touch) else {
                super.touchesCancelled(touches, with: event)
                return
            }
            releasePointerButton()
        }

        private func releasePointerButton() {
            guard pointerTouch != nil else { return }
            pointerTouch = nil
            dragOwner.release(.pointer)
            pendingHover?.cancel()
            pendingHover = nil
            cursorOverlay.setMouseDown(false)
            stream.mouseUp(at: cursorNormalized, right: pointerRightButton)
        }

        private func pointerAnchor(_ gesture: UIGestureRecognizer) -> CGPoint {
            viewport.viewportToNormalized(gesture.location(in: self), clampToBounds: true) ?? cursorNormalized
        }

        @objc private func handlePointerScroll(_ gesture: UIPanGestureRecognizer) {
            guard stream.control else {
                handleViewportPan(gesture)
                return
            }
            let delta = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            let dx = PointerScroll.bounded(Double(delta.x))
            let dy = PointerScroll.bounded(Double(delta.y))
            switch gesture.state {
            case .began:
                onUserInteraction()
                activeScrollAnchor = pointerAnchor(gesture)
                activeRemoteScroll = true
                stream.scroll(deltaX: dx, deltaY: dy, at: activeScrollAnchor, precise: true, phase: Pairing.ScrollPhase.began)
            case .changed:
                guard activeRemoteScroll, dx != 0 || dy != 0 else { return }
                stream.scroll(deltaX: dx, deltaY: dy, at: activeScrollAnchor, precise: true, phase: Pairing.ScrollPhase.changed)
            case .ended, .cancelled, .failed:
                guard activeRemoteScroll else { return }
                activeRemoteScroll = false
                let phase = gesture.state == .ended ? Pairing.ScrollPhase.ended : Pairing.ScrollPhase.cancelled
                stream.scroll(deltaX: 0, deltaY: 0, at: activeScrollAnchor, precise: true, phase: phase)
            default:
                break
            }
        }

        @objc private func handleWheelScroll(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .began || gesture.state == .changed else { return }
            let delta = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            let dx = PointerScroll.wheel(Double(delta.x))
            let dy = PointerScroll.wheel(Double(delta.y))
            guard dx != 0 || dy != 0 else { return }
            if gesture.state == .began { onUserInteraction() }
            guard stream.control else {
                guard viewport.isZoomed else { return }
                cancelMotion()
                viewport = viewport.panning(by: CGPoint(x: dx, y: dy))
                markViewportChanged()
                return
            }
            stream.scroll(deltaX: dx, deltaY: dy, at: pointerAnchor(gesture), precise: true, phase: Pairing.ScrollPhase.none)
        }

        // MARK: - Gestures

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began:
                cancelMotion()
                releaseTransientInputs()
                onUserInteraction()
                lastPinchCentroid = gesture.location(in: self)
                pinchFromTrackpad = gesture.numberOfTouches == 0
                gesture.scale = 1.0
            case .changed:
                guard pinchFromTrackpad || gesture.numberOfTouches >= 2 else { return }
                let centroid = pinchFromTrackpad ? lastPinchCentroid : gesture.location(in: self)
                let panDelta = CGPoint(x: centroid.x - lastPinchCentroid.x, y: centroid.y - lastPinchCentroid.y)
                let scaleDelta = gesture.scale
                gesture.scale = 1.0
                viewport = viewport.zooming(
                    to: viewport.zoom * scaleDelta,
                    around: lastPinchCentroid,
                    panDelta: panDelta
                )
                lastPinchCentroid = centroid
                markViewportChanged()
            case .ended, .cancelled:
                if viewport.zoom < ViewportTransform.minZoom + 0.04 {
                    animateViewport(to: viewport.zooming(to: ViewportTransform.minZoom, around: CGPoint(x: bounds.midX, y: bounds.midY)), duration: 0.15)
                }
                controller.sync(from: viewport, screenScale: screenScale)
            default:
                break
            }
        }

        @objc private func handleQuickZoomTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, viewport.isValid else { return }
            onUserInteraction()
            let anchor = gesture.location(in: self)
            let wasZoomed = viewport.isZoomed
            let target = viewport.togglingQuickZoom(around: anchor)
            animateViewport(to: target)
            lightHaptic.impactOccurred(intensity: 0.6)
            controller.showToast(wasZoomed ? "Fit" : "2.0x")
        }

        @objc private func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, stream.control, dragOwner.owner != .pointer else { return }
            onUserInteraction()
            switch controller.touchMode {
            case .trackpad:
                stream.click(cursorNormalized, right: false)
                if let vp = viewport.normalizedToViewport(cursorNormalized) {
                    cursorOverlay.showTapRipple(at: vp, rightClick: false)
                }
            case .direct:
                let p = gesture.location(in: self)
                guard let norm = viewport.viewportToNormalized(p) else { return }
                cursorNormalized = norm
                stream.click(norm, right: false)
                cursorOverlay.showTapRipple(at: p, rightClick: false)
            }
        }

        @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, stream.control, dragOwner.owner != .pointer else { return }
            onUserInteraction()
            lightHaptic.impactOccurred(intensity: 0.7)
            switch controller.touchMode {
            case .trackpad:
                stream.click(cursorNormalized, right: true)
                if let vp = viewport.normalizedToViewport(cursorNormalized) {
                    cursorOverlay.showTapRipple(at: vp, rightClick: true)
                }
            case .direct:
                let p = gesture.location(in: self)
                guard let norm = viewport.viewportToNormalized(p) else { return }
                cursorNormalized = norm
                stream.click(norm, right: true)
                cursorOverlay.showTapRipple(at: p, rightClick: true)
            }
        }

        @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard stream.control, dragOwner.owner != .pointer else { return }
            switch controller.touchMode {
            case .direct:
                guard gesture.state == .began else { return }
                let p = gesture.location(in: self)
                guard let norm = viewport.viewportToNormalized(p) else { return }
                onUserInteraction()
                lightHaptic.impactOccurred(intensity: 0.8)
                cursorNormalized = norm
                stream.click(norm, right: true)
                cursorOverlay.showTapRipple(at: p, rightClick: true)

            case .trackpad:
                switch gesture.state {
                case .began:
                    guard dragOwner.claim(.touch) else { return }
                    cancelMotion()
                    onUserInteraction()
                    lightHaptic.impactOccurred(intensity: 0.75)
                    lastLongPressLocation = gesture.location(in: self)
                    activeTrackpadDrag = true
                    cursorOverlay.setMouseDown(true)
                    stream.mouseDown(at: cursorNormalized, right: false)
                case .changed:
                    guard activeTrackpadDrag else { return }
                    let location = gesture.location(in: self)
                    let delta = CGPoint(x: location.x - lastLongPressLocation.x, y: location.y - lastLongPressLocation.y)
                    lastLongPressLocation = location
                    moveTrackpadCursor(by: delta, velocity: .zero)
                case .ended, .cancelled, .failed:
                    guard activeTrackpadDrag else { return }
                    activeTrackpadDrag = false
                    dragOwner.release(.touch)
                    cursorOverlay.setMouseDown(false)
                    stream.mouseUp(at: cursorNormalized, right: false)
                default:
                    break
                }
            }
        }

        @objc private func handleSingleFingerPan(_ gesture: UIPanGestureRecognizer) {
            // In view-only mode, 1-finger pan smoothly pans the zoomed viewport.
            guard stream.control else {
                handleViewportPan(gesture)
                return
            }
            guard dragOwner.owner != .pointer else { return }

            switch controller.touchMode {
            case .trackpad:
                switch gesture.state {
                case .began:
                    cancelMotion()
                    onUserInteraction()
                    let delta = gesture.translation(in: self)
                    gesture.setTranslation(.zero, in: self)
                    moveTrackpadCursor(by: delta, velocity: gesture.velocity(in: self))
                case .changed:
                    let delta = gesture.translation(in: self)
                    gesture.setTranslation(.zero, in: self)
                    moveTrackpadCursor(by: delta, velocity: gesture.velocity(in: self))
                default:
                    break
                }

            case .direct:
                switch gesture.state {
                case .began:
                    cancelMotion()
                    onUserInteraction()
                    let current = gesture.location(in: self)
                    let initialDelta = gesture.translation(in: self)
                    let touchDown = CGPoint(x: current.x - initialDelta.x, y: current.y - initialDelta.y)
                    guard let startNorm = viewport.viewportToNormalized(touchDown), dragOwner.claim(.touch) else {
                        activeDirectDrag = false
                        return
                    }
                    activeDirectDrag = true
                    cursorNormalized = startNorm
                    stream.mouseDown(at: startNorm, right: false)
                    if let currentNorm = viewport.viewportToNormalized(current, clampToBounds: true) {
                        cursorNormalized = currentNorm
                        stream.moveMouse(to: currentNorm)
                    }
                case .changed:
                    guard activeDirectDrag else { return }
                    let current = gesture.location(in: self)
                    if let norm = viewport.viewportToNormalized(current, clampToBounds: true) {
                        cursorNormalized = norm
                        stream.moveMouse(to: norm)
                    }
                case .ended, .cancelled, .failed:
                    guard activeDirectDrag else { return }
                    activeDirectDrag = false
                    dragOwner.release(.touch)
                    stream.mouseUp(at: cursorNormalized, right: false)
                default:
                    break
                }
            }
        }

        @objc private func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
            // Pinch already tracks simultaneous centroid pan; never double-apply or scroll mid-pinch.
            if pinchGesture.state == .began || pinchGesture.state == .changed {
                gesture.setTranslation(.zero, in: self)
                if activeRemoteScroll {
                    stream.scroll(deltaX: 0, deltaY: 0, at: activeScrollAnchor, precise: true, phase: Pairing.ScrollPhase.cancelled)
                    activeRemoteScroll = false
                }
                return
            }

            if !stream.control {
                handleViewportPan(gesture)
                return
            }

            switch controller.touchMode {
            case .trackpad:
                handleRemoteScrollPan(gesture, useCursorAnchor: true)
            case .direct:
                if viewport.isZoomed {
                    handleViewportPan(gesture)
                } else {
                    handleRemoteScrollPan(gesture, useCursorAnchor: false)
                }
            }
        }

        @objc private func handleThreeFingerPan(_ gesture: UIPanGestureRecognizer) {
            if !stream.control || controller.touchMode == .trackpad {
                handleViewportPan(gesture)
            } else if viewport.isZoomed {
                handleRemoteScrollPan(gesture, useCursorAnchor: false)
            } else {
                handleViewportPan(gesture)
            }
        }

        private func handleViewportPan(_ gesture: UIPanGestureRecognizer) {
            guard viewport.isZoomed else { return }
            switch gesture.state {
            case .began:
                cancelMotion()
                onUserInteraction()
                let delta = gesture.translation(in: self)
                gesture.setTranslation(.zero, in: self)
                viewport = viewport.panning(by: delta)
                markViewportChanged()
            case .changed:
                let delta = gesture.translation(in: self)
                gesture.setTranslation(.zero, in: self)
                viewport = viewport.panning(by: delta)
                markViewportChanged()
            case .ended:
                let velocity = gesture.velocity(in: self)
                if hypot(velocity.x, velocity.y) > 60 {
                    deceleration = ViewportDeceleration(velocity: velocity)
                    lastTickTime = CACurrentMediaTime()
                }
            default:
                break
            }
        }

        private func handleRemoteScrollPan(_ gesture: UIPanGestureRecognizer, useCursorAnchor: Bool) {
            let scrollGain = 1.65
            switch gesture.state {
            case .began:
                onUserInteraction()
                let anchor: CGPoint
                if useCursorAnchor {
                    anchor = cursorNormalized
                } else if let mapped = viewport.viewportToNormalized(gesture.location(in: self), clampToBounds: true) {
                    anchor = mapped
                } else {
                    anchor = cursorNormalized
                }
                activeScrollAnchor = anchor
                activeRemoteScroll = true
                let delta = gesture.translation(in: self)
                gesture.setTranslation(.zero, in: self)
                stream.scroll(
                    deltaX: Double(delta.x) * scrollGain,
                    deltaY: Double(delta.y) * scrollGain,
                    at: anchor,
                    precise: true,
                    phase: Pairing.ScrollPhase.began
                )
            case .changed:
                guard activeRemoteScroll else { return }
                let delta = gesture.translation(in: self)
                gesture.setTranslation(.zero, in: self)
                guard abs(delta.x) > 0.05 || abs(delta.y) > 0.05 else { return }
                stream.scroll(
                    deltaX: Double(delta.x) * scrollGain,
                    deltaY: Double(delta.y) * scrollGain,
                    at: activeScrollAnchor,
                    precise: true,
                    phase: Pairing.ScrollPhase.changed
                )
            case .ended, .cancelled, .failed:
                guard activeRemoteScroll else { return }
                activeRemoteScroll = false
                let phase = gesture.state == .ended ? Pairing.ScrollPhase.ended : Pairing.ScrollPhase.cancelled
                stream.scroll(deltaX: 0, deltaY: 0, at: activeScrollAnchor, precise: true, phase: phase)
            default:
                break
            }
        }

        private func moveTrackpadCursor(by delta: CGPoint, velocity: CGPoint) {
            guard viewport.isValid else { return }
            let speed = hypot(velocity.x, velocity.y)
            let accel = min(max(1.0 + (speed / 1200.0) * 0.9, 1.0), 2.1)
            let normDelta = viewport.trackpadDeltaToNormalized(delta, sensitivity: 1.35 * accel)
            cursorNormalized = CGPoint(
                x: min(max(cursorNormalized.x + normDelta.x, 0), 1),
                y: min(max(cursorNormalized.y + normDelta.y, 0), 1)
            )
            stream.moveMouse(to: cursorNormalized)

            if viewport.isZoomed {
                let revealed = viewport.panningToReveal(normalized: cursorNormalized, inside: bounds, margin: 36)
                if revealed != viewport {
                    viewport = revealed
                    viewportDirty = true
                }
            }
            updateCursorVisual()
        }

        private func markViewportChanged() {
            viewportDirty = true
            updateCursorVisual()
            controller.sync(from: viewport, screenScale: screenScale)
        }

        private func updateCursorVisual() {
            let showCursor = stream.control && controller.touchMode == .trackpad && viewport.isValid
            if showCursor, let pt = viewport.normalizedToViewport(cursorNormalized) {
                cursorOverlay.updateCursor(at: pt, visible: true)
            } else {
                cursorOverlay.updateCursor(at: .zero, visible: false)
            }
        }

        // MARK: - MTKViewDelegate

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            shown = -1
            viewportDirty = true
        }

        func draw(in view: MTKView) {
            let (frame, revision) = stream.frames.latest()
            guard let frame, bounds.width > 0, bounds.height > 0,
                  let graphics, let commands else { return }

            let frameSize = frame.size
            if frameSize != viewport.contentSize || bounds.size != viewport.viewportSize {
                viewport = viewport.updating(viewportSize: bounds.size, contentSize: frameSize)
                viewportDirty = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.updateCursorVisual()
                    self.controller.sync(from: self.viewport, screenScale: self.screenScale)
                }
            }

            let now = CACurrentMediaTime()
            if let activeAnimation = animation {
                let step = activeAnimation.sample(at: now, onto: viewport)
                viewport = step.transform
                viewportDirty = true
                if step.finished { animation = nil }
                updateCursorVisual()
                controller.sync(from: viewport, screenScale: screenScale)
            } else if var activeDecel = deceleration {
                let dt = lastTickTime > 0 ? now - lastTickTime : (1.0 / Double(max(preferredFramesPerSecond, 60)))
                let step = activeDecel.step(dt: dt, applyingTo: viewport)
                viewport = step.transform
                deceleration = step.finished ? nil : activeDecel
                viewportDirty = true
                updateCursorVisual()
            }
            lastTickTime = now

            guard revision != shown || viewportDirty else { return }
            guard let surface = currentDrawable, let buffer = commands.makeCommandBuffer() else { return }

            let drawableSize = view.drawableSize
            let drawableRect = CGRect(origin: .zero, size: drawableSize)
            let targetRect = viewport.coreImageRenderRect(drawableSize: drawableSize)
            guard targetRect.width > 0, targetRect.height > 0 else { return }

            let image = frame.ciImage
            let scaleX = targetRect.width / image.extent.width
            let scaleY = targetRect.height / image.extent.height
            let transformed = image
                .transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                .transformed(by: CGAffineTransform(translationX: targetRect.minX, y: targetRect.minY))
                .cropped(to: drawableRect)
            let result = transformed.composited(over: CIImage(color: .black).cropped(to: drawableRect))

            graphics.render(
                result,
                to: surface.texture,
                commandBuffer: buffer,
                bounds: drawableRect,
                colorSpace: colorSpace
            )
            buffer.present(surface)
            buffer.commit()

            shown = revision
            viewportDirty = false
        }
    }
}

/// Lightweight overlay rendering the virtual Trackpad pointer and subtle Direct Touch tap ripples.
private final class CursorOverlayView: UIView {
    private let pointerLayer = CAShapeLayer()
    private let dragRingLayer = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false

        dragRingLayer.path = UIBezierPath(ovalIn: CGRect(x: -14, y: -14, width: 28, height: 28)).cgPath
        dragRingLayer.fillColor = UIColor.systemTeal.withAlphaComponent(0.22).cgColor
        dragRingLayer.strokeColor = UIColor.systemTeal.cgColor
        dragRingLayer.lineWidth = 1.75
        dragRingLayer.isHidden = true
        layer.addSublayer(dragRingLayer)

        let arrow = UIBezierPath()
        arrow.move(to: .zero)
        arrow.addLine(to: CGPoint(x: 0, y: 17))
        arrow.addLine(to: CGPoint(x: 4.5, y: 13))
        arrow.addLine(to: CGPoint(x: 8.5, y: 20))
        arrow.addLine(to: CGPoint(x: 11.2, y: 18.6))
        arrow.addLine(to: CGPoint(x: 7.4, y: 11.8))
        arrow.addLine(to: CGPoint(x: 13, y: 11.8))
        arrow.close()

        pointerLayer.path = arrow.cgPath
        pointerLayer.fillColor = UIColor.white.cgColor
        pointerLayer.strokeColor = UIColor.black.withAlphaComponent(0.85).cgColor
        pointerLayer.lineWidth = 1.4
        pointerLayer.lineJoin = .round
        pointerLayer.shadowColor = UIColor.black.cgColor
        pointerLayer.shadowOpacity = 0.45
        pointerLayer.shadowRadius = 2.5
        pointerLayer.shadowOffset = CGSize(width: 0, height: 1)
        pointerLayer.isHidden = true
        layer.addSublayer(pointerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateCursor(at point: CGPoint, visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pointerLayer.isHidden = !visible
        if visible {
            pointerLayer.position = point
            dragRingLayer.position = point
        } else {
            dragRingLayer.isHidden = true
        }
        CATransaction.commit()
    }

    func setMouseDown(_ down: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dragRingLayer.isHidden = !down
        pointerLayer.fillColor = down ? UIColor.systemTeal.cgColor : UIColor.white.cgColor
        CATransaction.commit()
    }

    func showTapRipple(at point: CGPoint, rightClick: Bool) {
        let ripple = CAShapeLayer()
        let radius: CGFloat = rightClick ? 18 : 14
        ripple.path = UIBezierPath(ovalIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)).cgPath
        ripple.position = point
        ripple.fillColor = (rightClick ? UIColor.systemTeal : UIColor.white).withAlphaComponent(0.18).cgColor
        ripple.strokeColor = (rightClick ? UIColor.systemTeal : UIColor.white).withAlphaComponent(0.85).cgColor
        ripple.lineWidth = 1.6
        layer.addSublayer(ripple)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.45
        scale.toValue = 1.35

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.95
        fade.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.22
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            ripple.removeFromSuperlayer()
        }
        ripple.add(group, forKey: "ripple")
        CATransaction.commit()
    }
}
