import Foundation
import AppKit
import MetalKit
import OSLog
import CoreVideo
import simd

/// Selects the Metal resampling kernel based on the ratio between source video
/// pixels and the aspect-fitted destination drawable pixels.
enum MetalScalingMode: UInt32, Equatable {
    case exact1to1 = 0
    case lanczosDownscale = 1
    case bicubicUpscale = 2

    static func choose(source: CGSize, fittedDest: CGSize) -> MetalScalingMode {
        guard source.width > 0, source.height > 0,
              fittedDest.width > 0, fittedDest.height > 0 else { return .exact1to1 }
        if abs(fittedDest.width - source.width) <= 0.5
            && abs(fittedDest.height - source.height) <= 0.5 {
            return .exact1to1
        }
        let scale = min(fittedDest.width / source.width, fittedDest.height / source.height)
        return scale < 0.85 ? .lanczosDownscale : .bicubicUpscale
    }
}

/// Shared layout with `struct ScalingParams` in the inline Metal shaders.
struct MetalScalingUniforms {
    var sourceSize: SIMD2<Float>
    var destSize: SIMD2<Float>
    var mode: UInt32
    var sharpenStrength: Float

    init(source: CGSize, fittedDest: CGSize, sharpen: Bool = true) {
        let resolved = MetalScalingMode.choose(source: source, fittedDest: fittedDest)
        self.sourceSize = SIMD2(Float(max(1, source.width)), Float(max(1, source.height)))
        self.destSize = SIMD2(Float(max(1, fittedDest.width)), Float(max(1, fittedDest.height)))
        self.mode = resolved.rawValue
        if !sharpen || resolved == .exact1to1 {
            self.sharpenStrength = 0
        } else {
            self.sharpenStrength = resolved == .bicubicUpscale ? 0.35 : 0.15
        }
    }
}

class MetalRenderer: NSObject, MTKViewDelegate {
    private let logger = Logger(subsystem: "com.tidaldrift", category: "MetalRenderer")
    private let hostView: NSView
    private let mtkView: MTKView?
    private let metalView: LocalCastMetalView?
    private let metalLayer: CAMetalLayer?
    private var displayDriver: MetalDisplayDriver?

    private let device: MTLDevice
    private var commandQueue: MTLCommandQueue
    private var pipelineState: MTLRenderPipelineState?
    private var nv12PipelineState: MTLRenderPipelineState?
    private var canvasBGRAPipelineState: MTLRenderPipelineState?
    private var canvasNV12PipelineState: MTLRenderPipelineState?

    private var textureCache: CVMetalTextureCache?

    /// A decoded frame plus the references that keep its IOSurface alive. The
    /// MTLTexture(s) are backed by the CVImageBuffer via the texture cache, so we
    /// must retain both the CVMetalTexture wrapper(s) and the source buffer for as
    /// long as the texture is in use, or VideoToolbox recycles that IOSurface
    /// for a later frame and the GPU samples a buffer being overwritten (tearing).
    /// NV12 frames carry a luma (`texture`, plane 0) and chroma (`chromaTexture`,
    /// plane 1); BGRA frames (region-aware tiles' heal path) carry only `texture`.
    private struct DecodedFrame {
        var sequence: UInt32?
        let texture: MTLTexture
        let chromaTexture: MTLTexture?
        let cvTextures: [CVMetalTexture]
        let pixelBuffer: CVImageBuffer
        let isNV12: Bool
        let colorConversion: VideoColorConversion
        let colorSpace: MetalColorSpaceSelection
        let width: Int
        let height: Int
    }

    // MARK: - Adaptive jitter buffer
    private let frameQueueLock = NSLock()
    private var frameQueue: [DecodedFrame] = []
    private let collectNetworkDetails = NetworkTuning.collectDiagnostics()
    private var presentationSkips = 0 // guarded by frameQueueLock

    func takePresentationSkips() -> Int {
        frameQueueLock.lock(); defer { frameQueueLock.unlock() }
        let count = presentationSkips
        presentationSkips = 0
        return count
    }

    private var lastPresentedFrame: DecodedFrame?
    // The decode worker and display link share this clock under frameQueueLock.
    private var playback = VideoPlaybackClock()
    private var frameCount = 0

    private var _explicitLatencyMode: LocalCastConfiguration.LatencyMode? =
        LocalCastConfiguration.explicitLatencyMode()
    private var _fastLANActive = false
    private var _latencyMode: LocalCastConfiguration.LatencyMode =
        LocalCastConfiguration.effectiveLatencyMode(fastLANActive: false)
    var latencyMode: LocalCastConfiguration.LatencyMode {
        get { frameQueueLock.lock(); defer { frameQueueLock.unlock() }; return _latencyMode }
        set {
            frameQueueLock.lock()
            _explicitLatencyMode = newValue
            applyLatencyModeLocked(newValue)
            frameQueueLock.unlock()
        }
    }

    var isFastLANActive: Bool {
        frameQueueLock.withLock { _fastLANActive }
    }

    /// Update whether Fast LAN transport mode is active. When the user has not
    /// explicitly overridden the latency mode, Fast LAN auto-selects `.low`
    /// pacing and Wi-Fi / resilient links return to `.balanced`.
    func setFastLANActive(_ active: Bool) {
        frameQueueLock.lock()
        defer { frameQueueLock.unlock() }
        guard _fastLANActive != active else { return }
        _fastLANActive = active
        let resolved = LocalCastConfiguration.effectiveLatencyMode(
            fastLANActive: active,
            explicitChoice: _explicitLatencyMode
        )
        applyLatencyModeLocked(resolved)
    }

    /// Set an explicit user latency mode override, or `nil` for Auto (Fast LAN `.low`).
    func setExplicitLatencyMode(_ mode: LocalCastConfiguration.LatencyMode?) {
        frameQueueLock.lock()
        defer { frameQueueLock.unlock() }
        _explicitLatencyMode = mode
        let resolved = LocalCastConfiguration.effectiveLatencyMode(
            fastLANActive: _fastLANActive,
            explicitChoice: mode
        )
        applyLatencyModeLocked(resolved)
    }

    /// Caller holds `frameQueueLock`.
    private func applyLatencyModeLocked(_ newValue: LocalCastConfiguration.LatencyMode) {
        guard _latencyMode != newValue else { return }
        _latencyMode = newValue
        playback = VideoPlaybackClock()
        let cap = VideoPlaybackClock.capacity(newValue)
        if frameQueue.count > cap {
            if collectNetworkDetails { presentationSkips += frameQueue.count - cap }
            frameQueue.removeFirst(frameQueue.count - cap)
        }
    }

    var playbackPhaseError: TimeInterval {
        frameQueueLock.withLock { playback.phaseError }
    }

    var measuredDisplayInterval: TimeInterval? {
        frameQueueLock.withLock { playback.displayInterval }
    }

    // MARK: - Presentation & off-main-thread state

    /// Invoked directly from Metal completion/presentation callbacks (zero
    /// per-frame `DispatchQueue.main.async` overhead). Callers needing MainActor
    /// UI updates should dispatch only on state transitions.
    var onFramePresented: (() -> Void)?
    var onRenderError: ((String) -> Void)?

    private let presentationLock = NSLock()
    private var presentation = MetalPresentation()
    private var _lastPresentationTime: TimeInterval?
    private var _presentationDirty = true
    private var _activeColorSpace: MetalColorSpaceSelection = .srgb
    private var _sourceWidth: Int = 0
    private var _sourceHeight: Int = 0
    private var _currentDrawableSize: CGSize = .zero
    private var _immediatePresentRequested: Bool = LocalCastConfiguration.immediatePresentEnabled()
    private var _effectiveDisplaySyncEnabled = true

    var lastPresentationTime: TimeInterval? {
        presentationLock.withLock { _lastPresentationTime }
    }

    var lastPresentationTimingError: TimeInterval? {
        presentationLock.withLock { presentation.lastPresentationTimingError }
    }

    var displayedSequence: UInt32? {
        presentationLock.withLock { presentation.displayedSequence }
    }

    var activeColorSpace: MetalColorSpaceSelection {
        presentationLock.withLock { _activeColorSpace }
    }

    var immediatePresentRequested: Bool {
        presentationLock.withLock { _immediatePresentRequested }
    }

    var isImmediatePresentActive: Bool {
        presentationLock.withLock { !_effectiveDisplaySyncEnabled }
    }

    var usesDedicatedRenderThread: Bool { displayDriver != nil }

    func setImmediatePresent(_ enabled: Bool, displayCapabilities: DisplayRefreshCapabilities? = nil) {
        presentationLock.withLock { _immediatePresentRequested = enabled }
        if let displayCapabilities {
            applyDisplaySyncPolicy(for: displayCapabilities)
        } else {
            applyDisplaySyncPolicyForCurrentScreen()
        }
    }

    func applyDisplaySyncPolicy(for capabilities: DisplayRefreshCapabilities) {
        let syncEnabled: Bool = presentationLock.withLock {
            let resolved = capabilities.displaySyncEnabled(immediatePresentRequested: _immediatePresentRequested)
            _effectiveDisplaySyncEnabled = resolved
            return resolved
        }
        let applyLayer = { [weak self] in
            guard let self else { return }
            let layer = self.metalLayer ?? (self.mtkView?.layer as? CAMetalLayer)
            if let layer, layer.displaySyncEnabled != syncEnabled {
                layer.displaySyncEnabled = syncEnabled
            }
        }
        if Thread.isMainThread {
            applyLayer()
        } else {
            DispatchQueue.main.async(execute: applyLayer)
        }
    }

    private func applyDisplaySyncPolicyForCurrentScreen() {
        let apply = { [weak self] in
            guard let self else { return }
            let capabilities = DisplayRefreshCapabilities(screen: self.hostView.window?.screen ?? NSScreen.main)
            self.applyDisplaySyncPolicy(for: capabilities)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// Serializes GPU encoding resources (`commandQueue`, `canvasTexture`,
    /// `vertices`, `lastDrawableSize`) between the dedicated render thread and
    /// occasional main-thread resets/rebuilds.
    private let renderLock = NSLock()
    private var lastErrorTime: CFTimeInterval?
    private var canvasTexture: MTLTexture?
    private var vertices: MTLBuffer?
    private var texCoords: MTLBuffer?
    private var identityVertices: MTLBuffer?
    private var lastDrawableSize: CGSize = .zero

    // Decoder and display link share this small inbox, never the GPU canvas.
    private var pendingTiles = PendingCanvasTiles() // frameQueueLock
    private var streamGeneration: UInt64 = 0 // frameQueueLock

    enum PauseReason: Hashable {
        case disconnected
        case notVisible
    }
    private var pauseReasons: Set<PauseReason> = [] // frameQueueLock

    var isPresentationPaused: Bool {
        frameQueueLock.lock(); defer { frameQueueLock.unlock() }
        return !pauseReasons.isEmpty
    }

    /// Only the session owner clears a disconnect. A late decode must never
    /// restart a stopped display link. Visibility is independent of session state.
    func setPaused(_ paused: Bool, reason: PauseReason) {
        if Thread.isMainThread {
            applyPause(paused, reason: reason)
        } else {
            DispatchQueue.main.async { [weak self] in self?.applyPause(paused, reason: reason) }
        }
    }

    private func applyPause(_ paused: Bool, reason: PauseReason) {
        frameQueueLock.lock()
        let wasPaused = !pauseReasons.isEmpty
        if paused {
            pauseReasons.insert(reason)
        } else {
            pauseReasons.remove(reason)
        }
        let isPaused = !pauseReasons.isEmpty
        let disconnected = paused && reason == .disconnected
        if wasPaused && !isPaused {
            // Skip any frames buffered behind an occluded window.
            if frameQueue.count > 1 { frameQueue.removeFirst(frameQueue.count - 1) }
            playback = VideoPlaybackClock()
        }
        frameQueueLock.unlock()

        if disconnected { resetPresentation() }
        if wasPaused != isPaused {
            presentationLock.withLock {
                presentation.invalidateCallbacks()
                _presentationDirty = true
            }
            displayDriver?.setPaused(isPaused)
            mtkView?.isPaused = isPaused
        }
    }

    /// Request a fresh drawable even on a static desktop. The retained image
    /// keeps its original revision so a redraw cannot fake stream progress.
    func retryPresentation() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isPresentationPaused else { return }
            self.presentationLock.withLock { self._presentationDirty = true }
            if let driver = self.displayDriver {
                driver.requestImmediateRender()
            } else if let view = self.mtkView {
                view.isPaused = true
                view.draw()
                view.isPaused = self.isPresentationPaused
            }
        }
    }

    /// Drop old decoded images, queued patches and late GPU callbacks together
    /// when a transport session is rebuilt. Called on the main thread.
    func resetPresentation() {
        dispatchPrecondition(condition: .onQueue(.main))
        presentationLock.withLock {
            presentation.invalidateCallbacks()
            _presentationDirty = true
            _lastPresentationTime = nil
            _sourceWidth = 0
            _sourceHeight = 0
        }
        renderLock.withLock {
            lastErrorTime = nil
            canvasTexture = nil
            lastDrawableSize = .zero
        }
        applyColorSpaceIfNeeded(.srgb)
        frameQueueLock.lock()
        streamGeneration &+= 1
        frameQueue.removeAll()
        pendingTiles = PendingCanvasTiles()
        lastPresentedFrame = nil
        playback = VideoPlaybackClock()
        frameQueueLock.unlock()
    }

    /// Escalation for an actual display stall, separate from ordinary
    /// transport resets. Retire the old queue without blocking on its GPU work.
    func rebuildPresentation() {
        resetPresentation()
        mtkView?.releaseDrawables()
        var cache: CVMetalTextureCache?
        guard let queue = device.makeCommandQueue(),
              CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else {
            reportFailure("Metal could not rebuild the display resources.")
            return
        }
        renderLock.withLock { commandQueue = queue }
        frameQueueLock.lock()
        textureCache = cache
        frameQueueLock.unlock()
        let paused = isPresentationPaused
        displayDriver?.setPaused(paused)
        mtkView?.isPaused = paused
    }

    private func reportFailure(_ message: String) {
        guard !isPresentationPaused else { return }
        let shouldReport: Bool = renderLock.withLock {
            let now = CACurrentMediaTime()
            if let lastErrorTime, now - lastErrorTime < 1 { return false }
            lastErrorTime = now
            return true
        }
        guard shouldReport else { return }
        logger.error("Metal rendering failed: \(message)")
        if Thread.isMainThread {
            onRenderError?(message)
        } else {
            DispatchQueue.main.async { [weak self] in self?.onRenderError?(message) }
        }
    }

    private func reportDecodeFailure(_ message: String, generation: UInt64) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let sameGeneration = self.frameQueueLock.withLock { self.streamGeneration == generation }
            guard sameGeneration else { return }
            self.reportFailure(message)
        }
    }

    /// Current jitter-buffer depth (frames queued), for the stats HUD.
    var currentBufferDepth: Int {
        frameQueueLock.lock(); defer { frameQueueLock.unlock() }
        return frameQueue.count
    }

    /// Metal view size for input coordinate normalization.
    var viewSize: CGSize { hostView.frame.size }

    /// The part of the Metal view actually covered by video, in view points.
    var videoRect: CGRect {
        let size = hostView.frame.size
        let source = presentationLock.withLock { CGSize(width: _sourceWidth, height: _sourceHeight) }
        return Self.aspectFitRect(source: source, in: size)
    }

    /// Letterbox (bars top and bottom) or pillarbox (bars left and right)
    /// `source` inside `view`, preserving the source aspect ratio.
    static func aspectFitRect(source: CGSize, in view: CGSize) -> CGRect {
        guard source.width > 0, source.height > 0, view.width > 0, view.height > 0 else {
            return CGRect(origin: .zero, size: view)
        }
        let sourceAspect = source.width / source.height
        let viewAspect = view.width / view.height
        if sourceAspect > viewAspect {
            let height = view.width / sourceAspect
            return CGRect(x: 0, y: (view.height - height) / 2, width: view.width, height: height)
        }
        let width = view.height * sourceAspect
        return CGRect(x: (view.width - width) / 2, y: 0, width: width, height: view.height)
    }

    /// Re-read the refresh rate and VRR capabilities of the screen the view is on.
    func refreshDisplayLink() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let capabilities = DisplayRefreshCapabilities(screen: self.hostView.window?.screen ?? NSScreen.main)
            self.displayDriver?.updateMaxFPS(capabilities.maximumFramesPerSecond)
            self.mtkView?.preferredFramesPerSecond = capabilities.maximumFramesPerSecond
            self.applyDisplaySyncPolicy(for: capabilities)
            self.metalView?.updateDrawableSize()
        }
    }

    /// Convert a point from the SwiftUI hosting content view into the Metal view's
    /// coordinate space.
    func viewPoint(fromContentPoint point: NSPoint, in contentView: NSView) -> NSPoint {
        let windowPoint = contentView.convert(point, to: nil)
        return hostView.convert(windowPoint, from: nil)
    }

    /// Convert a window-base point (e.g. `NSEvent.locationInWindow`) into the
    /// Metal view's coordinate space.
    func viewPoint(fromWindowPoint point: NSPoint) -> NSPoint {
        hostView.convert(point, from: nil)
    }

    /// Whether the Metal view uses a flipped (top-left origin) coordinate space.
    var isViewFlipped: Bool { hostView.isFlipped }

    deinit {
        displayDriver?.stop()
        displayDriver = nil
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    /// Fast zero-`sin()` inline Metal shaders:
    /// - Mode 0 (1:1): 1-tap nearest luma (bit-exact Retina text).
    /// - Mode 1 (Lanczos-2 downscale): 8-tap bilinear using exact precomputed
    ///   Lanczos-2 weights (`wInner = 81/256`, `wOuter = -9/128`, sum `63/64`),
    ///   eliminating all 32 `sin()` calls per pixel and reusing cross taps for CAS.
    /// - Mode 2 (Catmull-Rom upscale): 5-tap hardware-bilinear Catmull-Rom
    ///   (center + N/S/E/W taps) reusing the 4 cardinal taps for CAS sharpening.
    static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
        };

        struct ScalingParams {
            float2 sourceSize;
            float2 destSize;
            uint mode; // 0 = exact 1:1, 1 = precomputed Lanczos-2 downscale, 2 = 5-tap bilinear Catmull-Rom
            float sharpenStrength;
        };

        vertex VertexOut vertexShader(uint vertexID [[vertex_id]],
                                       constant float2 *vertices [[buffer(0)]],
                                       constant float2 *texCoords [[buffer(1)]]) {
            VertexOut out;
            out.position = float4(vertices[vertexID], 0.0, 1.0);
            out.texCoord = texCoords[vertexID];
            return out;
        }

        inline float casSharpenScalar(float c, float n, float s, float e, float w, float strength) {
            if (strength <= 0.0f) return c;
            float mn = min(c, min(min(n, s), min(e, w)));
            float mx = max(c, max(max(n, s), max(e, w)));
            float amp = sqrt(clamp(min(mn, 1.0f - mx) / max(mx, 1e-4f), 0.0f, 1.0f));
            float weight = -amp * (0.125f * clamp(strength, 0.0f, 1.0f));
            return clamp((c + weight * (n + s + e + w)) / (1.0f + 4.0f * weight), 0.0f, 1.0f);
        }

        inline float3 casSharpenRGB(float3 c, float3 n, float3 s, float3 e, float3 w, float strength) {
            if (strength <= 0.0f) return c;
            float3 mn = min(c, min(min(n, s), min(e, w)));
            float3 mx = max(c, max(max(n, s), max(e, w)));
            float3 amp = sqrt(clamp(min(mn, 1.0f - mx) / max(mx, float3(1e-4f)), 0.0f, 1.0f));
            float3 weight = -amp * (0.125f * clamp(strength, 0.0f, 1.0f));
            return clamp((c + weight * (n + s + e + w)) / (1.0f + 4.0f * weight), 0.0f, 1.0f);
        }

        inline float sampleLumaFiltered(texture2d<float> tex, float2 uv, constant ScalingParams &p) {
            constexpr sampler nearestS(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
            constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            if (p.mode == 0u) {
                return tex.sample(nearestS, uv).r;
            }
            float2 srcSize = max(p.sourceSize, float2(1.0f));
            float2 invSrc = 1.0f / srcSize;
            if (p.mode == 1u) {
                // Precomputed Lanczos-2 weights at +/-0.5 (9/16) and +/-1.5 (-1/16).
                // 4 inner box bilinear taps + 4 outer cross bilinear taps, no trig calls.
                float2 support = max(float2(1.0f), (srcSize / max(p.destSize, float2(1.0f))) * 0.5f);
                float2 halfStep = (0.5f * support) * invSrc;
                float2 outerStep = (1.5f * support) * invSrc;
                float i0 = tex.sample(linearS, uv + float2(-halfStep.x, -halfStep.y)).r;
                float i1 = tex.sample(linearS, uv + float2( halfStep.x, -halfStep.y)).r;
                float i2 = tex.sample(linearS, uv + float2(-halfStep.x,  halfStep.y)).r;
                float i3 = tex.sample(linearS, uv + float2( halfStep.x,  halfStep.y)).r;
                float oN = tex.sample(linearS, uv + float2(0.0f, -outerStep.y)).r;
                float oS = tex.sample(linearS, uv + float2(0.0f,  outerStep.y)).r;
                float oE = tex.sample(linearS, uv + float2( outerStep.x, 0.0f)).r;
                float oW = tex.sample(linearS, uv + float2(-outerStep.x, 0.0f)).r;
                constexpr float wInner = 81.0f / 256.0f;
                constexpr float wOuter = -9.0f / 128.0f;
                constexpr float invTotal = 64.0f / 63.0f;
                float filtered = clamp(((i0 + i1 + i2 + i3) * wInner + (oN + oS + oE + oW) * wOuter) * invTotal, 0.0f, 1.0f);
                if (p.sharpenStrength > 0.0f) {
                    filtered = casSharpenScalar(filtered, i0, i3, i1, i2, p.sharpenStrength);
                }
                return filtered;
            }
            // Fast 5-tap hardware-bilinear Catmull-Rom upscale (center + N/S/E/W).
            float2 samplePos = uv * srcSize;
            float2 texPos1 = floor(samplePos - 0.5f) + 0.5f;
            float2 f = samplePos - texPos1;
            float2 f2 = f * f;
            float2 f3 = f2 * f;
            float2 w0 = f2 - 0.5f * (f3 + f);
            float2 w1 = 1.5f * f3 - 2.5f * f2 + 1.0f;
            float2 w3 = 0.5f * (f3 - f2);
            float2 w2 = 1.0f - w0 - w1 - w3;
            float2 w12 = w1 + w2;
            float2 offset12 = w2 / max(w12, float2(1e-5f));
            float2 texPos0 = (texPos1 - 1.0f) * invSrc;
            float2 texPos3 = (texPos1 + 2.0f) * invSrc;
            float2 texPos12 = (texPos1 + offset12) * invSrc;
            float c = tex.sample(linearS, float2(texPos12.x, texPos12.y)).r;
            float n = tex.sample(linearS, float2(texPos12.x, texPos0.y)).r;
            float s = tex.sample(linearS, float2(texPos12.x, texPos3.y)).r;
            float w = tex.sample(linearS, float2(texPos0.x,  texPos12.y)).r;
            float e = tex.sample(linearS, float2(texPos3.x,  texPos12.y)).r;
            float wc = w12.x * w12.y;
            float wn = w12.x * w0.y;
            float ws = w12.x * w3.y;
            float ww = w0.x  * w12.y;
            float we = w3.x  * w12.y;
            float filtered = clamp((c * wc + n * wn + s * ws + w * ww + e * we) / max(wc + wn + ws + ww + we, 1e-5f), 0.0f, 1.0f);
            if (p.sharpenStrength > 0.0f) {
                filtered = casSharpenScalar(filtered, n, s, e, w, p.sharpenStrength);
            }
            return filtered;
        }

        fragment float4 fragmentShader(VertexOut in [[stage_in]],
                                        texture2d<float> texture [[texture(0)]],
                                        constant ScalingParams &scaling [[buffer(0)]]) {
            constexpr sampler nearestS(mag_filter::nearest, min_filter::nearest, address::clamp_to_edge);
            constexpr sampler linearS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            if (scaling.mode == 0u) {
                return texture.sample(nearestS, in.texCoord);
            }
            float2 srcSize = max(scaling.sourceSize, float2(1.0f));
            float2 invSrc = 1.0f / srcSize;
            if (scaling.mode == 1u) {
                float2 support = max(float2(1.0f), (srcSize / max(scaling.destSize, float2(1.0f))) * 0.5f);
                float2 halfStep = (0.5f * support) * invSrc;
                float2 outerStep = (1.5f * support) * invSrc;
                float3 i0 = texture.sample(linearS, in.texCoord + float2(-halfStep.x, -halfStep.y)).rgb;
                float3 i1 = texture.sample(linearS, in.texCoord + float2( halfStep.x, -halfStep.y)).rgb;
                float3 i2 = texture.sample(linearS, in.texCoord + float2(-halfStep.x,  halfStep.y)).rgb;
                float3 i3 = texture.sample(linearS, in.texCoord + float2( halfStep.x,  halfStep.y)).rgb;
                float3 oN = texture.sample(linearS, in.texCoord + float2(0.0f, -outerStep.y)).rgb;
                float3 oS = texture.sample(linearS, in.texCoord + float2(0.0f,  outerStep.y)).rgb;
                float3 oE = texture.sample(linearS, in.texCoord + float2( outerStep.x, 0.0f)).rgb;
                float3 oW = texture.sample(linearS, in.texCoord + float2(-outerStep.x, 0.0f)).rgb;
                constexpr float wInner = 81.0f / 256.0f;
                constexpr float wOuter = -9.0f / 128.0f;
                constexpr float invTotal = 64.0f / 63.0f;
                float3 filtered = clamp(((i0 + i1 + i2 + i3) * wInner + (oN + oS + oE + oW) * wOuter) * invTotal, 0.0f, 1.0f);
                if (scaling.sharpenStrength > 0.0f) {
                    filtered = casSharpenRGB(filtered, i0, i3, i1, i2, scaling.sharpenStrength);
                }
                return float4(filtered, 1.0f);
            }
            float2 samplePos = in.texCoord * srcSize;
            float2 texPos1 = floor(samplePos - 0.5f) + 0.5f;
            float2 f = samplePos - texPos1;
            float2 f2 = f * f;
            float2 f3 = f2 * f;
            float2 w0 = f2 - 0.5f * (f3 + f);
            float2 w1 = 1.5f * f3 - 2.5f * f2 + 1.0f;
            float2 w3 = 0.5f * (f3 - f2);
            float2 w2 = 1.0f - w0 - w1 - w3;
            float2 w12 = w1 + w2;
            float2 offset12 = w2 / max(w12, float2(1e-5f));
            float2 texPos0 = (texPos1 - 1.0f) * invSrc;
            float2 texPos3 = (texPos1 + 2.0f) * invSrc;
            float2 texPos12 = (texPos1 + offset12) * invSrc;
            float3 c = texture.sample(linearS, float2(texPos12.x, texPos12.y)).rgb;
            float3 n = texture.sample(linearS, float2(texPos12.x, texPos0.y)).rgb;
            float3 s = texture.sample(linearS, float2(texPos12.x, texPos3.y)).rgb;
            float3 w = texture.sample(linearS, float2(texPos0.x,  texPos12.y)).rgb;
            float3 e = texture.sample(linearS, float2(texPos3.x,  texPos12.y)).rgb;
            float wc = w12.x * w12.y;
            float wn = w12.x * w0.y;
            float ws = w12.x * w3.y;
            float ww = w0.x  * w12.y;
            float we = w3.x  * w12.y;
            float3 filtered = clamp((c * wc + n * wn + s * ws + w * ww + e * we) / max(wc + wn + ws + ww + we, 1e-5f), 0.0f, 1.0f);
            if (scaling.sharpenStrength > 0.0f) {
                filtered = casSharpenRGB(filtered, n, s, e, w, scaling.sharpenStrength);
            }
            return float4(filtered, 1.0f);
        }

        struct ColorConversion {
            float4 red;
            float4 green;
            float4 blue;
        };
        fragment float4 fragmentShaderNV12(VertexOut in [[stage_in]],
                                           texture2d<float> lumaTexture [[texture(0)]],
                                           texture2d<float> chromaTexture [[texture(1)]],
                                           constant ColorConversion &conversion [[buffer(0)]],
                                           constant ScalingParams &scaling [[buffer(1)]]) {
            constexpr sampler chromaS(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float y = sampleLumaFiltered(lumaTexture, in.texCoord, scaling);
            // Both 4:2:0 and 4:2:2 subsampling halve chroma horizontally (left-cosited);
            // 4:2:2 preserves full vertical chroma resolution (chroma height == luma height).
            float chromaXOffset = lumaTexture.get_width() > chromaTexture.get_width()
                ? (0.25f / max(float(chromaTexture.get_width()), 1.0f))
                : 0.0f;
            float2 chromaUV = in.texCoord + float2(chromaXOffset, 0.0f);
            float2 cbcr = chromaTexture.sample(chromaS, chromaUV).rg;
            float4 sample = float4(y, cbcr, 1.0f);
            return float4(clamp(dot(conversion.red, sample), 0.0f, 1.0f),
                          clamp(dot(conversion.green, sample), 0.0f, 1.0f),
                          clamp(dot(conversion.blue, sample), 0.0f, 1.0f), 1.0f);
        }
        """

    /// Production initializer: drives `LocalCastMetalView`'s `CAMetalLayer` from
    /// a dedicated high-priority render thread (`CAMetalDisplayLink` on macOS 14+,
    /// `CVDisplayLink` + render queue on macOS 13) with `maximumDrawableCount = 2`.
    convenience init?(metalView: LocalCastMetalView) {
        guard let device = metalView.metalLayer.device ?? MTLCreateSystemDefaultDevice() else { return nil }
        self.init(
            hostView: metalView,
            mtkView: nil,
            metalView: metalView,
            metalLayer: metalView.metalLayer,
            device: device,
            pixelFormat: metalView.metalLayer.pixelFormat
        )
    }

    /// Legacy / unit-test initializer accepting an `MTKView`. Also configures
    /// `maximumDrawableCount = 2`, the fast zero-`sin()` shader, and lock-based
    /// presentation callbacks with zero per-frame main-thread hops.
    convenience init?(mtkView: MTKView) {
        guard let device = mtkView.device ?? MTLCreateSystemDefaultDevice() else { return nil }
        self.init(
            hostView: mtkView,
            mtkView: mtkView,
            metalView: nil,
            metalLayer: mtkView.layer as? CAMetalLayer,
            device: device,
            pixelFormat: mtkView.colorPixelFormat
        )
    }

    private init?(
        hostView: NSView,
        mtkView: MTKView?,
        metalView: LocalCastMetalView?,
        metalLayer: CAMetalLayer?,
        device: MTLDevice,
        pixelFormat: MTLPixelFormat
    ) {
        guard let commandQueue = device.makeCommandQueue() else { return nil }
        self.hostView = hostView
        self.mtkView = mtkView
        self.metalView = metalView
        self.metalLayer = metalLayer
        self.device = device
        self.commandQueue = commandQueue

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }
        self.textureCache = cache

        var library: MTLLibrary?
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            logger.info("🖥️ MetalRenderer: Compiled inline shaders successfully")
        } catch {
            logger.error("🖥️ MetalRenderer: Failed to compile shaders: \(error.localizedDescription)")
        }

        if let library,
           let vertexFunc = library.makeFunction(name: "vertexShader"),
           let fragmentFunc = library.makeFunction(name: "fragmentShader"),
           let nv12Func = library.makeFunction(name: "fragmentShaderNV12") {
            self.pipelineState = Self.makePipeline(device: device, vertex: vertexFunc, fragment: fragmentFunc, pixelFormat: pixelFormat, logger: logger)
            self.nv12PipelineState = Self.makePipeline(device: device, vertex: vertexFunc, fragment: nv12Func, pixelFormat: pixelFormat, logger: logger)
            if pixelFormat == .bgra8Unorm {
                self.canvasBGRAPipelineState = self.pipelineState
                self.canvasNV12PipelineState = self.nv12PipelineState
            } else {
                self.canvasBGRAPipelineState = Self.makePipeline(
                    device: device, vertex: vertexFunc, fragment: fragmentFunc,
                    pixelFormat: .bgra8Unorm, logger: logger
                )
                self.canvasNV12PipelineState = Self.makePipeline(
                    device: device, vertex: vertexFunc, fragment: nv12Func,
                    pixelFormat: .bgra8Unorm, logger: logger
                )
            }
        } else {
            logger.error("🖥️ MetalRenderer: Could not create shader functions")
            self.pipelineState = nil
        }

        let vertexData: [Float] = [-1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, 1.0]
        self.vertices = device.makeBuffer(bytes: vertexData, length: vertexData.count * MemoryLayout<Float>.stride, options: [])
        let texCoordData: [Float] = [0.0, 1.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0]
        self.texCoords = device.makeBuffer(bytes: texCoordData, length: texCoordData.count * MemoryLayout<Float>.stride, options: [])
        let identityData: [Float] = [-1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, 1.0]
        self.identityVertices = device.makeBuffer(bytes: identityData, length: identityData.count * MemoryLayout<Float>.stride, options: [])

        guard pipelineState != nil, nv12PipelineState != nil,
              canvasBGRAPipelineState != nil, canvasNV12PipelineState != nil,
              vertices != nil, texCoords != nil, identityVertices != nil else { return nil }
        super.init()

        // Configure double-buffered swapchain (maximumDrawableCount = 2) and sRGB baseline.
        let resolvedLayer = metalLayer ?? (mtkView?.layer as? CAMetalLayer)
        if let resolvedLayer {
            resolvedLayer.maximumDrawableCount = 2
            resolvedLayer.colorspace = MetalColorSpaceSelection.srgb.cgColorSpace
            resolvedLayer.wantsExtendedDynamicRangeContent = false
        }

        if let mtkView {
            mtkView.device = device
            mtkView.delegate = self
            mtkView.isPaused = false
            mtkView.enableSetNeedsDisplay = false
            mtkView.preferredFramesPerSecond = Self.displayMaxFPS(for: mtkView)
            mtkView.framebufferOnly = true
            if let layer = mtkView.layer as? CAMetalLayer {
                layer.maximumDrawableCount = 2
                layer.colorspace = MetalColorSpaceSelection.srgb.cgColorSpace
                layer.wantsExtendedDynamicRangeContent = false
            }
            presentationLock.withLock { _currentDrawableSize = mtkView.drawableSize }
            applyDisplaySyncPolicyForCurrentScreen()
        } else if let metalView {
            let maxFPS = Self.displayMaxFPS(for: metalView)
            presentationLock.withLock { _currentDrawableSize = metalView.metalLayer.drawableSize }
            applyDisplaySyncPolicy(for: metalView.displayCapabilities)
            metalView.onDrawableSizeChanged = { [weak self] size in
                self?.drawableSizeDidChange(size)
            }
            metalView.onScreenChanged = { [weak self] in
                guard let self, let view = self.metalView else { return }
                let capabilities = view.displayCapabilities
                self.displayDriver?.updateMaxFPS(capabilities.maximumFramesPerSecond)
                self.applyDisplaySyncPolicy(for: capabilities)
            }
            displayDriver = MetalDisplayDriver(
                metalLayer: metalView.metalLayer,
                maxFPS: maxFPS
            ) { [weak self] drawable, targetTimestamp, targetPresentationTimestamp in
                self?.renderTick(
                    suppliedDrawable: drawable,
                    targetTimestamp: targetTimestamp,
                    targetPresentationTimestamp: targetPresentationTimestamp
                )
            }
        }

        logger.info("MetalRenderer initialized (dedicatedRenderThread=\(self.displayDriver != nil), maxDrawables=2)")
    }

    private static func makePipeline(
        device: MTLDevice, vertex: MTLFunction, fragment: MTLFunction,
        pixelFormat: MTLPixelFormat, logger: Logger
    ) -> MTLRenderPipelineState? {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = pixelFormat
        do {
            return try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            logger.error("🖥️ MetalRenderer: Failed to create pipeline state: \(error.localizedDescription)")
            return nil
        }
    }

    private func drawableSizeDidChange(_ size: CGSize) {
        presentationLock.withLock {
            _currentDrawableSize = size
            _presentationDirty = true
        }
        displayDriver?.requestImmediateRender()
    }

    /// Caller holds `renderLock`.
    private func updateVertexBufferLocked(sourceWidth: Int, sourceHeight: Int, viewSize size: CGSize) {
        guard sourceWidth > 0 && sourceHeight > 0, size.width > 0 && size.height > 0 else { return }
        if size == lastDrawableSize && vertices != nil { return }
        lastDrawableSize = size

        let fit = Self.aspectFitRect(source: CGSize(width: sourceWidth, height: sourceHeight), in: size)
        let scaleX = Float(fit.width / size.width)
        let scaleY = Float(fit.height / size.height)
        let vertexData: [Float] = [
            -scaleX, -scaleY,
            scaleX, -scaleY,
            -scaleX, scaleY,
            scaleX, scaleY
        ]
        vertices = device.makeBuffer(bytes: vertexData, length: vertexData.count * MemoryLayout<Float>.stride, options: [])
    }

    func update(with imageBuffer: CVImageBuffer, sequence: UInt32? = nil) {
        frameQueueLock.lock()
        let generation = streamGeneration
        let disconnected = pauseReasons.contains(.disconnected)
        let cache = textureCache
        frameQueueLock.unlock()
        guard !disconnected, let cache else { return }

        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)

        let pixelFormat = CVPixelBufferGetPixelFormatType(imageBuffer)
        let isBiPlanarYCbCr = VideoColorConversion.isBiPlanarYCbCr(pixelFormat)
        guard isBiPlanarYCbCr || pixelFormat == kCVPixelFormatType_32BGRA
                || pixelFormat == kCVPixelFormatType_32RGBA else {
            reportDecodeFailure("Unsupported decoded pixel format: \(pixelFormat)", generation: generation)
            return
        }

        guard var frame = isBiPlanarYCbCr
            ? makeNV12Frame(imageBuffer, width: width, height: height, cache: cache, pixelFormat: pixelFormat)
            : makeBGRAFrame(imageBuffer, width: width, height: height, cache: cache, pixelFormat: pixelFormat) else {
            reportDecodeFailure("Could not create a Metal texture for the decoded frame.", generation: generation)
            return
        }

        let now = CACurrentMediaTime()
        frameQueueLock.lock()
        guard generation == streamGeneration, !pauseReasons.contains(.disconnected) else {
            frameQueueLock.unlock()
            return
        }
        pendingTiles = PendingCanvasTiles()
        let cap = VideoPlaybackClock.capacity(_latencyMode)
        playback.arrived(at: now)
        frame.sequence = sequence
        frameQueue.append(frame)
        if frameQueue.count > cap {
            if collectNetworkDetails { presentationSkips += frameQueue.count - cap }
            frameQueue.removeFirst(frameQueue.count - cap)
        }
        frameCount += 1
        let count = frameCount
        let wakeImmediately = _latencyMode == .low && pauseReasons.isEmpty
        frameQueueLock.unlock()

        if wakeImmediately {
            displayDriver?.requestImmediateRender()
        }

        if count % 120 == 0 {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    private static func displayMaxFPS(for view: NSView) -> Int {
        let fps = (view.window?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60
        return fps > 0 ? fps : 60
    }

    // MARK: - MTKViewDelegate (compatibility & unit-test path)

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        logger.info("View size changed to \(size.width)x\(size.height)")
        view.preferredFramesPerSecond = Self.displayMaxFPS(for: view)
        presentationLock.withLock {
            _currentDrawableSize = size
            _presentationDirty = true
        }
        Task { @MainActor in view.needsDisplay = true }
    }

    func draw(in view: MTKView) {
        presentationLock.withLock { _currentDrawableSize = view.drawableSize }
        renderTick(suppliedDrawable: nil, mtkView: view)
    }

    // MARK: - Unified off-main-thread / MTKView render tick

    private struct PresentationSource {
        let texture: MTLTexture
        let chroma: MTLTexture?
        let srcWidth: Int
        let srcHeight: Int
        let retain: DecodedFrame?
        let colorConversion: VideoColorConversion?
        let colorSpace: MetalColorSpaceSelection
    }

    private struct PresentationTarget {
        let drawableSize: CGSize
        let suppliedDrawable: CAMetalDrawable?
        let mtkView: MTKView?
        let targetPresentationTimestamp: CFTimeInterval?
    }

    /// Execute one presentation step. Runs on the dedicated render thread when
    /// driven by `MetalDisplayDriver`, or on main when called via `MTKView`.
    func renderTick(
        suppliedDrawable: CAMetalDrawable?,
        targetTimestamp: CFTimeInterval? = nil,
        targetPresentationTimestamp: CFTimeInterval? = nil,
        mtkView: MTKView? = nil
    ) {
        _ = targetTimestamp
        let now = CACurrentMediaTime()
        frameQueueLock.lock()
        guard pauseReasons.isEmpty else { frameQueueLock.unlock(); return }
        let patches = pendingTiles
        pendingTiles = PendingCanvasTiles()
        let hasCanvas = renderLock.withLock { canvasTexture != nil }
        let newest = !patches.tiles.isEmpty || hasCanvas
        let dequeued = dequeueFrame(
            now: now,
            targetPresentationTimestamp: targetPresentationTimestamp,
            newest: newest
        )
        let frame = lastPresentedFrame
        frameQueueLock.unlock()

        if patches.needsFullPicture {
            reportFailure("Too many queued screen patches. A fresh picture is required.")
        }
        guard let frame else { return }

        renderLock.lock()
        defer { renderLock.unlock() }

        if dequeued { canvasTexture = nil }
        let patched = !patches.tiles.isEmpty && composeCanvasLocked(seed: frame, tiles: patches.tiles)
        if dequeued || patched {
            presentationLock.withLock {
                presentation.pictureChanged(sequence: patched ? (patches.sequence ?? frame.sequence) : frame.sequence)
                _presentationDirty = true
            }
        }

        let currentSize: CGSize
        if let mtkView {
            currentSize = mtkView.drawableSize
        } else if let suppliedDrawable {
            currentSize = CGSize(width: suppliedDrawable.texture.width, height: suppliedDrawable.texture.height)
        } else {
            currentSize = presentationLock.withLock { _currentDrawableSize }
        }

        let dirty = presentationLock.withLock { _presentationDirty }
        guard dirty || currentSize != lastDrawableSize else { return }
        guard currentSize.width > 0, currentSize.height > 0 else { return }

        let target = PresentationTarget(
            drawableSize: currentSize,
            suppliedDrawable: suppliedDrawable,
            mtkView: mtkView,
            targetPresentationTimestamp: targetPresentationTimestamp
        )
        let source = makePresentationSourceLocked(for: frame)
        let presented = presentTextureLocked(source: source, target: target)
        presentationLock.withLock { _presentationDirty = !presented }
    }

    /// Caller holds `renderLock`.
    private func makePresentationSourceLocked(for frame: DecodedFrame) -> PresentationSource {
        if let canvas = canvasTexture {
            return PresentationSource(
                texture: canvas, chroma: nil,
                srcWidth: canvas.width, srcHeight: canvas.height,
                retain: nil, colorConversion: nil, colorSpace: frame.colorSpace
            )
        }
        return PresentationSource(
            texture: frame.texture, chroma: frame.chromaTexture,
            srcWidth: frame.width, srcHeight: frame.height,
            retain: frame, colorConversion: frame.colorConversion, colorSpace: frame.colorSpace
        )
    }

    /// Caller holds frameQueueLock.
    private func dequeueFrame(
        now: CFTimeInterval,
        targetPresentationTimestamp: CFTimeInterval?,
        newest: Bool
    ) -> Bool {
        let count = playback.consume(
            at: now,
            queued: frameQueue.count,
            mode: _latencyMode,
            newest: newest,
            first: lastPresentedFrame == nil,
            targetPresentationTimestamp: targetPresentationTimestamp
        )
        guard count > 0 else { return false }
        if collectNetworkDetails { presentationSkips += count - 1 }
        lastPresentedFrame = frameQueue[count - 1]
        frameQueue.removeFirst(count)
        return true
    }

    private func applyColorSpaceIfNeeded(_ selection: MetalColorSpaceSelection) {
        let changed: Bool = presentationLock.withLock {
            guard selection != _activeColorSpace else { return false }
            _activeColorSpace = selection
            return true
        }
        guard changed else { return }
        let applyLayer = { [weak self] in
            guard let self else { return }
            let layer = self.metalLayer ?? (self.mtkView?.layer as? CAMetalLayer)
            if let layer {
                layer.colorspace = selection.cgColorSpace
                layer.wantsExtendedDynamicRangeContent = selection.wantsExtendedDynamicRange
            }
            self.logger.info("🎨 MetalRenderer: Color space → \(selection.colorSpaceName), EDR=\(selection.wantsExtendedDynamicRange)")
        }
        if Thread.isMainThread {
            applyLayer()
        } else {
            DispatchQueue.main.async(execute: applyLayer)
        }
    }

    /// Caller holds `renderLock`.
    private func presentTextureLocked(
        source: PresentationSource,
        target: PresentationTarget
    ) -> Bool {
        applyColorSpaceIfNeeded(source.colorSpace)
        let pipeline = source.chroma != nil ? nv12PipelineState : pipelineState
        guard let pipeline else { return false }

        let drawable: CAMetalDrawable
        let renderPassDescriptor: MTLRenderPassDescriptor
        if let suppliedDrawable = target.suppliedDrawable {
            drawable = suppliedDrawable
            let desc = MTLRenderPassDescriptor()
            desc.colorAttachments[0].texture = drawable.texture
            desc.colorAttachments[0].storeAction = .store
            renderPassDescriptor = desc
        } else if let mtkView = target.mtkView {
            guard let viewDrawable = mtkView.currentDrawable,
                  let viewPass = mtkView.currentRenderPassDescriptor else { return false }
            drawable = viewDrawable
            renderPassDescriptor = viewPass
        } else if let layer = metalLayer, let next = layer.nextDrawable() {
            drawable = next
            let desc = MTLRenderPassDescriptor()
            desc.colorAttachments[0].texture = next.texture
            desc.colorAttachments[0].storeAction = .store
            renderPassDescriptor = desc
        } else {
            return false
        }

        let resolvedSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let previousSource = presentationLock.withLock { (_sourceWidth, _sourceHeight) }
        if source.srcWidth != previousSource.0 || source.srcHeight != previousSource.1 {
            presentationLock.withLock {
                _sourceWidth = source.srcWidth
                _sourceHeight = source.srcHeight
            }
            lastDrawableSize = .zero
            logger.info("🖥️ MetalRenderer: Source resolution changed to \(source.srcWidth)x\(source.srcHeight)")
        }
        if resolvedSize != lastDrawableSize || vertices == nil {
            updateVertexBufferLocked(sourceWidth: source.srcWidth, sourceHeight: source.srcHeight, viewSize: resolvedSize)
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(), let vertices else {
            reportFailure("Metal could not prepare a display command.")
            return false
        }

        let sourceSize = CGSize(width: source.srcWidth, height: source.srcHeight)
        let fittedDest = Self.aspectFitRect(source: sourceSize, in: resolvedSize).size
        let fillsDrawable = abs(fittedDest.width - resolvedSize.width) <= 0.5
            && abs(fittedDest.height - resolvedSize.height) <= 0.5
        if fillsDrawable {
            renderPassDescriptor.colorAttachments[0].loadAction = .dontCare
        } else {
            renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            renderPassDescriptor.colorAttachments[0].loadAction = .clear
        }

        guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            reportFailure("Metal could not create a display encoder.")
            return false
        }

        renderEncoder.setRenderPipelineState(pipeline)
        renderEncoder.setVertexBuffer(vertices, offset: 0, index: 0)
        renderEncoder.setVertexBuffer(texCoords, offset: 0, index: 1)
        renderEncoder.setFragmentTexture(source.texture, index: 0)
        var scaling = MetalScalingUniforms(source: sourceSize, fittedDest: fittedDest)
        if let chroma = source.chroma, var conversion = source.colorConversion {
            renderEncoder.setFragmentTexture(chroma, index: 1)
            renderEncoder.setFragmentBytes(&conversion, length: MemoryLayout<VideoColorConversion>.stride, index: 0)
            renderEncoder.setFragmentBytes(&scaling, length: MemoryLayout<MetalScalingUniforms>.stride, index: 1)
        } else {
            renderEncoder.setFragmentBytes(&scaling, length: MemoryLayout<MetalScalingUniforms>.stride, index: 0)
        }
        renderEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        renderEncoder.endEncoding()

        observePresentation(
            commandBuffer,
            drawable: drawable,
            retaining: source.retain,
            targetPresentationTimestamp: target.targetPresentationTimestamp
        )
        commandBuffer.present(drawable)
        commandBuffer.commit()
        return true
    }

    /// Lock-based presentation tracking with ZERO per-frame `DispatchQueue.main.async`
    /// dispatches on the hot path. Errors hop to main via `reportFailure`.
    private func observePresentation(
        _ commandBuffer: MTLCommandBuffer,
        drawable: MTLDrawable,
        retaining frame: DecodedFrame?,
        targetPresentationTimestamp: CFTimeInterval?
    ) {
        let ticket = presentationLock.withLock { presentation.current }
        let receipt = MetalPresentation.Receipt(targetPresentationTime: targetPresentationTimestamp)
        commandBuffer.addCompletedHandler { [weak self] buffer in
            withExtendedLifetime(frame) {}
            guard let self else { return }
            let error = buffer.status == .completed ? nil : buffer.error?.localizedDescription ?? "Metal display command failed."
            if let error {
                let pending = self.presentationLock.withLock { () -> Bool in
                    if ticket == self.presentation.current { self._presentationDirty = true }
                    return self.presentation.isPending(ticket)
                }
                if pending { self.reportFailure(error) }
            } else {
                self.receive(.completed, receipt: receipt, ticket: ticket)
            }
        }
        drawable.addPresentedHandler { [weak self] drawable in
            let time = drawable.presentedTime
            self?.receive(.presented(at: time), receipt: receipt, ticket: ticket)
        }
    }

    private func receive(_ event: MetalPresentation.Receipt.Event, receipt: MetalPresentation.Receipt,
                         ticket: MetalPresentation.Ticket) {
        let confirmed: Bool = presentationLock.withLock {
            if case .presented(let time) = event, time == 0, ticket == presentation.current {
                _presentationDirty = true
            }
            guard receipt.record(event),
                  presentation.confirm(
                    ticket,
                    targetPresentationTime: receipt.targetPresentationTime,
                    presentedTime: receipt.presentedTime
                  ) else { return false }
            _lastPresentationTime = receipt.presentedTime
            return true
        }
        if confirmed {
            onFramePresented?()
        }
    }

    private func makeNV12Frame(
        _ imageBuffer: CVImageBuffer, width: Int, height: Int,
        cache: CVMetalTextureCache, pixelFormat: OSType
    ) -> DecodedFrame? {
        let lumaWidth = CVPixelBufferGetWidthOfPlane(imageBuffer, 0)
        let lumaHeight = CVPixelBufferGetHeightOfPlane(imageBuffer, 0)
        let chromaWidth = CVPixelBufferGetWidthOfPlane(imageBuffer, 1)
        let chromaHeight = CVPixelBufferGetHeightOfPlane(imageBuffer, 1)
        let is10Bit = VideoColorConversion.is10BitBiPlanar(pixelFormat)
        let lumaFormat: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let chromaFormat: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm

        var lumaCV: CVMetalTexture?
        var chromaCV: CVMetalTexture?
        let lumaStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, imageBuffer, nil, lumaFormat, lumaWidth, lumaHeight, 0, &lumaCV)
        let chromaStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, imageBuffer, nil, chromaFormat, chromaWidth, chromaHeight, 1, &chromaCV)

        guard lumaStatus == kCVReturnSuccess, chromaStatus == kCVReturnSuccess,
              let lumaCV, let chromaCV,
              let luma = CVMetalTextureGetTexture(lumaCV),
              let chroma = CVMetalTextureGetTexture(chromaCV) else {
            logger.error("🖥️ MetalRenderer: Failed to create YCbCr plane textures: \(lumaStatus)/\(chromaStatus)")
            return nil
        }

        return DecodedFrame(
            texture: luma,
            chromaTexture: chroma,
            cvTextures: [lumaCV, chromaCV],
            pixelBuffer: imageBuffer,
            isNV12: true,
            colorConversion: VideoColorConversion(imageBuffer: imageBuffer),
            colorSpace: MetalColorSpaceSelection.resolve(imageBuffer: imageBuffer),
            width: width,
            height: height
        )
    }

    private func makeBGRAFrame(_ imageBuffer: CVImageBuffer, width: Int, height: Int, cache: CVMetalTextureCache, pixelFormat: OSType) -> DecodedFrame? {
        let mtlPixelFormat: MTLPixelFormat = pixelFormat == kCVPixelFormatType_32RGBA ? .rgba8Unorm : .bgra8Unorm
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, imageBuffer, nil, mtlPixelFormat, width, height, 0, &cvTexture)

        guard status == kCVReturnSuccess, let cvTex = cvTexture,
              let mtlTexture = CVMetalTextureGetTexture(cvTex) else {
            logger.error("🖥️ MetalRenderer: Failed to create Metal texture: \(status)")
            return nil
        }

        return DecodedFrame(
            texture: mtlTexture,
            chromaTexture: nil,
            cvTextures: [cvTex],
            pixelBuffer: imageBuffer,
            isNV12: false,
            colorConversion: VideoColorConversion(imageBuffer: imageBuffer),
            colorSpace: MetalColorSpaceSelection.resolve(imageBuffer: imageBuffer),
            width: width,
            height: height
        )
    }

    // MARK: - Region-aware tiles

    func applyTile(x: Int, y: Int, width: Int, height: Int, bgra: Data, sequence: UInt32? = nil) {
        guard x >= 0, y >= 0, width > 0, height > 0, width <= 16_384, height <= 16_384,
              bgra.count == width * height * 4 else { return }
        frameQueueLock.lock()
        let wake: Bool
        if !pauseReasons.contains(.disconnected), let seed = frameQueue.last ?? lastPresentedFrame,
           x <= seed.width - width, y <= seed.height - height {
            pendingTiles.append(.init(x: x, y: y, width: width, height: height, bgra: bgra), sequence: sequence)
            wake = pauseReasons.isEmpty
        } else {
            wake = false
        }
        frameQueueLock.unlock()
        if wake { displayDriver?.requestImmediateRender() }
    }

    func applyRefinement(_ tiles: [TileCodec.Tile]) -> Bool {
        frameQueueLock.lock()
        defer { frameQueueLock.unlock() }
        guard pauseReasons.isEmpty, pendingTiles.sequence == nil, !pendingTiles.needsFullPicture,
              pendingTiles.tiles.count + tiles.count <= 64,
              let seed = frameQueue.last ?? lastPresentedFrame,
              tiles.allSatisfy({ $0.x + $0.width <= seed.width && $0.y + $0.height <= seed.height })
        else { return false }
        for tile in tiles { pendingTiles.append(tile) }
        return true
    }

    /// Caller holds `renderLock`.
    private func composeCanvasLocked(seed: DecodedFrame, tiles: [TileCodec.Tile]) -> Bool {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let canvas = canvasTexture ?? makeCanvasLocked(seed: seed, on: commandBuffer),
              let blit = commandBuffer.makeBlitCommandEncoder() else {
            reportFailure("Metal could not prepare the screen canvas.")
            return false
        }
        for tile in tiles {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: tile.width, height: tile.height, mipmapped: false)
            descriptor.storageMode = .shared
            guard let patch = device.makeTexture(descriptor: descriptor) else {
                blit.endEncoding()
                reportFailure("Metal could not allocate a screen patch.")
                return false
            }
            tile.bgra.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                patch.replace(region: MTLRegionMake2D(0, 0, tile.width, tile.height),
                              mipmapLevel: 0, withBytes: base, bytesPerRow: tile.width * 4)
            }
            blit.copy(from: patch, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: tile.width, height: tile.height, depth: 1),
                      to: canvas, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: tile.x, y: tile.y, z: 0))
        }
        blit.endEncoding()
        canvasTexture = canvas
        commandBuffer.addCompletedHandler { [weak self] buffer in
            withExtendedLifetime(seed) {}
            guard let self, buffer.status != .completed else { return }
            let message = buffer.error?.localizedDescription ?? "Metal failed to update the screen canvas."
            self.renderLock.withLock {
                guard self.canvasTexture === canvas else { return }
                self.canvasTexture = nil
            }
            self.presentationLock.withLock { self.presentation.invalidateCallbacks() }
            self.frameQueueLock.lock()
            self.lastPresentedFrame = nil
            if self.frameQueue.isEmpty { self.pendingTiles = PendingCanvasTiles() }
            self.frameQueueLock.unlock()
            self.reportFailure(message)
        }
        commandBuffer.commit()
        return true
    }

    private func makeCanvasLocked(seed: DecodedFrame, on commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        guard let pipeline = seed.isNV12 ? canvasNV12PipelineState : canvasBGRAPipelineState,
              let identityVertices, let texCoords else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: seed.width, height: seed.height, mipmapped: false)
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .private
        guard let canvas = device.makeTexture(descriptor: desc) else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = canvas
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(identityVertices, offset: 0, index: 0)
        encoder.setVertexBuffer(texCoords, offset: 0, index: 1)
        encoder.setFragmentTexture(seed.texture, index: 0)
        let canvasSize = CGSize(width: seed.width, height: seed.height)
        var scaling = MetalScalingUniforms(source: canvasSize, fittedDest: canvasSize, sharpen: false)
        if let chroma = seed.chromaTexture {
            encoder.setFragmentTexture(chroma, index: 1)
            var conversion = seed.colorConversion
            encoder.setFragmentBytes(&conversion, length: MemoryLayout<VideoColorConversion>.stride, index: 0)
            encoder.setFragmentBytes(&scaling, length: MemoryLayout<MetalScalingUniforms>.stride, index: 1)
        } else {
            encoder.setFragmentBytes(&scaling, length: MemoryLayout<MetalScalingUniforms>.stride, index: 0)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return canvas
    }
}
