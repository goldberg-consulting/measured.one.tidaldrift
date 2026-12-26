import CoreGraphics
import CoreVideo
import Foundation
import Metal
import OSLog
import simd

/// RGB -> full-range 10-bit YCbCr matrix shared with the Metal compute shader.
/// Four-float rows keep Swift and Metal struct layout identical (48 bytes).
struct P210ConversionMatrix: Equatable, Sendable {
    var yRow: SIMD4<Float>
    var cbRow: SIMD4<Float>
    var crRow: SIMD4<Float>

    init(matrix: CFString? = nil) {
        let kr: Float
        let kb: Float
        switch matrix {
        case kCVImageBufferYCbCrMatrix_ITU_R_601_4:
            (kr, kb) = (0.299, 0.114)
        case kCVImageBufferYCbCrMatrix_ITU_R_2020:
            (kr, kb) = (0.2627, 0.0593)
        default:
            (kr, kb) = (0.2126, 0.0722)
        }
        let kg = 1.0 - kr - kb
        let cbScale = 1.0 / (2.0 * (1.0 - kb))
        let crScale = 1.0 / (2.0 * (1.0 - kr))
        yRow = SIMD4(kr, kg, kb, 0)
        cbRow = SIMD4(-kr * cbScale, -kg * cbScale, (1.0 - kb) * cbScale, 0)
        crRow = SIMD4((1.0 - kr) * crScale, -kg * crScale, -kb * crScale, 0)
    }

    /// Reference 10-bit full-range quantization matching the Metal kernel
    /// (`code10` in `0...1023`, packed into upper 10 bits as `code10 << 6`).
    func p210Packed(rgb: SIMD3<Float>) -> (y: UInt16, cb: UInt16, cr: UInt16) {
        let y = min(max(simd_dot(SIMD3(yRow.x, yRow.y, yRow.z), rgb), 0), 1)
        let cb = simd_dot(SIMD3(cbRow.x, cbRow.y, cbRow.z), rgb)
        let cr = simd_dot(SIMD3(crRow.x, crRow.y, crRow.z), rgb)
        let y10 = UInt16(min(max((y * 1023.0).rounded(.toNearestOrEven), 0), 1023))
        let cb10 = UInt16(min(max((cb * 1023.0 + 512.0).rounded(.toNearestOrEven), 0), 1023))
        let cr10 = UInt16(min(max((cr * 1023.0 + 512.0).rounded(.toNearestOrEven), 0), 1023))
        return (y10 << 6, cb10 << 6, cr10 << 6)
    }
}

/// CoreVideo YCbCr color attachments applied to converted P210 pixel buffers.
struct P210ColorAttachments: Equatable, Sendable {
    let primaries: String
    let transferFunction: String
    let ycbcrMatrix: String

    var primariesCF: CFString { primaries as CFString }
    var transferFunctionCF: CFString { transferFunction as CFString }
    var ycbcrMatrixCF: CFString { ycbcrMatrix as CFString }

    static func resolve(
        sourcePrimaries: CFString?,
        sourceTransfer: CFString?,
        sourceMatrix: CFString?,
        sourceColorSpaceName: CFString?,
        fallbackMode: LocalCastConfiguration.ColorSpaceMode
    ) -> P210ColorAttachments {
        let fallback = VideoEncoder.colorProperties(for: fallbackMode)

        let resolvedPrimaries: CFString
        if let sourcePrimaries {
            resolvedPrimaries = sourcePrimaries
        } else if sourceColorSpaceName == CGColorSpace.displayP3 {
            resolvedPrimaries = kCVImageBufferColorPrimaries_P3_D65
        } else if sourceColorSpaceName == CGColorSpace.itur_2020
                    || sourceColorSpaceName == CGColorSpace.itur_2100_PQ {
            resolvedPrimaries = kCVImageBufferColorPrimaries_ITU_R_2020
        } else if sourceColorSpaceName == CGColorSpace.sRGB
                    || sourceColorSpaceName == CGColorSpace.itur_709 {
            resolvedPrimaries = kCVImageBufferColorPrimaries_ITU_R_709_2
        } else {
            resolvedPrimaries = fallback.primaries
        }

        let resolvedTransfer: CFString
        if let sourceTransfer {
            resolvedTransfer = sourceTransfer
        } else if sourceColorSpaceName == CGColorSpace.itur_2100_PQ {
            resolvedTransfer = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        } else {
            resolvedTransfer = fallback.transfer
        }

        let resolvedMatrix: CFString
        if let sourceMatrix {
            resolvedMatrix = sourceMatrix
        } else if resolvedPrimaries == kCVImageBufferColorPrimaries_ITU_R_2020 {
            resolvedMatrix = kCVImageBufferYCbCrMatrix_ITU_R_2020
        } else {
            resolvedMatrix = fallback.matrix
        }

        return P210ColorAttachments(
            primaries: resolvedPrimaries as String,
            transferFunction: resolvedTransfer as String,
            ycbcrMatrix: resolvedMatrix as String
        )
    }

    static func resolve(
        from sourceBuffer: CVPixelBuffer,
        fallbackMode: LocalCastConfiguration.ColorSpaceMode
    ) -> P210ColorAttachments {
        let primaries = CVBufferCopyAttachment(sourceBuffer, kCVImageBufferColorPrimariesKey, nil) as? String
        let transfer = CVBufferCopyAttachment(sourceBuffer, kCVImageBufferTransferFunctionKey, nil) as? String
        let matrix = CVBufferCopyAttachment(sourceBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let colorSpaceName = extractCGColorSpace(from: sourceBuffer)?.name
        return resolve(
            sourcePrimaries: primaries as CFString?,
            sourceTransfer: transfer as CFString?,
            sourceMatrix: matrix as CFString?,
            sourceColorSpaceName: colorSpaceName,
            fallbackMode: fallbackMode
        )
    }

    func apply(to pixelBuffer: CVPixelBuffer) {
        CVBufferRemoveAttachment(pixelBuffer, kCVImageBufferCGColorSpaceKey)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, primariesCF, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, transferFunctionCF, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, ycbcrMatrixCF, .shouldPropagate)
    }

    private static func extractCGColorSpace(from buffer: CVPixelBuffer) -> CGColorSpace? {
        guard let raw = CVBufferCopyAttachment(buffer, kCVImageBufferCGColorSpaceKey, nil),
              CFGetTypeID(raw) == CGColorSpace.typeID else {
            return nil
        }
        return unsafeBitCast(raw, to: CGColorSpace.self)
    }
}

/// Converts 32BGRA pixel buffers to 10-bit 4:2:2 full-range P210 before VideoToolbox encode.
protocol P210PixelBufferConverting: AnyObject {
    func prewarm(width: Int, height: Int)
    func convert(
        _ sourceBuffer: CVPixelBuffer,
        colorSpaceMode: LocalCastConfiguration.ColorSpaceMode
    ) -> CVPixelBuffer?
    func flush()
}

/// GPU compute converter that transforms IOSurface-backed `32BGRA` frames into
/// IOSurface-backed `kCVPixelFormatType_422YpCbCr10BiPlanarFullRange` (P210)
/// frames using a reusable `CVPixelBufferPool` so `VTCompressionSession` avoids
/// expensive internal BGRA -> P210 pixel transfer on the Main42210 hot path.
final class MetalP210Converter: P210PixelBufferConverting {
    private let logger = Logger(subsystem: "com.tidaldrift", category: "MetalP210Converter")
    private let lock = NSLock()

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLComputePipelineState
    private let textureCache: CVMetalTextureCache

    private var pool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0
    private var _poolCreationCount: Int = 0

    var poolCreationCount: Int {
        lock.withLock { _poolCreationCount }
    }

    private static let minimumPoolBufferCount = 4

    private static let readTextureAttributes: CFDictionary = [
        kCVMetalTextureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue)
    ] as CFDictionary

    private static let writeTextureAttributes: CFDictionary = [
        kCVMetalTextureUsage: NSNumber(value: MTLTextureUsage.shaderWrite.rawValue)
    ] as CFDictionary

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct P210ConversionMatrix {
        float4 yRow;
        float4 cbRow;
        float4 crRow;
    };

    kernel void bgraToP210FullRange(
        texture2d<float, access::read>  srcBGRA   [[texture(0)]],
        texture2d<float, access::write> dstLuma   [[texture(1)]],
        texture2d<float, access::write> dstChroma [[texture(2)]],
        constant P210ConversionMatrix&  matrix    [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        const uint chromaWidth = dstChroma.get_width();
        const uint height = dstLuma.get_height();
        if (gid.x >= chromaWidth || gid.y >= height) {
            return;
        }

        const uint lumaWidth = dstLuma.get_width();
        const uint x0 = gid.x * 2u;
        const uint x1 = min(x0 + 1u, lumaWidth - 1u);

        const float3 rgb0 = srcBGRA.read(uint2(x0, gid.y)).rgb;
        const float3 rgb1 = srcBGRA.read(uint2(x1, gid.y)).rgb;

        const float y0 = clamp(dot(matrix.yRow.xyz, rgb0), 0.0f, 1.0f);
        const float y1 = clamp(dot(matrix.yRow.xyz, rgb1), 0.0f, 1.0f);

        const float3 avgRGB = 0.5f * (rgb0 + rgb1);
        const float cb = dot(matrix.cbRow.xyz, avgRGB);
        const float cr = dot(matrix.crRow.xyz, avgRGB);

        constexpr float kInvMaxUnorm16 = 64.0f / 65535.0f;
        const float y0Code = clamp(rint(y0 * 1023.0f), 0.0f, 1023.0f);
        const float y1Code = clamp(rint(y1 * 1023.0f), 0.0f, 1023.0f);
        const float cbCode = clamp(rint(cb * 1023.0f + 512.0f), 0.0f, 1023.0f);
        const float crCode = clamp(rint(cr * 1023.0f + 512.0f), 0.0f, 1023.0f);

        dstLuma.write(float4(y0Code * kInvMaxUnorm16, 0.0f, 0.0f, 0.0f), uint2(x0, gid.y));
        if (x0 + 1u < lumaWidth) {
            dstLuma.write(float4(y1Code * kInvMaxUnorm16, 0.0f, 0.0f, 0.0f), uint2(x0 + 1u, gid.y));
        }
        dstChroma.write(float4(cbCode * kInvMaxUnorm16, crCode * kInvMaxUnorm16, 0.0f, 0.0f), gid);
    }
    """

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let commandQueue = device.makeCommandQueue() else {
            return nil
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let textureCache = cache else {
            return nil
        }
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            guard let function = library.makeFunction(name: "bgraToP210FullRange") else {
                return nil
            }
            self.pipelineState = try device.makeComputePipelineState(function: function)
        } catch {
            logger.error("Failed to compile Metal P210 compute pipeline: \(error.localizedDescription)")
            return nil
        }
        self.device = device
        self.commandQueue = commandQueue
        self.textureCache = textureCache
    }

    func prewarm(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        lock.withLock {
            _ = ensurePoolLocked(width: width, height: height)
        }
    }

    func flush() {
        lock.withLock {
            if let existing = pool {
                CVPixelBufferPoolFlush(existing, .excessBuffers)
            }
            pool = nil
            poolWidth = 0
            poolHeight = 0
            CVMetalTextureCacheFlush(textureCache, 0)
        }
    }

    func convert(
        _ sourceBuffer: CVPixelBuffer,
        colorSpaceMode: LocalCastConfiguration.ColorSpaceMode = .srgb
    ) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(sourceBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetIOSurface(sourceBuffer) != nil else {
            return nil
        }
        let width = CVPixelBufferGetWidth(sourceBuffer)
        let height = CVPixelBufferGetHeight(sourceBuffer)
        guard width > 0, height > 0 else { return nil }

        lock.lock()
        defer { lock.unlock() }

        guard let outputBuffer = allocatePooledBufferLocked(width: width, height: height) else {
            return nil
        }

        let attachments = P210ColorAttachments.resolve(from: sourceBuffer, fallbackMode: colorSpaceMode)
        guard dispatchConversionLocked(
            sourceBuffer: sourceBuffer,
            outputBuffer: outputBuffer,
            width: width,
            height: height,
            ycbcrMatrix: attachments.ycbcrMatrixCF
        ) else {
            return nil
        }

        attachments.apply(to: outputBuffer)
        return outputBuffer
    }

    private func ensurePoolLocked(width: Int, height: Int) -> CVPixelBufferPool? {
        if let existing = pool, poolWidth == width, poolHeight == height {
            return existing
        }
        if let previous = pool {
            CVPixelBufferPoolFlush(previous, .excessBuffers)
        }
        CVMetalTextureCacheFlush(textureCache, 0)

        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: Self.minimumPoolBufferCount
        ]
        let pixelBufferAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]

        var createdPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelBufferAttributes as CFDictionary,
            &createdPool
        )
        guard status == kCVReturnSuccess, let createdPool else {
            logger.error("Failed to create P210 CVPixelBufferPool (\(width)x\(height)): \(status)")
            pool = nil
            poolWidth = 0
            poolHeight = 0
            return nil
        }
        pool = createdPool
        poolWidth = width
        poolHeight = height
        _poolCreationCount += 1
        return createdPool
    }

    private func allocatePooledBufferLocked(width: Int, height: Int) -> CVPixelBuffer? {
        guard let activePool = ensurePoolLocked(width: width, height: height) else { return nil }
        var output: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, activePool, &output)
        guard status == kCVReturnSuccess, let output else {
            logger.error("Failed to vend P210 buffer from pool (\(width)x\(height)): \(status)")
            return nil
        }
        return output
    }

    private struct FrameTextures {
        let srcCV: CVMetalTexture
        let lumaCV: CVMetalTexture
        let chromaCV: CVMetalTexture
        let src: MTLTexture
        let luma: MTLTexture
        let chroma: MTLTexture
    }

    private func makeTexturesLocked(
        sourceBuffer: CVPixelBuffer,
        outputBuffer: CVPixelBuffer,
        width: Int,
        height: Int
    ) -> FrameTextures? {
        let lumaWidth = CVPixelBufferGetWidthOfPlane(outputBuffer, 0)
        let lumaHeight = CVPixelBufferGetHeightOfPlane(outputBuffer, 0)
        let chromaWidth = CVPixelBufferGetWidthOfPlane(outputBuffer, 1)
        let chromaHeight = CVPixelBufferGetHeightOfPlane(outputBuffer, 1)
        guard lumaWidth == width, lumaHeight == height, chromaWidth > 0, chromaHeight == height else {
            return nil
        }

        var srcCV: CVMetalTexture?
        var lumaCV: CVMetalTexture?
        var chromaCV: CVMetalTexture?
        let srcStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, sourceBuffer, Self.readTextureAttributes,
            .bgra8Unorm, width, height, 0, &srcCV
        )
        let lumaStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, outputBuffer, Self.writeTextureAttributes,
            .r16Unorm, lumaWidth, lumaHeight, 0, &lumaCV
        )
        let chromaStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, outputBuffer, Self.writeTextureAttributes,
            .rg16Unorm, chromaWidth, chromaHeight, 1, &chromaCV
        )
        guard srcStatus == kCVReturnSuccess, lumaStatus == kCVReturnSuccess, chromaStatus == kCVReturnSuccess,
              let srcCV, let lumaCV, let chromaCV,
              let src = CVMetalTextureGetTexture(srcCV),
              let luma = CVMetalTextureGetTexture(lumaCV),
              let chroma = CVMetalTextureGetTexture(chromaCV) else {
            return nil
        }
        return FrameTextures(srcCV: srcCV, lumaCV: lumaCV, chromaCV: chromaCV, src: src, luma: luma, chroma: chroma)
    }

    private func dispatchConversionLocked(
        sourceBuffer: CVPixelBuffer,
        outputBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        ycbcrMatrix: CFString
    ) -> Bool {
        guard let textures = makeTexturesLocked(
            sourceBuffer: sourceBuffer, outputBuffer: outputBuffer, width: width, height: height
        ),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return false
        }

        return withExtendedLifetime(textures) {
            var matrix = P210ConversionMatrix(matrix: ycbcrMatrix)
            let maxThreads = max(1, pipelineState.maxTotalThreadsPerThreadgroup)
            let tgWidth = min(16, maxThreads)
            let tgHeight = max(1, min(16, maxThreads / tgWidth))
            let threadsPerThreadgroup = MTLSize(width: tgWidth, height: tgHeight, depth: 1)
            let threadgroupsPerGrid = MTLSize(
                width: (textures.chroma.width + tgWidth - 1) / tgWidth,
                height: (height + tgHeight - 1) / tgHeight,
                depth: 1
            )

            encoder.setComputePipelineState(pipelineState)
            encoder.setTexture(textures.src, index: 0)
            encoder.setTexture(textures.luma, index: 1)
            encoder.setTexture(textures.chroma, index: 2)
            encoder.setBytes(&matrix, length: MemoryLayout<P210ConversionMatrix>.stride, index: 0)
            encoder.dispatchThreadgroups(threadgroupsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
            encoder.endEncoding()

            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            CVMetalTextureCacheFlush(textureCache, 0)
            return commandBuffer.status == .completed
        }
    }
}
