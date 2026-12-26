import CoreGraphics
import CoreMedia
import CoreVideo
import IOSurface
import Metal
import VideoToolbox
import XCTest
import simd
@testable import TidalDrift

final class MetalP210PipelineTests: XCTestCase {

    // MARK: - Default configuration & matrix math

    func test_defaultColorModeRemainsChroma42210BitAndUsesMetalP210Preconversion() {
        XCTAssertEqual(LocalCastConfiguration().colorMode, .chroma42210Bit)
        XCTAssertTrue(VideoColorProfile.hevc10Bit422.usesMetalP210Preconversion)
        XCTAssertFalse(VideoColorProfile.hevc10Bit420.usesMetalP210Preconversion)
        XCTAssertFalse(VideoColorProfile.sdr8Bit420.usesMetalP210Preconversion)
    }

    func test_p210ConversionMatrix_layoutAndRoundTripAcrossColorMatrices() {
        XCTAssertEqual(MemoryLayout<P210ConversionMatrix>.stride, 48)

        let matrices: [CFString] = [
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            kCVImageBufferYCbCrMatrix_ITU_R_601_4,
            kCVImageBufferYCbCrMatrix_ITU_R_2020
        ]
        let samples: [SIMD3<Float>] = [
            SIMD3(0.0, 0.0, 0.0),
            SIMD3(1.0, 1.0, 1.0),
            SIMD3(0.5, 0.5, 0.5),
            SIMD3(1.0, 0.0, 0.0),
            SIMD3(0.0, 1.0, 0.0),
            SIMD3(0.0, 0.0, 1.0),
            SIMD3(1.0, 1.0, 0.0),
            SIMD3(0.0, 1.0, 1.0),
            SIMD3(1.0, 0.0, 1.0),
            SIMD3(0.25, 0.60, 0.85)
        ]

        let maxUnorm: Float = 65_535.0
        for matrix in matrices {
            let forward = P210ConversionMatrix(matrix: matrix)
            let inverse = VideoColorConversion(
                pixelFormat: kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                matrix: matrix
            )
            for rgb in samples {
                let packed = forward.p210Packed(rgb: rgb)
                XCTAssertEqual(packed.y & 0x3F, 0, "Lower 6 bits of P210 luma must be zero")
                XCTAssertEqual(packed.cb & 0x3F, 0, "Lower 6 bits of P210 Cb must be zero")
                XCTAssertEqual(packed.cr & 0x3F, 0, "Lower 6 bits of P210 Cr must be zero")

                if rgb.x == rgb.y && rgb.y == rgb.z {
                    XCTAssertEqual(packed.cb, UInt16(512 << 6), "Neutral grays must have exact midpoint Cb")
                    XCTAssertEqual(packed.cr, UInt16(512 << 6), "Neutral grays must have exact midpoint Cr")
                }

                let decoded = inverse.rgb(
                    y: Float(packed.y) / maxUnorm,
                    cb: Float(packed.cb) / maxUnorm,
                    cr: Float(packed.cr) / maxUnorm
                )
                for channel in 0..<3 {
                    XCTAssertEqual(decoded[channel], rgb[channel], accuracy: 0.004)
                }
            }
        }
    }

    // MARK: - Color attachment resolution

    func test_p210ColorAttachments_preservesSRGBRec709DisplayP3AndCGColorSpaceFallbacks() throws {
        // Explicit sRGB transfer + Rec.709 primaries preserved verbatim.
        let explicitSRGB = P210ColorAttachments.resolve(
            sourcePrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            sourceTransfer: kCVImageBufferTransferFunction_sRGB,
            sourceMatrix: nil,
            sourceColorSpaceName: CGColorSpace.sRGB,
            fallbackMode: .srgb
        )
        XCTAssertEqual(explicitSRGB.primaries, kCVImageBufferColorPrimaries_ITU_R_709_2 as String)
        XCTAssertEqual(explicitSRGB.transferFunction, kCVImageBufferTransferFunction_sRGB as String)
        XCTAssertEqual(explicitSRGB.ycbcrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)

        // Explicit Display P3 attachments preserved accurately.
        let explicitP3 = P210ColorAttachments.resolve(
            sourcePrimaries: kCVImageBufferColorPrimaries_P3_D65,
            sourceTransfer: kCVImageBufferTransferFunction_ITU_R_709_2,
            sourceMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            sourceColorSpaceName: nil,
            fallbackMode: .srgb
        )
        XCTAssertEqual(explicitP3.primaries, kCVImageBufferColorPrimaries_P3_D65 as String)
        XCTAssertEqual(explicitP3.transferFunction, kCVImageBufferTransferFunction_ITU_R_709_2 as String)
        XCTAssertEqual(explicitP3.ycbcrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)

        // CGColorSpace-only Display P3 BGRA buffer infers P3_D65 + Rec.709 matrix.
        let bgraP3 = try makeBGRAPixelBuffer(width: 16, height: 16, ioSurface: true)
        if let p3Space = CGColorSpace(name: CGColorSpace.displayP3) {
            CVBufferSetAttachment(bgraP3, kCVImageBufferCGColorSpaceKey, p3Space, .shouldPropagate)
        }
        let inferredP3 = P210ColorAttachments.resolve(from: bgraP3, fallbackMode: .srgb)
        XCTAssertEqual(inferredP3.primaries, kCVImageBufferColorPrimaries_P3_D65 as String)
        XCTAssertEqual(inferredP3.transferFunction, kCVImageBufferTransferFunction_ITU_R_709_2 as String)
        XCTAssertEqual(inferredP3.ycbcrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)

        // Unattached buffer falls back to the configured ColorSpaceMode.
        let unattached = try makeBGRAPixelBuffer(width: 16, height: 16, ioSurface: true)
        let fallbackP3 = P210ColorAttachments.resolve(from: unattached, fallbackMode: .displayP3)
        XCTAssertEqual(fallbackP3.primaries, kCVImageBufferColorPrimaries_P3_D65 as String)
        XCTAssertEqual(fallbackP3.transferFunction, kCVImageBufferTransferFunction_ITU_R_709_2 as String)
        XCTAssertEqual(fallbackP3.ycbcrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String)

        // BT.2020 / PQ color space resolves BT.2020 primaries, PQ transfer, and BT.2020 matrix.
        let inferredHDR = P210ColorAttachments.resolve(
            sourcePrimaries: nil,
            sourceTransfer: nil,
            sourceMatrix: nil,
            sourceColorSpaceName: CGColorSpace.itur_2100_PQ,
            fallbackMode: .srgb
        )
        XCTAssertEqual(inferredHDR.primaries, kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        XCTAssertEqual(inferredHDR.transferFunction, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        XCTAssertEqual(inferredHDR.ycbcrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
    }

    // MARK: - Live Metal P210 GPU conversion, attachments, & pool reuse

    func test_metalP210Converter_initWithNilDeviceReturnsNil() {
        XCTAssertNil(MetalP210Converter(device: nil))
    }

    func test_metalP210Converter_convertsBGRAToAccurateP210WithIOSurfaceAndOddWidth() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in this test environment.")
        }
        let converter = try XCTUnwrap(MetalP210Converter(device: device))

        let width = 64
        let height = 16
        let src = try makeBGRAPixelBuffer(width: width, height: height, ioSurface: true)

        // Row 0: pure black, Row 1: pure white, Row 2: mid-gray,
        // Row 3: pure red, Row 4: pure green, Row 5: pure blue,
        // Row 6: alternating even=red / odd=blue (verifies 4:2:2 distinct luma + averaged chroma).
        fillBGRAPixelBuffer(src) { x, y in
            switch y {
            case 0: return (0, 0, 0, 255)
            case 1: return (255, 255, 255, 255)
            case 2: return (128, 128, 128, 255)
            case 3: return (0, 0, 255, 255)       // BGRA -> R=255
            case 4: return (0, 255, 0, 255)       // BGRA -> G=255
            case 5: return (255, 0, 0, 255)       // BGRA -> B=255
            case 6: return (x % 2 == 0) ? (0, 0, 255, 255) : (255, 0, 0, 255)
            default: return (204, 153, 64, 255)   // BGRA -> R=64, G=153, B=204
            }
        }

        let dst = try XCTUnwrap(converter.convert(src, colorSpaceMode: .srgb))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(dst), kCVPixelFormatType_422YpCbCr10BiPlanarFullRange)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(dst), "Output P210 buffer must be IOSurface-backed")
        XCTAssertEqual(CVPixelBufferGetWidthOfPlane(dst, 0), width)
        XCTAssertEqual(CVPixelBufferGetHeightOfPlane(dst, 0), height)
        XCTAssertEqual(CVPixelBufferGetWidthOfPlane(dst, 1), width / 2)
        XCTAssertEqual(CVPixelBufferGetHeightOfPlane(dst, 1), height)

        let refMatrix = P210ConversionMatrix(matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let inverse = VideoColorConversion(imageBuffer: dst)
        let maxUnorm: Float = 65_535.0

        CVPixelBufferLockBaseAddress(dst, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dst, .readOnly) }
        let lumaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(dst, 0))
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
        let chromaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(dst, 1))
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)

        func readLuma(_ x: Int, _ y: Int) -> UInt16 {
            lumaBase.advanced(by: y * lumaStride).assumingMemoryBound(to: UInt16.self)[x]
        }
        func readChroma(_ cx: Int, _ y: Int) -> (cb: UInt16, cr: UInt16) {
            let row = chromaBase.advanced(by: y * chromaStride).assumingMemoryBound(to: UInt16.self)
            return (row[cx * 2], row[cx * 2 + 1])
        }

        let solidCases: [(row: Int, rgb: SIMD3<Float>)] = [
            (0, SIMD3(0, 0, 0)),
            (1, SIMD3(1, 1, 1)),
            (2, SIMD3(128.0 / 255.0, 128.0 / 255.0, 128.0 / 255.0)),
            (3, SIMD3(1, 0, 0)),
            (4, SIMD3(0, 1, 0)),
            (5, SIMD3(0, 0, 1)),
            (7, SIMD3(64.0 / 255.0, 153.0 / 255.0, 204.0 / 255.0))
        ]
        for testCase in solidCases {
            let expected = refMatrix.p210Packed(rgb: testCase.rgb)
            let actualY = readLuma(4, testCase.row)
            let (actualCb, actualCr) = readChroma(2, testCase.row)
            XCTAssertEqual(actualY & 0x3F, 0)
            XCTAssertEqual(actualCb & 0x3F, 0)
            XCTAssertEqual(actualCr & 0x3F, 0)
            XCTAssertLessThanOrEqual(abs(Int(actualY) - Int(expected.y)), 64)
            XCTAssertLessThanOrEqual(abs(Int(actualCb) - Int(expected.cb)), 64)
            XCTAssertLessThanOrEqual(abs(Int(actualCr) - Int(expected.cr)), 64)

            let decoded = inverse.rgb(
                y: Float(actualY) / maxUnorm,
                cb: Float(actualCb) / maxUnorm,
                cr: Float(actualCr) / maxUnorm
            )
            for ch in 0..<3 {
                XCTAssertEqual(decoded[ch], testCase.rgb[ch], accuracy: 0.008)
            }
        }

        // Row 6: even=red, odd=blue -> distinct per-pixel luma and averaged magenta chroma.
        let redY = readLuma(0, 6)
        let blueY = readLuma(1, 6)
        let (pairCb, pairCr) = readChroma(0, 6)
        let expectedRed = refMatrix.p210Packed(rgb: SIMD3(1, 0, 0))
        let expectedBlue = refMatrix.p210Packed(rgb: SIMD3(0, 0, 1))
        let expectedAvg = refMatrix.p210Packed(rgb: SIMD3(0.5, 0, 0.5))
        XCTAssertLessThanOrEqual(abs(Int(redY) - Int(expectedRed.y)), 64)
        XCTAssertLessThanOrEqual(abs(Int(blueY) - Int(expectedBlue.y)), 64)
        XCTAssertNotEqual(redY, blueY)
        XCTAssertLessThanOrEqual(abs(Int(pairCb) - Int(expectedAvg.cb)), 64)
        XCTAssertLessThanOrEqual(abs(Int(pairCr) - Int(expectedAvg.cr)), 64)

        // Odd width (65x16) converts safely without out-of-bounds writes.
        let oddSrc = try makeBGRAPixelBuffer(width: 65, height: 16, ioSurface: true)
        fillBGRAPixelBuffer(oddSrc) { _, _ in (255, 255, 255, 255) }
        let oddDst = try XCTUnwrap(converter.convert(oddSrc, colorSpaceMode: .srgb))
        XCTAssertEqual(CVPixelBufferGetWidthOfPlane(oddDst, 0), 65)
        XCTAssertEqual(CVPixelBufferGetWidthOfPlane(oddDst, 1), 33)
    }

    func test_metalP210Converter_preservesColorAttachmentsAndReusesPoolAcrossFrames() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in this test environment.")
        }
        let converter = try XCTUnwrap(MetalP210Converter(device: device))

        converter.prewarm(width: 64, height: 32)
        XCTAssertEqual(converter.poolCreationCount, 1)

        // Display P3 source buffer preserves P3_D65 primaries + Rec.709 matrix and strips RGB CGColorSpace.
        let p3Src = try makeBGRAPixelBuffer(width: 64, height: 32, ioSurface: true)
        if let p3Space = CGColorSpace(name: CGColorSpace.displayP3) {
            CVBufferSetAttachment(p3Src, kCVImageBufferCGColorSpaceKey, p3Space, .shouldPropagate)
        }
        CVBufferSetAttachment(p3Src, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
        CVBufferSetAttachment(p3Src, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)

        let p3Out = try XCTUnwrap(converter.convert(p3Src, colorSpaceMode: .displayP3))
        XCTAssertEqual(converter.poolCreationCount, 1)
        XCTAssertEqual(
            CVBufferCopyAttachment(p3Out, kCVImageBufferColorPrimariesKey, nil) as? String,
            kCVImageBufferColorPrimaries_P3_D65 as String
        )
        XCTAssertEqual(
            CVBufferCopyAttachment(p3Out, kCVImageBufferTransferFunctionKey, nil) as? String,
            kCVImageBufferTransferFunction_ITU_R_709_2 as String
        )
        XCTAssertEqual(
            CVBufferCopyAttachment(p3Out, kCVImageBufferYCbCrMatrixKey, nil) as? String,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
        )
        XCTAssertNil(CVBufferCopyAttachment(p3Out, kCVImageBufferCGColorSpaceKey, nil))
        XCTAssertEqual(MetalColorSpaceSelection.resolve(imageBuffer: p3Out), .displayP3)

        // Repeated conversions at the same dimensions reuse the same pool and overwrite attachments cleanly.
        let srgbSrc = try makeBGRAPixelBuffer(width: 64, height: 32, ioSurface: true)
        CVBufferSetAttachment(srgbSrc, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(srgbSrc, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)

        var seenSurfaceIDs = Set<IOSurfaceID>()
        for _ in 0..<8 {
            autoreleasepool {
                if let out = converter.convert(srgbSrc, colorSpaceMode: .srgb) {
                    XCTAssertEqual(
                        CVBufferCopyAttachment(out, kCVImageBufferColorPrimariesKey, nil) as? String,
                        kCVImageBufferColorPrimaries_ITU_R_709_2 as String
                    )
                    XCTAssertEqual(
                        CVBufferCopyAttachment(out, kCVImageBufferTransferFunctionKey, nil) as? String,
                        kCVImageBufferTransferFunction_sRGB as String
                    )
                    XCTAssertEqual(
                        CVBufferCopyAttachment(out, kCVImageBufferYCbCrMatrixKey, nil) as? String,
                        kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
                    )
                    if let surface = CVPixelBufferGetIOSurface(out)?.takeUnretainedValue() {
                        seenSurfaceIDs.insert(IOSurfaceGetID(surface))
                    }
                } else {
                    XCTFail("Expected pooled P210 conversion to succeed")
                }
            }
        }
        XCTAssertEqual(converter.poolCreationCount, 1, "Same-dimension frames must reuse existing CVPixelBufferPool")
        XCTAssertLessThan(seenSurfaceIDs.count, 8, "Pool must recycle IOSurface backing across released frames")

        // Changing dimensions recreates the pool once and reuses it thereafter.
        let resizedSrc = try makeBGRAPixelBuffer(width: 128, height: 64, ioSurface: true)
        _ = try XCTUnwrap(converter.convert(resizedSrc, colorSpaceMode: .srgb))
        XCTAssertEqual(converter.poolCreationCount, 2)
        _ = try XCTUnwrap(converter.convert(resizedSrc, colorSpaceMode: .srgb))
        XCTAssertEqual(converter.poolCreationCount, 2)

        // Unsupported formats or non-IOSurface buffers cleanly return nil so caller can fall back.
        let nv12 = try makeNV12PixelBuffer(width: 64, height: 32)
        XCTAssertNil(converter.convert(nv12, colorSpaceMode: .srgb))
        let cpuOnlyBGRA = try makeBGRAPixelBuffer(width: 64, height: 32, ioSurface: false)
        XCTAssertNil(converter.convert(cpuOnlyBGRA, colorSpaceMode: .srgb))

        converter.flush()
        _ = try XCTUnwrap(converter.convert(resizedSrc, colorSpaceMode: .srgb))
        XCTAssertEqual(converter.poolCreationCount, 3)
    }

    // MARK: - VideoEncoder Main42210 policy, GPU pre-conversion, & fallback

    func test_videoEncoder_main42210SpeedPriorityAndBurstHeadroomPolicies() {
        // Main42210 must prioritize encoding speed even though lowLatency == false.
        XCTAssertTrue(VideoEncoder.shouldPrioritizeEncodingSpeed(
            codec: .hevc, colorProfile: .hevc10Bit422, lowLatency: false
        ))
        XCTAssertTrue(VideoEncoder.shouldPrioritizeEncodingSpeed(
            codec: .hevc, colorProfile: .hevc10Bit420, lowLatency: true
        ))
        XCTAssertTrue(VideoEncoder.shouldPrioritizeEncodingSpeed(
            codec: .h264, colorProfile: .sdr8Bit420, lowLatency: true
        ))
        XCTAssertFalse(VideoEncoder.shouldPrioritizeEncodingSpeed(
            codec: .h264, colorProfile: .sdr8Bit420, lowLatency: false
        ))

        // Main42210 on Fast LAN omits DataRateLimits so 5K bursts are not frame-dropped.
        XCTAssertFalse(VideoEncoder.shouldApplyDataRateLimits(
            lowLatency: false, fastLAN: true, colorProfile: .hevc10Bit422
        ))
        // Main42210 on Resilient keeps DataRateLimits with generous 0.5s / 2.5x headroom.
        XCTAssertTrue(VideoEncoder.shouldApplyDataRateLimits(
            lowLatency: false, fastLAN: false, colorProfile: .hevc10Bit422
        ))
        // Non-422 profiles keep existing behavior.
        XCTAssertFalse(VideoEncoder.shouldApplyDataRateLimits(
            lowLatency: true, fastLAN: true, colorProfile: .hevc10Bit420
        ))
        XCTAssertTrue(VideoEncoder.shouldApplyDataRateLimits(
            lowLatency: false, fastLAN: true, colorProfile: .sdr8Bit420
        ))

        let main422Resilient = VideoEncoder.dataRateLimitPair(
            bitrateMbps: 100, colorProfile: .hevc10Bit422, keyframeCeilingBytes: nil
        )
        XCTAssertEqual(main422Resilient.windowSeconds, 0.5, accuracy: 0.0001)
        XCTAssertEqual(main422Resilient.bytes, 15_625_000)

        let sdrResilient = VideoEncoder.dataRateLimitPair(
            bitrateMbps: 100, colorProfile: .sdr8Bit420, keyframeCeilingBytes: nil
        )
        XCTAssertEqual(sdrResilient.windowSeconds, 0.1, accuracy: 0.0001)
        XCTAssertEqual(sdrResilient.bytes, 1_875_000)

        let ceilingOverride = VideoEncoder.dataRateLimitPair(
            bitrateMbps: 100, colorProfile: .sdr8Bit420, keyframeCeilingBytes: 4_000_000
        )
        XCTAssertEqual(ceilingOverride.bytes, 4_000_000)
        XCTAssertEqual(ceilingOverride.windowSeconds, 0.1, accuracy: 0.0001)
    }

    func test_videoEncoder_main42210UsesMetalP210PreconversionAndAppliesSpeedAndFastLANPolicies() throws {
        let caps = VideoColorCapabilities.current
        guard caps.encodeMain42210 else {
            throw XCTSkip("HEVC Main42210 hardware encoder unavailable in this test environment.")
        }
        guard let device = MTLCreateSystemDefaultDevice(),
              let realConverter = MetalP210Converter(device: device) else {
            throw XCTSkip("Metal device unavailable in this test environment.")
        }

        let spy = SpyP210Converter(wrapping: realConverter)
        let encoder = VideoEncoder(p210ConverterFactory: { spy })
        let collector = PacketCollector()
        encoder.delegate = collector
        defer { encoder.invalidate() }

        encoder.setFastLAN(keyframeCeilingBytes: 4_800_000)
        XCTAssertTrue(encoder.setup(
            width: 320, height: 240, codec: .hevc,
            bitrateMbps: 100, fps: 60, quality: 0.92,
            allowDimensionFallback: false,
            colorProfile: .hevc10Bit422,
            colorSpaceMode: .displayP3
        ))
        XCTAssertFalse(encoder.isUsingLowLatencyRateControl)
        XCTAssertFalse(encoder.hasActiveDataRateLimits, "Fast LAN Main42210 must omit DataRateLimits")
        if #available(macOS 14.0, *) {
            XCTAssertTrue(encoder.isPrioritizingEncodingSpeed, "Main42210 must enable PrioritizeEncodingSpeedOverQuality")
        }
        XCTAssertEqual(spy.prewarmedSizes.count, 1)
        XCTAssertEqual(spy.prewarmedSizes.first?.width, 320)
        XCTAssertEqual(spy.prewarmedSizes.first?.height, 240)

        // Encode 2 BGRA frames -> both must route through GPU P210 conversion.
        for frame in 0..<2 {
            let bgra = try makeBGRAPixelBuffer(width: 320, height: 240, ioSurface: true)
            let sample = try makeSampleBuffer(from: bgra, ptsValue: Int64(frame))
            encoder.encode(sample) { message in XCTFail("Unexpected encode error: \(message)") }
        }
        XCTAssertTrue(encoder.flushPendingFrames())
        XCTAssertEqual(encoder.p210ConvertedFrameCount, 2)
        XCTAssertEqual(encoder.p210FallbackFrameCount, 0)
        XCTAssertEqual(spy.convertedCount, 2)
        XCTAssertGreaterThanOrEqual(collector.packets.count, 2)

        // Switching to Resilient re-enables DataRateLimits; switching back to Fast LAN clears them.
        encoder.setFastLAN(keyframeCeilingBytes: nil)
        XCTAssertTrue(encoder.hasActiveDataRateLimits)
        encoder.setFastLAN(keyframeCeilingBytes: 4_800_000)
        XCTAssertFalse(encoder.hasActiveDataRateLimits)

        encoder.invalidate()
        XCTAssertGreaterThanOrEqual(spy.flushCount, 1)
    }

    func test_videoEncoder_main42210FallsBackCleanlyToDirectBGRAWhenMetalUnavailableOrConversionFails() throws {
        guard VideoColorCapabilities.current.encodeMain42210 else {
            throw XCTSkip("HEVC Main42210 hardware encoder unavailable in this test environment.")
        }

        // Case 1: Metal converter unavailable (factory returns nil).
        let noMetalEncoder = VideoEncoder(p210ConverterFactory: { nil })
        let noMetalCollector = PacketCollector()
        noMetalEncoder.delegate = noMetalCollector
        defer { noMetalEncoder.invalidate() }

        XCTAssertTrue(noMetalEncoder.setup(
            width: 320, height: 240, codec: .hevc,
            bitrateMbps: 20, fps: 60, quality: 0.9,
            allowDimensionFallback: false,
            colorProfile: .hevc10Bit422
        ))
        let bgra1 = try makeBGRAPixelBuffer(width: 320, height: 240, ioSurface: true)
        noMetalEncoder.encode(try makeSampleBuffer(from: bgra1, ptsValue: 0)) { message in
            XCTFail("Direct BGRA fallback failed: \(message)")
        }
        XCTAssertTrue(noMetalEncoder.flushPendingFrames())
        XCTAssertEqual(noMetalEncoder.p210ConvertedFrameCount, 0)
        XCTAssertEqual(noMetalEncoder.p210FallbackFrameCount, 1)
        XCTAssertEqual(noMetalCollector.packets.count, 1)

        // Case 2: Converter exists but returns nil for a frame (transient failure).
        let failingConverter = FailingP210Converter()
        let fallbackEncoder = VideoEncoder(p210ConverterFactory: { failingConverter })
        let fallbackCollector = PacketCollector()
        fallbackEncoder.delegate = fallbackCollector
        defer { fallbackEncoder.invalidate() }

        XCTAssertTrue(fallbackEncoder.setup(
            width: 320, height: 240, codec: .hevc,
            bitrateMbps: 20, fps: 60, quality: 0.9,
            allowDimensionFallback: false,
            colorProfile: .hevc10Bit422
        ))
        let bgra2 = try makeBGRAPixelBuffer(width: 320, height: 240, ioSurface: true)
        fallbackEncoder.encode(try makeSampleBuffer(from: bgra2, ptsValue: 0)) { message in
            XCTFail("Per-frame direct BGRA fallback failed: \(message)")
        }
        XCTAssertTrue(fallbackEncoder.flushPendingFrames())
        XCTAssertEqual(failingConverter.convertAttempts, 1)
        XCTAssertEqual(fallbackEncoder.p210ConvertedFrameCount, 0)
        XCTAssertEqual(fallbackEncoder.p210FallbackFrameCount, 1)
        XCTAssertEqual(fallbackCollector.packets.count, 1)
    }

    // MARK: - Helpers

    private final class PacketCollector: VideoEncoderDelegate {
        var packets: [(data: Data, isKeyFrame: Bool)] = []
        func videoEncoder(_ encoder: VideoEncoder, didOutput packet: Data, isKeyFrame: Bool, timestamp: CMTime) {
            packets.append((packet, isKeyFrame))
        }
    }

    private final class SpyP210Converter: P210PixelBufferConverting {
        private let wrapped: MetalP210Converter
        var prewarmedSizes: [(width: Int, height: Int)] = []
        var convertedCount = 0
        var flushCount = 0

        init(wrapping converter: MetalP210Converter) {
            self.wrapped = converter
        }

        func prewarm(width: Int, height: Int) {
            prewarmedSizes.append((width, height))
            wrapped.prewarm(width: width, height: height)
        }

        func convert(
            _ sourceBuffer: CVPixelBuffer,
            colorSpaceMode: LocalCastConfiguration.ColorSpaceMode
        ) -> CVPixelBuffer? {
            let result = wrapped.convert(sourceBuffer, colorSpaceMode: colorSpaceMode)
            if result != nil { convertedCount += 1 }
            return result
        }

        func flush() {
            flushCount += 1
            wrapped.flush()
        }
    }

    private final class FailingP210Converter: P210PixelBufferConverting {
        var convertAttempts = 0
        func prewarm(width: Int, height: Int) {}
        func convert(
            _ sourceBuffer: CVPixelBuffer,
            colorSpaceMode: LocalCastConfiguration.ColorSpaceMode
        ) -> CVPixelBuffer? {
            convertAttempts += 1
            return nil
        }
        func flush() {}
    }

    private func makeBGRAPixelBuffer(width: Int, height: Int, ioSurface: Bool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any]? = ioSurface
            ? [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            : nil
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                attributes as CFDictionary?, &buffer
            ),
            kCVReturnSuccess
        )
        return try XCTUnwrap(buffer)
    }

    private func makeNV12PixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                attributes as CFDictionary, &buffer
            ),
            kCVReturnSuccess
        )
        return try XCTUnwrap(buffer)
    }

    private func fillBGRAPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        pixel: (Int, Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8)
    ) {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let (b, g, r, a) = pixel(x, y)
                let offset = x * 4
                row[offset] = b
                row[offset + 1] = g
                row[offset + 2] = r
                row[offset + 3] = a
            }
        }
    }

    private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer, ptsValue: Int64) throws -> CMSampleBuffer {
        var description: CMVideoFormatDescription?
        XCTAssertEqual(
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &description
            ),
            noErr
        )
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: ptsValue, timescale: 60),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        XCTAssertEqual(
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescription: try XCTUnwrap(description),
                sampleTiming: &timing,
                sampleBufferOut: &sample
            ),
            noErr
        )
        return try XCTUnwrap(sample)
    }
}
