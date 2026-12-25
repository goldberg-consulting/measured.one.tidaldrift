import CoreGraphics
import CoreVideo
import simd

/// YCbCr conversion rows shared by the Metal fragment shader and color tests.
/// Four-float rows avoid Swift/Metal float3 alignment differences.
struct VideoColorConversion {
    var red: SIMD4<Float>
    var green: SIMD4<Float>
    var blue: SIMD4<Float>

    static func isVideoRange(_ pixelFormat: OSType) -> Bool {
        pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    }

    static func is10BitBiPlanar(_ pixelFormat: OSType) -> Bool {
        pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
            || pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    }

    static func isBiPlanarYCbCr(_ pixelFormat: OSType) -> Bool {
        pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || is10BitBiPlanar(pixelFormat)
    }

    init(pixelFormat: OSType, matrix: CFString? = nil) {
        let kr: Float
        let kb: Float
        switch matrix {
        case kCVImageBufferYCbCrMatrix_ITU_R_601_4: (kr, kb) = (0.299, 0.114)
        case kCVImageBufferYCbCrMatrix_ITU_R_2020: (kr, kb) = (0.2627, 0.0593)
        default: (kr, kb) = (0.2126, 0.0722)
        }
        let videoRange = Self.isVideoRange(pixelFormat)
        let is10Bit = Self.is10BitBiPlanar(pixelFormat)
        let yScale: Float
        let chromaScale: Float
        let yOffset: Float
        let chromaOffset: Float
        if is10Bit {
            // CoreVideo P010/P210 packs 10-bit values in the upper 10 bits of
            // 16-bit unsigned integers (sample << 6), sampled via r16Unorm/rg16Unorm.
            let maxUnorm: Float = 65_535.0
            chromaOffset = Float(512 << 6) / maxUnorm
            if videoRange {
                yOffset = Float(64 << 6) / maxUnorm
                yScale = maxUnorm / Float((940 - 64) << 6)
                chromaScale = maxUnorm / Float((960 - 64) << 6)
            } else {
                yOffset = 0
                yScale = maxUnorm / Float(1023 << 6)
                chromaScale = maxUnorm / Float(1023 << 6)
            }
        } else {
            yScale = videoRange ? 255.0 / 219.0 : 1
            chromaScale = videoRange ? 255.0 / 224.0 : 1
            yOffset = videoRange ? 16.0 / 255.0 : 0
            chromaOffset = 128.0 / 255.0
        }
        let kg = 1 - kr - kb
        func row(cb: Float, cr: Float) -> SIMD4<Float> {
            SIMD4(yScale, cb * chromaScale, cr * chromaScale,
                -yScale * yOffset - (cb + cr) * chromaScale * chromaOffset)
        }
        red = row(cb: 0, cr: 2 * (1 - kr))
        green = row(cb: -2 * kb * (1 - kb) / kg, cr: -2 * kr * (1 - kr) / kg)
        blue = row(cb: 2 * (1 - kb), cr: 0)
    }

    init(imageBuffer: CVImageBuffer) {
        let matrix = CVBufferCopyAttachment(imageBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        self.init(pixelFormat: CVPixelBufferGetPixelFormatType(imageBuffer), matrix: matrix as CFString?)
    }

    func rgb(y: Float, cb: Float, cr: Float) -> SIMD3<Float> {
        let sample = SIMD4(y, cb, cr, 1)
        return SIMD3(simd_dot(red, sample), simd_dot(green, sample), simd_dot(blue, sample))
    }
}

/// Target `CAMetalLayer` color space and EDR flag derived from a decoded
/// `CVImageBuffer`'s color primaries and transfer function attachments.
struct MetalColorSpaceSelection: Equatable, Sendable {
    let colorSpaceName: String
    let wantsExtendedDynamicRange: Bool

    static let srgb = MetalColorSpaceSelection(
        colorSpaceName: CGColorSpace.sRGB as String,
        wantsExtendedDynamicRange: false
    )
    static let displayP3 = MetalColorSpaceSelection(
        colorSpaceName: CGColorSpace.displayP3 as String,
        wantsExtendedDynamicRange: false
    )
    static let hdr10PQ = MetalColorSpaceSelection(
        colorSpaceName: CGColorSpace.itur_2100_PQ as String,
        wantsExtendedDynamicRange: true
    )

    var cgColorSpace: CGColorSpace? {
        CGColorSpace(name: colorSpaceName as CFString)
    }

    static func resolve(primaries: CFString?, transferFunction: CFString?) -> MetalColorSpaceSelection {
        if transferFunction == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ {
            return .hdr10PQ
        }
        if primaries == kCVImageBufferColorPrimaries_P3_D65 {
            return .displayP3
        }
        return .srgb
    }

    static func resolve(imageBuffer: CVImageBuffer) -> MetalColorSpaceSelection {
        let primaries = CVBufferCopyAttachment(imageBuffer, kCVImageBufferColorPrimariesKey, nil) as? String
        let transfer = CVBufferCopyAttachment(imageBuffer, kCVImageBufferTransferFunctionKey, nil) as? String
        return resolve(primaries: primaries as CFString?, transferFunction: transfer as CFString?)
    }
}
