import AppKit
import CoreVideo
import Metal
import OSLog
import QuartzCore

extension DisplayRefreshCapabilities {
    init(screen: NSScreen?) {
        guard let screen else {
            self.init(maximumFramesPerSecond: 60, minimumRefreshInterval: 0, maximumRefreshInterval: 0)
            return
        }
        let fps = screen.maximumFramesPerSecond
        self.init(
            maximumFramesPerSecond: fps > 0 ? fps : 60,
            minimumRefreshInterval: screen.minimumRefreshInterval,
            maximumRefreshInterval: screen.maximumRefreshInterval
        )
    }
}

/// Dedicated `NSView` backed directly by a `CAMetalLayer` so `MetalRenderer`
/// can drive presentation from an off-main-thread render thread (`CAMetalDisplayLink`
/// on macOS 14+, `CVDisplayLink` + render queue on macOS 13) with zero main-thread
/// `MTKView` polling or SwiftUI layout contention.
final class LocalCastMetalView: NSView {
    let metalLayer: CAMetalLayer
    var onDrawableSizeChanged: ((CGSize) -> Void)?
    var onScreenChanged: (() -> Void)?
    private var lastReportedDrawableSize: CGSize = .zero

    var displayCapabilities: DisplayRefreshCapabilities {
        DisplayRefreshCapabilities(screen: window?.screen ?? NSScreen.main)
    }

    init(frame: NSRect = .zero, device: MTLDevice, pixelFormat: MTLPixelFormat = .bgr10a2Unorm) {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = pixelFormat
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 2
        layer.displaySyncEnabled = true
        layer.presentsWithTransaction = false
        layer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        self.metalLayer = layer
        super.init(frame: frame)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .duringViewResize
        updateDrawableSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        onScreenChanged?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
        onScreenChanged?()
    }

    func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        let backing = convertToBacking(bounds.size)
        let width = max(0, backing.width.rounded())
        let height = max(0, backing.height.rounded())
        let next = CGSize(width: width, height: height)
        if metalLayer.drawableSize != next {
            metalLayer.drawableSize = next
        }
        if next != lastReportedDrawableSize {
            lastReportedDrawableSize = next
            onDrawableSizeChanged?(next)
        }
    }
}

/// Drives a `CAMetalLayer` entirely off the main thread.
/// Uses macOS 14+ `CAMetalDisplayLink` on a dedicated `.userInteractive` RunLoop
/// thread when available (delivering exact scanout timestamps and drawables with
/// `preferredFrameLatency = 1`), and falls back to `CVDisplayLink` + a dedicated
/// `.userInteractive` render queue on macOS 13.
final class MetalDisplayDriver {
    typealias RenderCallback = (_ drawable: CAMetalDrawable?, _ targetTimestamp: CFTimeInterval?, _ targetPresentationTimestamp: CFTimeInterval?) -> Void

    private let logger = Logger(subsystem: "com.tidaldrift", category: "MetalDisplayDriver")
    private let metalLayer: CAMetalLayer
    private let onTick: RenderCallback
    private let stateLock = NSLock()
    private var paused = false
    private var stopped = false
    private var maxFPS: Int

    // macOS 14+ CAMetalDisplayLink backend
    private var renderThread: Thread?
    private var renderRunLoop: CFRunLoop?
    private var displayLinkBox: AnyObject?
    private let startupSemaphore = DispatchSemaphore(value: 0)
    private let shutdownSemaphore = DispatchSemaphore(value: 0)

    // macOS 13 fallback backend (CVDisplayLink + dedicated render queue)
    private let fallbackQueue = DispatchQueue(label: "com.tidaldrift.localcast.metal-render", qos: .userInteractive)
    private var cvDisplayLink: CVDisplayLink?
    private var fallbackTickInFlight = false

    var usesMetalDisplayLink: Bool {
        if #available(macOS 14.0, *) { return true }
        return false
    }

    init(metalLayer: CAMetalLayer, maxFPS: Int = 60, onTick: @escaping RenderCallback) {
        self.metalLayer = metalLayer
        self.maxFPS = max(30, min(120, maxFPS))
        self.onTick = onTick
        if #available(macOS 14.0, *) {
            startMetalDisplayLinkThread()
        } else {
            startFallbackCVDisplayLink()
        }
    }

    deinit {
        stop()
    }

    func setPaused(_ shouldPause: Bool) {
        let changed: Bool = stateLock.withLock {
            guard !stopped, paused != shouldPause else { return false }
            paused = shouldPause
            return true
        }
        guard changed else { return }

        if #available(macOS 14.0, *) {
            performOnRenderRunLoop { [weak self] in
                guard let self, let adapter = self.displayLinkBox as? MetalDisplayLinkAdapter else { return }
                adapter.setPaused(shouldPause)
            }
        } else {
            fallbackQueue.async { [weak self] in
                guard let self, let link = self.cvDisplayLink else { return }
                if shouldPause {
                    CVDisplayLinkStop(link)
                } else {
                    CVDisplayLinkStart(link)
                }
            }
        }
    }

    func updateMaxFPS(_ fps: Int) {
        let clamped = max(30, min(120, fps))
        let changed: Bool = stateLock.withLock {
            guard !stopped, maxFPS != clamped else { return false }
            maxFPS = clamped
            return true
        }
        guard changed else { return }

        if #available(macOS 14.0, *) {
            performOnRenderRunLoop { [weak self] in
                guard let self, let adapter = self.displayLinkBox as? MetalDisplayLinkAdapter else { return }
                adapter.updateMaxFPS(clamped)
            }
        }
    }

    /// Wake presentation immediately on a new frame or manual retry.
    /// On macOS 14+ `CAMetalDisplayLink` already schedules at display scanout
    /// with 1-frame latency; on macOS 13 fallback this triggers an immediate
    /// render pass on `fallbackQueue` without waiting for the next CV tick.
    func requestImmediateRender() {
        let isActive: Bool = stateLock.withLock { !stopped && !paused }
        guard isActive else { return }
        if #available(macOS 14.0, *) {
            return
        }
        scheduleFallbackTick()
    }

    func stop() {
        let snapshot: (shouldStop: Bool, runLoop: CFRunLoop?, thread: Thread?, adapter: AnyObject?) = stateLock.withLock {
            guard !stopped else { return (false, nil, nil, nil) }
            stopped = true
            paused = true
            let info = (true, renderRunLoop, renderThread, displayLinkBox)
            renderRunLoop = nil
            renderThread = nil
            displayLinkBox = nil
            return info
        }
        guard snapshot.shouldStop else { return }

        if #available(macOS 14.0, *) {
            if let runLoop = snapshot.runLoop {
                let adapter = snapshot.adapter as? MetalDisplayLinkAdapter
                CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                    adapter?.invalidate()
                    CFRunLoopStop(runLoop)
                }
                CFRunLoopWakeUp(runLoop)
                // Wait synchronously for the render thread to finish invalidating
                // CAMetalDisplayLink so the hosting CAMetalLayer cannot be freed
                // while a display-link callback is still in flight.
                if snapshot.thread != Thread.current {
                    _ = shutdownSemaphore.wait(timeout: .now() + 2.0)
                }
            }
        } else {
            if let link = cvDisplayLink {
                CVDisplayLinkStop(link)
                cvDisplayLink = nil
            }
            fallbackQueue.sync {}
        }
    }

    // MARK: - macOS 14+ CAMetalDisplayLink

    @available(macOS 14.0, *)
    private func startMetalDisplayLinkThread() {
        let initialFPS = stateLock.withLock { maxFPS }
        let layer = metalLayer
        let startup = startupSemaphore
        let shutdown = shutdownSemaphore
        let thread = Thread { [weak self] in
            defer { shutdown.signal() }
            guard let self else {
                startup.signal()
                return
            }
            let cfRunLoop = CFRunLoopGetCurrent()
            let adapter = MetalDisplayLinkAdapter(
                metalLayer: layer,
                maxFPS: initialFPS
            ) { [weak self] update in
                guard let self else { return }
                let canRun = self.stateLock.withLock { !self.stopped && !self.paused }
                guard canRun else { return }
                self.onTick(update.drawable, update.targetTimestamp, update.targetPresentationTimestamp)
            }
            let initiallyPaused: Bool = self.stateLock.withLock {
                self.renderRunLoop = cfRunLoop
                self.displayLinkBox = adapter
                return self.paused || self.stopped
            }
            adapter.setPaused(initiallyPaused)
            adapter.attach(to: RunLoop.current)
            startup.signal()
            if !self.stateLock.withLock({ self.stopped }) {
                CFRunLoopRun()
            }
            adapter.invalidate()
        }
        thread.name = "com.tidaldrift.localcast.metal-render"
        thread.qualityOfService = .userInteractive
        stateLock.withLock { renderThread = thread }
        thread.start()
        _ = startup.wait(timeout: .now() + 2.0)
        logger.info("🖥️ MetalDisplayDriver: started CAMetalDisplayLink on dedicated render thread (\(initialFPS) Hz)")
    }

    @available(macOS 14.0, *)
    private func performOnRenderRunLoop(_ block: @escaping () -> Void) {
        guard let runLoop = stateLock.withLock({ renderRunLoop }) else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    // MARK: - macOS 13 CVDisplayLink fallback

    private func startFallbackCVDisplayLink() {
        var link: CVDisplayLink?
        guard CVDisplayLinkCreateWithActiveCGDisplays(&link) == kCVReturnSuccess, let link else {
            logger.warning("🖥️ MetalDisplayDriver: CVDisplayLink unavailable; using decode-driven render queue")
            return
        }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CVDisplayLinkOutputCallback = { _, _, _, _, _, userInfo in
            guard let userInfo else { return kCVReturnSuccess }
            let driver = Unmanaged<MetalDisplayDriver>.fromOpaque(userInfo).takeUnretainedValue()
            driver.scheduleFallbackTick()
            return kCVReturnSuccess
        }
        CVDisplayLinkSetOutputCallback(link, callback, refcon)
        cvDisplayLink = link
        if !stateLock.withLock({ paused || stopped }) {
            CVDisplayLinkStart(link)
        }
        logger.info("🖥️ MetalDisplayDriver: started macOS 13 CVDisplayLink fallback on dedicated render queue")
    }

    private func scheduleFallbackTick() {
        let shouldDispatch: Bool = stateLock.withLock {
            guard !stopped, !paused, !fallbackTickInFlight else { return false }
            fallbackTickInFlight = true
            return true
        }
        guard shouldDispatch else { return }
        fallbackQueue.async { [weak self] in
            guard let self else { return }
            defer { self.stateLock.withLock { self.fallbackTickInFlight = false } }
            guard self.stateLock.withLock({ !self.stopped && !self.paused }) else { return }
            autoreleasepool {
                self.onTick(nil, nil, nil)
            }
        }
    }
}

@available(macOS 14.0, *)
private final class MetalDisplayLinkAdapter: NSObject, CAMetalDisplayLinkDelegate {
    private let metalLayer: CAMetalLayer
    private let displayLink: CAMetalDisplayLink
    private let handler: (CAMetalDisplayLink.Update) -> Void
    private var invalidated = false

    init(metalLayer: CAMetalLayer, maxFPS: Int, handler: @escaping (CAMetalDisplayLink.Update) -> Void) {
        self.metalLayer = metalLayer
        self.displayLink = CAMetalDisplayLink(metalLayer: metalLayer)
        self.handler = handler
        super.init()
        displayLink.delegate = self
        displayLink.preferredFrameLatency = 1
        updateMaxFPS(maxFPS)
    }

    func attach(to runLoop: RunLoop) {
        displayLink.add(to: runLoop, forMode: .common)
    }

    func setPaused(_ paused: Bool) {
        guard !invalidated else { return }
        displayLink.isPaused = paused
    }

    func updateMaxFPS(_ maxFPS: Int) {
        guard !invalidated else { return }
        let capped = Float(max(30, min(120, maxFPS)))
        displayLink.preferredFrameRateRange = CAFrameRateRange(
            minimum: 30,
            maximum: capped,
            preferred: capped
        )
    }

    func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        displayLink.isPaused = true
        displayLink.delegate = nil
        displayLink.invalidate()
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard !invalidated else { return }
        autoreleasepool {
            handler(update)
        }
    }
}
