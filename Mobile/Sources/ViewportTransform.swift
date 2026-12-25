import CoreGraphics
import Foundation

enum TouchInputMode: String, CaseIterable, Equatable, Codable {
    case direct
    case trackpad

    var title: String {
        switch self {
        case .direct: return "Touch"
        case .trackpad: return "Trackpad"
        }
    }

    var systemImage: String {
        switch self {
        case .direct: return "hand.tap"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        }
    }

    var toggled: TouchInputMode {
        self == .direct ? .trackpad : .direct
    }
}

enum ZoomPreset: Equatable {
    case fit
    case twoX
    case native
}

/// Pure, resolution-independent viewport transform mapping between UIKit viewport
/// points (top-left origin), CoreImage drawable pixels (bottom-left origin), and
/// normalized `[0, 1]` remote display coordinates.
struct ViewportTransform: Equatable {
    static let minZoom: CGFloat = 1.0
    static let maxZoom: CGFloat = 5.0
    static let quickZoomScale: CGFloat = 2.0

    var viewportSize: CGSize
    var contentSize: CGSize
    var zoom: CGFloat
    var pan: CGPoint

    init(
        viewportSize: CGSize = .zero,
        contentSize: CGSize = .zero,
        zoom: CGFloat = 1.0,
        pan: CGPoint = .zero
    ) {
        self.viewportSize = viewportSize
        self.contentSize = contentSize
        self.zoom = zoom
        self.pan = pan
        self.clamp()
    }

    var isValid: Bool {
        viewportSize.width > 0 && viewportSize.height > 0 &&
            contentSize.width > 0 && contentSize.height > 0
    }

    var isZoomed: Bool {
        zoom > Self.minZoom + 0.01
    }

    /// Points per content pixel at `zoom == 1.0` (aspect-fit).
    var fitScale: CGFloat {
        guard isValid else { return 0 }
        return min(viewportSize.width / contentSize.width, viewportSize.height / contentSize.height)
    }

    /// Size of the aspect-fitted video in viewport points at `zoom == 1.0`.
    var fittedSize: CGSize {
        let scale = fitScale
        return CGSize(width: contentSize.width * scale, height: contentSize.height * scale)
    }

    /// Size of the video in viewport points at the current `zoom`.
    var scaledContentSize: CGSize {
        let base = fittedSize
        return CGSize(width: base.width * zoom, height: base.height * zoom)
    }

    /// Symmetric maximum center-relative pan in viewport points on each axis.
    /// Axes where the scaled video fits within the viewport clamp tightly to `0`.
    var maxPan: CGPoint {
        guard isValid else { return .zero }
        let size = scaledContentSize
        return CGPoint(
            x: max(0, (size.width - viewportSize.width) / 2),
            y: max(0, (size.height - viewportSize.height) / 2)
        )
    }

    /// Full content rectangle in UIKit viewport coordinates (top-left origin).
    /// May extend beyond the viewport bounds when zoomed in.
    var contentRect: CGRect {
        guard isValid else { return .zero }
        let size = scaledContentSize
        return CGRect(
            x: (viewportSize.width - size.width) / 2 + pan.x,
            y: (viewportSize.height - size.height) / 2 + pan.y,
            width: size.width,
            height: size.height
        )
    }

    /// Portion of the content rectangle currently visible inside the viewport.
    var visibleContentRect: CGRect {
        guard isValid else { return .zero }
        return contentRect.intersection(CGRect(origin: .zero, size: viewportSize))
    }

    var zoomLabel: String {
        isZoomed ? String(format: "%.1fx", zoom) : "Fit"
    }

    static func clampZoom(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return minZoom }
        return min(max(value, minZoom), maxZoom)
    }

    /// Zoom scale at which 1 remote frame pixel maps to 1 physical display pixel.
    func nativePixelZoom(screenScale: CGFloat) -> CGFloat {
        let scale = max(screenScale, 1)
        let drawableW = viewportSize.width * scale
        let drawableH = viewportSize.height * scale
        guard drawableW > 0, drawableH > 0, contentSize.width > 0, contentSize.height > 0 else {
            return Self.minZoom
        }
        let fitPixels = min(drawableW / contentSize.width, drawableH / contentSize.height)
        guard fitPixels > 0 else { return Self.minZoom }
        return Self.clampZoom(1.0 / fitPixels)
    }

    func hasDistinctNativeZoom(screenScale: CGFloat) -> Bool {
        nativePixelZoom(screenScale: screenScale) > Self.minZoom + 0.08
    }

    func presetZoom(for preset: ZoomPreset, screenScale: CGFloat) -> CGFloat {
        switch preset {
        case .fit: return Self.minZoom
        case .twoX: return Self.quickZoomScale
        case .native: return nativePixelZoom(screenScale: screenScale)
        }
    }

    func activePreset(screenScale: CGFloat) -> ZoomPreset? {
        if abs(zoom - Self.minZoom) <= 0.03 { return .fit }
        let native = nativePixelZoom(screenScale: screenScale)
        if hasDistinctNativeZoom(screenScale: screenScale), abs(zoom - native) <= 0.05 {
            return .native
        }
        if abs(zoom - Self.quickZoomScale) <= 0.05 { return .twoX }
        return nil
    }

    mutating func clamp() {
        zoom = Self.clampZoom(zoom)
        guard isValid else {
            pan = .zero
            return
        }
        let limit = maxPan
        let px = pan.x.isFinite ? min(max(pan.x, -limit.x), limit.x) : 0
        let py = pan.y.isFinite ? min(max(pan.y, -limit.y), limit.y) : 0
        pan = CGPoint(x: px, y: py)
    }

    func clamped() -> ViewportTransform {
        var copy = self
        copy.clamp()
        return copy
    }

    /// Updates viewport and/or content dimensions while preserving the normalized
    /// focal point at the center of the viewport (important across rotation,
    /// foldable fold/unfold, and keyboard resize).
    func updating(viewportSize newViewport: CGSize, contentSize newContent: CGSize) -> ViewportTransform {
        if newViewport == viewportSize && newContent == contentSize {
            return clamped()
        }
        let focalNormalized: CGPoint
        if isValid && isZoomed {
            let center = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
            focalNormalized = viewportToNormalized(center, clampToBounds: true) ?? CGPoint(x: 0.5, y: 0.5)
        } else {
            focalNormalized = CGPoint(x: 0.5, y: 0.5)
        }

        var copy = self
        copy.viewportSize = newViewport
        copy.contentSize = newContent
        if copy.isValid && copy.isZoomed {
            let size = copy.scaledContentSize
            copy.pan = CGPoint(
                x: (0.5 - focalNormalized.x) * size.width,
                y: (0.5 - focalNormalized.y) * size.height
            )
        } else {
            copy.pan = .zero
        }
        copy.clamp()
        return copy
    }

    /// Zooms to `targetZoom` keeping the content point under `anchor` stationary
    /// in viewport coordinates, then applies an optional simultaneous centroid `panDelta`.
    func zooming(to targetZoom: CGFloat, around anchor: CGPoint, panDelta: CGPoint = .zero) -> ViewportTransform {
        let clampedTarget = Self.clampZoom(targetZoom)
        guard isValid, zoom > 0 else {
            var copy = self
            copy.zoom = clampedTarget
            copy.clamp()
            return copy
        }
        let ratio = clampedTarget / zoom
        let dx = anchor.x - viewportSize.width / 2
        let dy = anchor.y - viewportSize.height / 2
        var copy = self
        copy.zoom = clampedTarget
        copy.pan = CGPoint(
            x: pan.x * ratio + dx * (1 - ratio) + panDelta.x,
            y: pan.y * ratio + dy * (1 - ratio) + panDelta.y
        )
        copy.clamp()
        return copy
    }

    /// Pans the viewport by `delta` points (dragging right moves content right, revealing left side).
    func panning(by delta: CGPoint) -> ViewportTransform {
        var copy = self
        copy.pan = CGPoint(x: pan.x + delta.x, y: pan.y + delta.y)
        copy.clamp()
        return copy
    }

    /// Toggles between Fit (`1.0x`) and `2.0x` anchored cleanly around `anchor`.
    func togglingQuickZoom(around anchor: CGPoint) -> ViewportTransform {
        if isZoomed {
            return zooming(to: Self.minZoom, around: anchor)
        }
        return zooming(to: Self.quickZoomScale, around: anchor)
    }

    /// Centers the viewport on a normalized `[0, 1]` remote point at optional `zoom`.
    func centering(onNormalized point: CGPoint, zoom targetZoom: CGFloat? = nil) -> ViewportTransform {
        let nx = min(max(point.x, 0), 1)
        let ny = min(max(point.y, 0), 1)
        var copy = self
        if let targetZoom {
            copy.zoom = Self.clampZoom(targetZoom)
        }
        guard copy.isValid else {
            copy.clamp()
            return copy
        }
        let size = copy.scaledContentSize
        copy.pan = CGPoint(
            x: (0.5 - nx) * size.width,
            y: (0.5 - ny) * size.height
        )
        copy.clamp()
        return copy
    }

    /// Minimally pans the viewport so `normalized` lies inside `visibleRect` (inset by `margin`).
    func panningToReveal(
        normalized point: CGPoint,
        inside visibleRect: CGRect,
        margin: CGFloat = 28
    ) -> ViewportTransform {
        guard isValid, isZoomed, visibleRect.width > 0, visibleRect.height > 0,
              let vp = normalizedToViewport(point) else {
            return clamped()
        }
        let insetX = min(margin, visibleRect.width / 4)
        let insetY = min(margin, visibleRect.height / 4)
        let safe = visibleRect.insetBy(dx: insetX, dy: insetY)
        var shiftX: CGFloat = 0
        var shiftY: CGFloat = 0
        if vp.x < safe.minX {
            shiftX = safe.minX - vp.x
        } else if vp.x > safe.maxX {
            shiftX = safe.maxX - vp.x
        }
        if vp.y < safe.minY {
            shiftY = safe.minY - vp.y
        } else if vp.y > safe.maxY {
            shiftY = safe.maxY - vp.y
        }
        if shiftX == 0 && shiftY == 0 { return clamped() }
        return panning(by: CGPoint(x: shiftX, y: shiftY))
    }

    /// Maps a UIKit viewport point (top-left origin) into normalized `[0, 1]` remote
    /// display coordinates. Returns `nil` if outside the viewport or letterbox/pillarbox
    /// area unless `clampToBounds` is `true`.
    func viewportToNormalized(_ point: CGPoint, clampToBounds: Bool = false) -> CGPoint? {
        guard isValid, point.x.isFinite, point.y.isFinite else { return nil }
        let rect = contentRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        let epsilon: CGFloat = 1e-4

        if !clampToBounds {
            guard point.x >= -epsilon, point.x <= viewportSize.width + epsilon,
                  point.y >= -epsilon, point.y <= viewportSize.height + epsilon else {
                return nil
            }
            guard point.x >= rect.minX - epsilon, point.x <= rect.maxX + epsilon,
                  point.y >= rect.minY - epsilon, point.y <= rect.maxY + epsilon else {
                return nil
            }
        }

        let nx = (point.x - rect.minX) / rect.width
        let ny = (point.y - rect.minY) / rect.height
        return CGPoint(
            x: min(max(nx, 0), 1),
            y: min(max(ny, 0), 1)
        )
    }

    /// Maps a normalized `[0, 1]` remote coordinate into UIKit viewport points.
    func normalizedToViewport(_ point: CGPoint) -> CGPoint? {
        guard isValid, point.x.isFinite, point.y.isFinite else { return nil }
        let rect = contentRect
        return CGPoint(
            x: rect.minX + point.x * rect.width,
            y: rect.minY + point.y * rect.height
        )
    }

    /// Converts a relative finger pan delta (in viewport points) into normalized
    /// cursor delta in Trackpad mode. Automatically increases precision when zoomed in.
    func trackpadDeltaToNormalized(_ delta: CGPoint, sensitivity: CGFloat = 1.35) -> CGPoint {
        guard isValid else { return .zero }
        let size = scaledContentSize
        guard size.width > 0, size.height > 0 else { return .zero }
        return CGPoint(
            x: (delta.x * sensitivity) / size.width,
            y: (delta.y * sensitivity) / size.height
        )
    }

    /// Destination rectangle in CoreImage pixel coordinates (bottom-left origin)
    /// for rendering into an `MTKView` drawable of `drawableSize`.
    func coreImageRenderRect(drawableSize: CGSize) -> CGRect {
        guard isValid, drawableSize.width > 0, drawableSize.height > 0 else { return .zero }
        let sx = drawableSize.width / viewportSize.width
        let sy = drawableSize.height / viewportSize.height
        let rect = contentRect
        return CGRect(
            x: rect.minX * sx,
            y: drawableSize.height - rect.maxY * sy,
            width: rect.width * sx,
            height: rect.height * sy
        )
    }
}

/// Smooth ease-out cubic animation between two `ViewportTransform` states.
struct ViewportAnimation: Equatable {
    let fromZoom: CGFloat
    let fromPan: CGPoint
    let toZoom: CGFloat
    let toPan: CGPoint
    let startTime: CFTimeInterval
    let duration: CFTimeInterval

    init(from: ViewportTransform, to: ViewportTransform, startTime: CFTimeInterval, duration: CFTimeInterval = 0.22) {
        self.fromZoom = from.zoom
        self.fromPan = from.pan
        self.toZoom = to.zoom
        self.toPan = to.pan
        self.startTime = startTime
        self.duration = max(duration, 0.001)
    }

    func sample(at now: CFTimeInterval, onto current: ViewportTransform) -> (transform: ViewportTransform, finished: Bool) {
        let raw = min(max((now - startTime) / duration, 0), 1)
        let eased = 1 - pow(1 - raw, 3)
        var next = current
        next.zoom = fromZoom + (toZoom - fromZoom) * CGFloat(eased)
        next.pan = CGPoint(
            x: fromPan.x + (toPan.x - fromPan.x) * CGFloat(eased),
            y: fromPan.y + (toPan.y - fromPan.y) * CGFloat(eased)
        )
        next.clamp()
        return (next, raw >= 1)
    }
}

/// Exponential pan inertia after lifting fingers from a viewport pan.
struct ViewportDeceleration: Equatable {
    var velocity: CGPoint
    let rate: CGFloat
    let stopSpeed: CGFloat

    init(velocity: CGPoint, rate: CGFloat = 6.5, stopSpeed: CGFloat = 14) {
        self.velocity = velocity
        self.rate = rate
        self.stopSpeed = stopSpeed
    }

    mutating func step(dt: CFTimeInterval, applyingTo transform: ViewportTransform) -> (transform: ViewportTransform, finished: Bool) {
        let clampedDT = CGFloat(min(max(dt, 0), 0.05))
        guard clampedDT > 0 else { return (transform.clamped(), false) }
        let delta = CGPoint(x: velocity.x * clampedDT, y: velocity.y * clampedDT)
        let next = transform.panning(by: delta)

        // Stop velocity along any axis that hit a clamp edge.
        if abs((next.pan.x - transform.pan.x) - delta.x) > 0.25 {
            velocity.x = 0
        }
        if abs((next.pan.y - transform.pan.y) - delta.y) > 0.25 {
            velocity.y = 0
        }

        let decay = exp(-rate * clampedDT)
        velocity.x *= decay
        velocity.y *= decay
        let speed = hypot(velocity.x, velocity.y)
        return (next, speed < stopSpeed)
    }
}
