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
    private let mtkView: MTKView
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
    //
    // Frames arrive in clumps (the link's ±30-40 ms jitter), so presenting each
    // one the instant it decodes makes motion play back unevenly even when no
    // frame is lost. We queue decoded frames and release them on a steady,
    // time-based cadence (the measured source interval), decoupled from both
    // bursty arrival and the display refresh rate. The buffer depth adapts to
    // measured jitter: deeper when the link is jittery, ~1 frame when it's
    // clean, so we add only as much latency as smoothness requires.
    private let frameQueueLock = NSLock()
    private var frameQueue: [DecodedFrame] = []
    private let collectNetworkDetails = UserDefaults.standard.bool(forKey: "localCastNetworkDiagnostics")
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

    private var _latencyMode: LocalCastConfiguration.LatencyMode =
        (UserDefaults.standard.string(forKey: "localCastLatencyMode")
            .flatMap(LocalCastConfiguration.LatencyMode.init(rawValue:))) ?? .low
    var latencyMode: LocalCastConfiguration.LatencyMode {
        get { frameQueueLock.lock(); defer { frameQueueLock.unlock() }; return _latencyMode }
        set {
            frameQueueLock.lock()
            _latencyMode = newValue
            playback = VideoPlaybackClock()
            let cap = VideoPlaybackClock.capacity(newValue)
            if frameQueue.count > cap {
                if collectNetworkDetails { presentationSkips += frameQueue.count - cap }
                frameQueue.removeFirst(frameQueue.count - cap)
            }
            frameQueueLock.unlock()
        }
    }

    // MARK: - Presentation and pause control

    /// Both callbacks run on the main queue. The display clock is updated
    /// only after successful GPU execution AND drawable presentation.
    var onFramePresented: (() -> Void)?
    private(set) var lastPresentationTime: TimeInterval?
    var onRenderError: ((String) -> Void)?
    private var presentation = MetalPresentation()
    var displayedSequence: UInt32? { presentation.displayedSequence }
    private var presentationDirty = true
    private var lastErrorTime: CFTimeInterval?
    private var canvasTexture: MTLTexture? // Main thread only
    private(set) var activeColorSpace: MetalColorSpaceSelection = .srgb // Main thread only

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
            presentation.invalidateCallbacks()
            presentationDirty = true
            mtkView.isPaused = isPaused
        }
    }

    /// Request a fresh drawable even on a static desktop. The retained image
    /// keeps its original revision so a redraw cannot fake stream progress.
    func retryPresentation() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isPresentationPaused else { return }
            self.presentationDirty = true
            self.mtkView.isPaused = true
            self.mtkView.draw()
            self.mtkView.isPaused = self.isPresentationPaused
        }
    }

    /// Drop old decoded images, queued patches and late GPU callbacks together
    /// when a transport session is rebuilt. Called on the main thread.
    func resetPresentation() {
        dispatchPrecondition(condition: .onQueue(.main))
        presentation.invalidateCallbacks()
        presentationDirty = true
        lastErrorTime = nil
        lastPresentationTime = nil
        canvasTexture = nil
        sourceWidth = 0
        sourceHeight = 0
        lastDrawableSize = .zero
        applyColorSpaceIfNeeded(.srgb, on: mtkView)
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
        mtkView.releaseDrawables()
        var cache: CVMetalTextureCache?
        guard let queue = device.makeCommandQueue(),
              CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else {
            reportFailure("Metal could not rebuild the display resources.")
            return
        }
        commandQueue = queue
        frameQueueLock.lock()
        textureCache = cache
        frameQueueLock.unlock()
        mtkView.isPaused = isPresentationPaused
    }

    private func reportFailure(_ message: String) {
        guard !isPresentationPaused else { return }
        let now = CACurrentMediaTime()
        if let lastErrorTime, now - lastErrorTime < 1 { return }
        lastErrorTime = now
        logger.error("Metal rendering failed: \(message)")
        onRenderError?(message)
    }

    private func reportDecodeFailure(_ message: String, generation: UInt64) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.streamGeneration == generation else { return }
            self.reportFailure(message)
        }
    }

    /// Current jitter-buffer depth (frames queued), for the stats HUD.
    var currentBufferDepth: Int {
        frameQueueLock.lock(); defer { frameQueueLock.unlock() }
        return frameQueue.count
    }

    /// MTKView size for input coordinate normalization.
    var viewSize: CGSize { mtkView.frame.size }

    /// The part of the Metal view actually covered by video, in view points.
    /// The stream is letterboxed or pillarboxed to preserve its aspect ratio,
    /// so remote coordinates must be normalized against this rect rather than
    /// the whole view. Derived from the same source dimensions the vertex
    /// buffer is built from: input used to letterbox against the last
    /// resolution callback instead, which disagrees with what is drawn for
    /// every frame after a host-side resolution change, and permanently in
    /// tile mode where the canvas size never produces a callback. Main thread
    /// only, like the source dimensions it reads.
    var videoRect: CGRect {
        let size = mtkView.frame.size
        return Self.aspectFitRect(source: CGSize(width: sourceWidth, height: sourceHeight), in: size)
    }

    /// Letterbox (bars top and bottom) or pillarbox (bars left and right)
    /// `source` inside `view`, preserving the source aspect ratio. The single
    /// definition of where the video lands: the vertex buffer scales the quad
    /// by it and input normalizes against it, so the picture and the click
    /// cannot end up fitted differently. Degenerate inputs fill the view, which
    /// is what the shader does before a frame has arrived.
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

    /// Re-read the refresh rate of the screen the view is on. Otherwise this is
    /// only set at init and on a drawable size change, so dragging the viewer
    /// between panels of different refresh rates left the display link paced
    /// for the old one.
    func refreshDisplayLink() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.mtkView.preferredFramesPerSecond = Self.displayMaxFPS(for: self.mtkView)
        }
    }

    /// Convert a point from the SwiftUI hosting content view into the MTKView's
    /// coordinate space. This keeps input aligned in full screen where overlays
    /// live in the hosting view but the video is rendered by the Metal view.
    func viewPoint(fromContentPoint point: NSPoint, in contentView: NSView) -> NSPoint {
        let windowPoint = contentView.convert(point, to: nil)
        return mtkView.convert(windowPoint, from: nil)
    }

    /// Convert a window-base point (e.g. `NSEvent.locationInWindow`) into the
    /// MTKView's coordinate space. Input must be normalized against the Metal
    /// view's own bounds, not the hosting view: with a full-size content view and
    /// a transparent titlebar SwiftUI insets the Metal view by the top safe area
    /// in windowed mode, so mapping against the hosting view leaves a vertical
    /// offset that vanishes in full screen (no titlebar). This routes input
    /// through the exact surface the video is drawn on.
    func viewPoint(fromWindowPoint point: NSPoint) -> NSPoint {
        mtkView.convert(point, from: nil)
    }

    /// Whether the Metal view uses a flipped (top-left origin) coordinate space.
    var isViewFlipped: Bool { mtkView.isFlipped }
    private var vertices: MTLBuffer?
    private var texCoords: MTLBuffer?
    /// Full-screen (-1..1) quad, used when converting an NV12 heal frame into
    /// the BGRA canvas (no letterboxing, the target is exactly source-sized).
    private var identityVertices: MTLBuffer?
    
    // Track source resolution for aspect-ratio-preserving scaling
    private var sourceWidth: Int = 0
    private var sourceHeight: Int = 0
    
    // Track last drawable size so we recalculate vertices when it changes
    private var lastDrawableSize: CGSize = .zero
    
    deinit {
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }
    
    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        
        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
        };

        struct ScalingParams {
            float2 sourceSize;
            float2 destSize;
            uint mode; // 0 = exact 1:1, 1 = Lanczos-2 downscale, 2 = Catmull-Rom bicubic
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

        inline float lanczos2(float x) {
            float ax = abs(x);
            if (ax < 1e-5f) return 1.0f;
            if (ax >= 2.0f) return 0.0f;
            float px = M_PI_F * ax;
            return (sin(px) / px) * (sin(px * 0.5f) / (px * 0.5f));
        }

        inline float catmullRom(float x) {
            float ax = abs(x);
            if (ax < 1.0f) return (1.5f * ax - 2.5f) * ax * ax + 1.0f;
            if (ax < 2.0f) return ((-0.5f * ax + 2.5f) * ax - 4.0f) * ax + 2.0f;
            return 0.0f;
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
            float value = 0.0f;
            float weightSum = 0.0f;
            if (p.mode == 1u) {
                float2 support = max(float2(1.0f), (srcSize / max(p.destSize, float2(1.0f))) * 0.5f);
                for (int j = -1; j <= 2; ++j) {
                    float dy = float(j) - 0.5f;
                    float wy = lanczos2(dy);
                    for (int i = -1; i <= 2; ++i) {
                        float dx = float(i) - 0.5f;
                        float w = lanczos2(dx) * wy;
                        float2 sampleUV = uv + (float2(dx, dy) * support) * invSrc;
                        value += tex.sample(linearS, sampleUV).r * w;
                        weightSum += w;
                    }
                }
            } else {
                float2 pixelPos = uv * srcSize - 0.5f;
                float2 base = floor(pixelPos);
                float2 fracPos = pixelPos - base;
                for (int j = -1; j <= 2; ++j) {
                    float wy = catmullRom(float(j) - fracPos.y);
                    for (int i = -1; i <= 2; ++i) {
                        float w = catmullRom(float(i) - fracPos.x) * wy;
                        float2 sampleUV = (base + float2(float(i), float(j)) + 0.5f) * invSrc;
                        value += tex.sample(nearestS, sampleUV).r * w;
                        weightSum += w;
                    }
                }
            }
            float filtered = clamp(value / max(weightSum, 1e-5f), 0.0f, 1.0f);
            if (p.sharpenStrength > 0.0f) {
                float2 stepUV = 1.0f / max(p.destSize, float2(1.0f));
                float n = tex.sample(linearS, uv + float2(0.0f, -stepUV.y)).r;
                float s = tex.sample(linearS, uv + float2(0.0f,  stepUV.y)).r;
                float e = tex.sample(linearS, uv + float2( stepUV.x, 0.0f)).r;
                float w = tex.sample(linearS, uv + float2(-stepUV.x, 0.0f)).r;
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
            float3 rgb = float3(0.0f);
            float weightSum = 0.0f;
            if (scaling.mode == 1u) {
                float2 support = max(float2(1.0f), (srcSize / max(scaling.destSize, float2(1.0f))) * 0.5f);
                for (int j = -1; j <= 2; ++j) {
                    float dy = float(j) - 0.5f;
                    float wy = lanczos2(dy);
                    for (int i = -1; i <= 2; ++i) {
                        float dx = float(i) - 0.5f;
                        float w = lanczos2(dx) * wy;
                        float2 sampleUV = in.texCoord + (float2(dx, dy) * support) * invSrc;
                        rgb += texture.sample(linearS, sampleUV).rgb * w;
                        weightSum += w;
                    }
                }
            } else {
                float2 pixelPos = in.texCoord * srcSize - 0.5f;
                float2 base = floor(pixelPos);
                float2 fracPos = pixelPos - base;
                for (int j = -1; j <= 2; ++j) {
                    float wy = catmullRom(float(j) - fracPos.y);
                    for (int i = -1; i <= 2; ++i) {
                        float w = catmullRom(float(i) - fracPos.x) * wy;
                        float2 sampleUV = (base + float2(float(i), float(j)) + 0.5f) * invSrc;
                        rgb += texture.sample(nearestS, sampleUV).rgb * w;
                        weightSum += w;
                    }
                }
            }
            float3 filtered = clamp(rgb / max(weightSum, 1e-5f), 0.0f, 1.0f);
            if (scaling.sharpenStrength > 0.0f) {
                float2 stepUV = 1.0f / max(scaling.destSize, float2(1.0f));
                float3 n = texture.sample(linearS, in.texCoord + float2(0.0f, -stepUV.y)).rgb;
                float3 s = texture.sample(linearS, in.texCoord + float2(0.0f,  stepUV.y)).rgb;
                float3 e = texture.sample(linearS, in.texCoord + float2( stepUV.x, 0.0f)).rgb;
                float3 w = texture.sample(linearS, in.texCoord + float2(-stepUV.x, 0.0f)).rgb;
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

    init?(mtkView: MTKView) {
        guard let device = mtkView.device ?? MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else { return nil }
        self.mtkView = mtkView
        self.device = device
        self.commandQueue = commandQueue
        
        // Create texture cache for converting CVPixelBuffer to MTLTexture
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }
        self.textureCache = cache
        
        // Compile inline shaders (no .metallib in SwiftPM bundle)
        var library: MTLLibrary?
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            logger.info("🖥️ MetalRenderer: Compiled inline shaders successfully")
        } catch {
            logger.error("🖥️ MetalRenderer: Failed to compile shaders: \(error.localizedDescription)")
        }
        
        // Create pipeline states for both the view's pixel format (e.g. bgr10a2Unorm
        // or bgra8Unorm) and the bgra8Unorm tile/refinement canvas render target.
        if let library = library,
           let vertexFunc = library.makeFunction(name: "vertexShader"),
           let fragmentFunc = library.makeFunction(name: "fragmentShader"),
           let nv12Func = library.makeFunction(name: "fragmentShaderNV12") {
            let viewFormat = mtkView.colorPixelFormat
            self.pipelineState = Self.makePipeline(device: device, vertex: vertexFunc, fragment: fragmentFunc, pixelFormat: viewFormat, logger: logger)
            self.nv12PipelineState = Self.makePipeline(device: device, vertex: vertexFunc, fragment: nv12Func, pixelFormat: viewFormat, logger: logger)
            if viewFormat == .bgra8Unorm {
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
        
        // Create initial vertex buffer for a full-screen quad (will be updated for aspect ratio)
        let vertexData: [Float] = [
            -1.0, -1.0,  // Bottom left
             1.0, -1.0,  // Bottom right
            -1.0,  1.0,  // Top left
             1.0,  1.0   // Top right
        ]
        self.vertices = device.makeBuffer(bytes: vertexData, length: vertexData.count * MemoryLayout<Float>.stride, options: [])
        
        let texCoordData: [Float] = [
            0.0, 1.0,  // Bottom left
            1.0, 1.0,  // Bottom right
            0.0, 0.0,  // Top left
            1.0, 0.0   // Top right
        ]
        self.texCoords = device.makeBuffer(bytes: texCoordData, length: texCoordData.count * MemoryLayout<Float>.stride, options: [])
        
        let identityData: [Float] = [
            -1.0, -1.0,
             1.0, -1.0,
            -1.0,  1.0,
             1.0,  1.0
        ]
        self.identityVertices = device.makeBuffer(bytes: identityData, length: identityData.count * MemoryLayout<Float>.stride, options: [])
        
        guard pipelineState != nil, nv12PipelineState != nil,
              canvasBGRAPipelineState != nil, canvasNV12PipelineState != nil,
              vertices != nil, texCoords != nil, identityVertices != nil else { return nil }
        super.init()
        
        mtkView.device = device
        mtkView.delegate = self
        // Display-linked: draw at the display cadence and release one buffered
        // frame per measured source interval. The jitter buffer needs a steady
        // tick to pace against, so we cannot use draw-on-demand here.
        mtkView.isPaused = false
        mtkView.enableSetNeedsDisplay = false
        mtkView.preferredFramesPerSecond = Self.displayMaxFPS(for: mtkView)
        mtkView.framebufferOnly = true
        // Default to sRGB; per-frame attachments dynamically upgrade the layer
        // to Display P3 or BT.2020 PQ + EDR when wide-gamut / HDR frames arrive.
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.colorspace = MetalColorSpaceSelection.srgb.cgColorSpace
            metalLayer.wantsExtendedDynamicRangeContent = false
        }
        
        if pipelineState != nil {
            logger.info("MetalRenderer initialized successfully")
        } else {
            logger.error("MetalRenderer initialized but pipeline state is INVALID - video will NOT render!")
        }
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
    
    /// Update vertex buffer to maintain aspect ratio when view/source size changes.
    /// Pass the view size explicitly to avoid reading a stale `drawableSize`.
    private func updateVertexBufferForAspectRatio(viewSize: CGSize? = nil) {
        guard sourceWidth > 0 && sourceHeight > 0 else { return }
        
        let size = viewSize ?? mtkView.drawableSize
        guard size.width > 0 && size.height > 0 else { return }
        
        // Skip if nothing changed
        if size == lastDrawableSize && vertices != nil { return }
        lastDrawableSize = size
        
        // Scale the clip-space quad by the same fit the input mapping uses.
        let fit = Self.aspectFitRect(
            source: CGSize(width: sourceWidth, height: sourceHeight), in: size)
        let scaleX = Float(fit.width / size.width)
        let scaleY = Float(fit.height / size.height)
        
        // Update vertex positions to maintain aspect ratio
        let vertexData: [Float] = [
            -scaleX, -scaleY,  // Bottom left
             scaleX, -scaleY,  // Bottom right
            -scaleX,  scaleY,  // Top left
             scaleX,  scaleY   // Top right
        ]
        
        self.vertices = device.makeBuffer(bytes: vertexData, length: vertexData.count * MemoryLayout<Float>.stride, options: [])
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

        // Pick the pipeline per frame off the incoming pixel format so a mixed
        // session renders both: decoded video arrives as 8-bit or 10-bit
        // biplanar YCbCr (4:2:0 or 4:2:2), and any BGRA buffer uses the single-
        // texture pipeline.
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

        // Adapt the buffer depth to measured arrival jitter: depth grows with
        // (jitter / frame interval) so a jittery link gets enough cushion, while
        // a clean link stays near one frame of latency.
        let now = CACurrentMediaTime()
        frameQueueLock.lock()
        guard generation == streamGeneration, !pauseReasons.contains(.disconnected) else {
            frameQueueLock.unlock()
            return
        }
        // A new full picture supersedes earlier patches, including patches
        // from the old resolution that have not been displayed yet.
        pendingTiles = PendingCanvasTiles()
        let cap = VideoPlaybackClock.capacity(_latencyMode)
        playback.arrived(at: now)
        frame.sequence = sequence
        frameQueue.append(frame)
        // Drop-to-newest if the queue outgrows the cap (we're behind).
        if frameQueue.count > cap {
            if collectNetworkDetails { presentationSkips += frameQueue.count - cap }
            frameQueue.removeFirst(frameQueue.count - cap)
        }
        frameCount += 1
        let count = frameCount
        frameQueueLock.unlock()

        if count % 120 == 0 {
            // Flush stale cache entries periodically to bound GPU memory.
            CVMetalTextureCacheFlush(cache, 0)
        }
    }
    
    /// Maximum refresh rate of the screen hosting the view (falling back to the
    /// main screen, then 60). 120 on ProMotion panels, so a 120fps stream is not
    /// halved by the display link.
    private static func displayMaxFPS(for view: NSView) -> Int {
        let fps = (view.window?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60
        return fps > 0 ? fps : 60
    }

    // MARK: - MTKViewDelegate
    
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        logger.info("View size changed to \(size.width)x\(size.height)")
        // The view has a window by now (and may have moved displays), so refresh
        // the display-link cap from the hosting screen's real refresh rate.
        view.preferredFramesPerSecond = Self.displayMaxFPS(for: view)
        // Recalculate aspect ratio using the new size (not the possibly-stale drawableSize)
        updateVertexBufferForAspectRatio(viewSize: size)
        presentationDirty = true
        // Trigger a redraw so the new vertices take effect immediately
        Task { @MainActor in view.needsDisplay = true }
    }
    
    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        frameQueueLock.lock()
        guard pauseReasons.isEmpty else { frameQueueLock.unlock(); return }
        let patches = pendingTiles
        pendingTiles = PendingCanvasTiles()
        // Tiles patch the most recently decoded picture, which may still be in
        // the jitter queue. Drain through that picture in the same transaction.
        let newest = !patches.tiles.isEmpty || canvasTexture != nil
        let dequeued = dequeueFrame(now: now, newest: newest)
        let frame = lastPresentedFrame
        frameQueueLock.unlock()

        if patches.needsFullPicture {
            reportFailure("Too many queued screen patches. A fresh picture is required.")
        }
        guard let frame else { return }
        if dequeued { canvasTexture = nil }
        let patched = !patches.tiles.isEmpty && composeCanvas(seed: frame, tiles: patches.tiles)
        if dequeued || patched {
            presentation.pictureChanged(sequence: patched ? (patches.sequence ?? frame.sequence) : frame.sequence)
            presentationDirty = true
        }
        // No GPU work on a static screen, except after a resize, recovery or
        // visibility change. A failed submission leaves the picture dirty.
        guard presentationDirty || view.drawableSize != lastDrawableSize else { return }
        if let canvas = canvasTexture {
            presentationDirty = !presentTexture(canvas, chroma: nil, srcWidth: canvas.width, srcHeight: canvas.height,
                                                in: view, retain: nil, colorSpace: frame.colorSpace)
        } else {
            presentationDirty = !presentTexture(frame.texture, chroma: frame.chromaTexture,
                                                srcWidth: frame.width, srcHeight: frame.height,
                                                in: view, retain: frame, colorConversion: frame.colorConversion,
                                                colorSpace: frame.colorSpace)
        }
    }

    /// Caller holds frameQueueLock. Release one frame per measured source
    /// interval unless the low latency mode or a pending canvas needs the newest.
    private func dequeueFrame(now: CFTimeInterval, newest: Bool) -> Bool {
        let count = playback.consume(at: now, queued: frameQueue.count, mode: _latencyMode,
                                     newest: newest, first: lastPresentedFrame == nil)
        guard count > 0 else { return false }
        if collectNetworkDetails { presentationSkips += count - 1 }
        lastPresentedFrame = frameQueue[count - 1]
        frameQueue.removeFirst(count)
        return true
    }

    private func applyColorSpaceIfNeeded(_ selection: MetalColorSpaceSelection, on view: MTKView) {
        guard selection != activeColorSpace else { return }
        activeColorSpace = selection
        if let metalLayer = view.layer as? CAMetalLayer {
            metalLayer.colorspace = selection.cgColorSpace
            metalLayer.wantsExtendedDynamicRangeContent = selection.wantsExtendedDynamicRange
        }
        logger.info("🎨 MetalRenderer: Color space → \(selection.colorSpaceName), EDR=\(selection.wantsExtendedDynamicRange)")
    }

    /// Draw a texture to the view's drawable with aspect-ratio letterboxing.
    /// When `chroma` is non-nil the source is NV12 and the YUV->RGB pipeline runs
    /// (luma at index 0, chroma at index 1); otherwise the BGRA pipeline samples
    /// `texture` directly. `retain` is held until the GPU finishes so a recycled
    /// IOSurface can't be overwritten mid-read.
    private func presentTexture(_ texture: MTLTexture, chroma: MTLTexture?, srcWidth: Int, srcHeight: Int,
                                in view: MTKView, retain: DecodedFrame?,
                                colorConversion: VideoColorConversion? = nil,
                                colorSpace: MetalColorSpaceSelection = .srgb) -> Bool {
        applyColorSpaceIfNeeded(colorSpace, on: view)
        let pipeline = chroma != nil ? nv12PipelineState : pipelineState
        guard let pipeline,
              let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor else {
            return false
        }

        if srcWidth != sourceWidth || srcHeight != sourceHeight {
            sourceWidth = srcWidth
            sourceHeight = srcHeight
            lastDrawableSize = .zero
            updateVertexBufferForAspectRatio(viewSize: view.drawableSize)
            logger.info("🖥️ MetalRenderer: Source resolution changed to \(srcWidth)x\(srcHeight)")
        }
        let currentSize = view.drawableSize
        if currentSize != lastDrawableSize || vertices == nil {
            updateVertexBufferForAspectRatio(viewSize: currentSize)
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(), let vertices else {
            reportFailure("Metal could not prepare a display command.")
            return false
        }
        renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        renderPassDescriptor.colorAttachments[0].loadAction = .clear
        guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            reportFailure("Metal could not create a display encoder.")
            return false
        }

        renderEncoder.setRenderPipelineState(pipeline)
        renderEncoder.setVertexBuffer(vertices, offset: 0, index: 0)
        renderEncoder.setVertexBuffer(texCoords, offset: 0, index: 1)
        renderEncoder.setFragmentTexture(texture, index: 0)
        let sourceSize = CGSize(width: srcWidth, height: srcHeight)
        let fittedDest = Self.aspectFitRect(source: sourceSize, in: currentSize).size
        var scaling = MetalScalingUniforms(source: sourceSize, fittedDest: fittedDest)
        if let chroma, var conversion = colorConversion {
            renderEncoder.setFragmentTexture(chroma, index: 1)
            renderEncoder.setFragmentBytes(&conversion, length: MemoryLayout<VideoColorConversion>.stride, index: 0)
            renderEncoder.setFragmentBytes(&scaling, length: MemoryLayout<MetalScalingUniforms>.stride, index: 1)
        } else {
            renderEncoder.setFragmentBytes(&scaling, length: MemoryLayout<MetalScalingUniforms>.stride, index: 0)
        }
        renderEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        renderEncoder.endEncoding()

        observePresentation(commandBuffer, drawable: drawable, retaining: retain)
        commandBuffer.present(drawable)
        commandBuffer.commit()
        return true
    }

    private func observePresentation(_ commandBuffer: MTLCommandBuffer, drawable: MTLDrawable, retaining frame: DecodedFrame?) {
        let ticket = presentation.current
        let receipt = MetalPresentation.Receipt()
        commandBuffer.addCompletedHandler { [weak self] buffer in
            withExtendedLifetime(frame) {}
            let error = buffer.status == .completed ? nil : buffer.error?.localizedDescription ?? "Metal display command failed."
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let error {
                    if ticket == self.presentation.current { self.presentationDirty = true }
                    if self.presentation.isPending(ticket) { self.reportFailure(error) }
                } else {
                    self.receive(.completed, receipt: receipt, ticket: ticket)
                }
            }
        }
        drawable.addPresentedHandler { [weak self] drawable in
            let time = drawable.presentedTime
            DispatchQueue.main.async { [weak self] in
                self?.receive(.presented(at: time), receipt: receipt, ticket: ticket)
            }
        }
    }

    private func receive(_ event: MetalPresentation.Receipt.Event, receipt: MetalPresentation.Receipt,
                         ticket: MetalPresentation.Ticket) {
        // A skipped last drawable on a static screen has no successor to
        // repaint it. Ask the next visible tick to try again.
        if case .presented(let time) = event, time == 0, ticket == presentation.current {
            presentationDirty = true
        }
        if receipt.record(event), presentation.confirm(ticket) {
            lastPresentationTime = receipt.presentedTime
            onFramePresented?()
        }
    }

    /// Wrap an 8-bit NV12 or 10-bit P010/P210 biplanar YCbCr buffer as two Metal
    /// textures: plane 0 luma (`.r8Unorm` or `.r16Unorm`) and plane 1 chroma
    /// (`.rg8Unorm` or `.rg16Unorm`). P010/P210 stores 10-bit samples in the high
    /// bits of 16-bit unsigned integers, mapping directly to [0, 1] in Metal.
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

    /// Wrap a packed BGRA (or RGBA) image buffer as a single Metal texture.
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

    /// Called from the serial decode worker. The display link is the only
    /// writer of the canvas, so an old tile cannot race a full-frame heal.
    func applyTile(x: Int, y: Int, width: Int, height: Int, bgra: Data, sequence: UInt32? = nil) {
        guard x >= 0, y >= 0, width > 0, height > 0, width <= 16_384, height <= 16_384,
              bgra.count == width * height * 4 else { return }
        frameQueueLock.lock()
        defer { frameQueueLock.unlock() }
        guard !pauseReasons.contains(.disconnected), let seed = frameQueue.last ?? lastPresentedFrame,
              x <= seed.width - width, y <= seed.height - height else { return }
        pendingTiles.append(.init(x: x, y: y, width: width, height: height, bgra: bgra), sequence: sequence)
    }

    /// Append the whole optional pass atomically. Incoming ordinary tiles and
    /// full frames always take priority over sharpening an older picture.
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

    /// One command buffer per batch on the same queue as the display pass.
    /// The first batch renders the full decoded picture into the canvas before
    /// patching it. Later batches only copy changed regions.
    private func composeCanvas(seed: DecodedFrame, tiles: [TileCodec.Tile]) -> Bool {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let canvas = canvasTexture ?? makeCanvas(seed: seed, on: commandBuffer),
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
            guard buffer.status != .completed else { return }
            let message = buffer.error?.localizedDescription ?? "Metal failed to update the screen canvas."
            DispatchQueue.main.async { [weak self] in
                guard let self, self.canvasTexture === canvas else { return }
                self.canvasTexture = nil
                self.presentation.invalidateCallbacks()
                // The old full-frame seed predates these changes. A retry
                // showing that seed must not count as a successful repair.
                self.frameQueueLock.lock()
                self.lastPresentedFrame = nil
                if self.frameQueue.isEmpty { self.pendingTiles = PendingCanvasTiles() }
                self.frameQueueLock.unlock()
                self.reportFailure(message)
            }
        }
        commandBuffer.commit()
        return true
    }

    private func makeCanvas(seed: DecodedFrame, on commandBuffer: MTLCommandBuffer) -> MTLTexture? {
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
