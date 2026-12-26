import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Negotiated video bit depth and chroma subsampling profile.
enum VideoColorProfile: String, Codable, Equatable, CaseIterable, Sendable {
    case sdr8Bit420
    case hevc10Bit420
    case hevc10Bit422

    var displayName: String {
        switch self {
        case .sdr8Bit420: return "8-bit 4:2:0"
        case .hevc10Bit420: return "10-bit 4:2:0 (Main10)"
        case .hevc10Bit422: return "10-bit 4:2:2 (Main42210)"
        }
    }

    var is10Bit: Bool { self != .sdr8Bit420 }
    var is422: Bool { self == .hevc10Bit422 }
    /// Main42210 captures 32BGRA (ScreenCaptureKit has no native 4:2:2 output)
    /// and pre-converts on the GPU into IOSurface-backed P210 before encode.
    var usesMetalP210Preconversion: Bool { self == .hevc10Bit422 }

    var vtHEVCProfileLevel: CFString {
        switch self {
        case .sdr8Bit420: return kVTProfileLevel_HEVC_Main_AutoLevel
        case .hevc10Bit420: return kVTProfileLevel_HEVC_Main10_AutoLevel
        case .hevc10Bit422: return kVTProfileLevel_HEVC_Main42210_AutoLevel
        }
    }

    /// Preferred internal YCbCr pixel format requested from VideoToolbox when
    /// encoding 10-bit profiles (preserves full-range 10-bit/4:2:2 from BGRA).
    var encoderSourcePixelFormat: OSType? {
        switch self {
        case .sdr8Bit420: return nil
        case .hevc10Bit420: return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        case .hevc10Bit422: return kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        }
    }

    /// Ordered downgrade chain tried before falling back to H.264.
    var fallbackChain: [VideoColorProfile] {
        switch self {
        case .hevc10Bit422: return [.hevc10Bit422, .hevc10Bit420, .sdr8Bit420]
        case .hevc10Bit420: return [.hevc10Bit420, .sdr8Bit420]
        case .sdr8Bit420: return [.sdr8Bit420]
        }
    }

    /// ScreenCaptureKit pixel format chosen for this profile.
    func preferredCapturePixelFormat(regionAware: Bool) -> OSType {
        if regionAware || self == .hevc10Bit422 {
            return kCVPixelFormatType_32BGRA
        }
        switch self {
        case .sdr8Bit420: return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case .hevc10Bit420: return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        case .hevc10Bit422: return kCVPixelFormatType_32BGRA
        }
    }

    #if os(macOS)
    /// Negotiate the effective color profile from codec, host preference, host
    /// hardware encode support, and authenticated viewer decode support.
    static func negotiate(
        codec: LocalCastConfiguration.Codec,
        mode: LocalCastConfiguration.ColorMode,
        hostCapabilities: VideoColorCapabilities = .current,
        viewerProfile: ViewerDisplayProfile?,
        viewerAuthenticated: Bool
    ) -> VideoColorProfile {
        guard codec == .hevc, viewerAuthenticated, let viewer = viewerProfile else {
            return .sdr8Bit420
        }
        let canMain42210 = hostCapabilities.encodeMain42210 && viewer.supportsHEVCMain42210
        let canMain10 = hostCapabilities.encodeMain10 && viewer.supportsHEVCMain10
        switch mode {
        case .standard8Bit:
            return .sdr8Bit420
        case .auto, .highColor10Bit:
            // Auto prefers Main10 (10-bit 4:2:0) so capture stays zero-copy YCbCr
            // and VideoToolbox retains EnableLowLatencyRateControl = true.
            return canMain10 ? .hevc10Bit420 : .sdr8Bit420
        case .chroma42210Bit:
            if canMain42210 { return .hevc10Bit422 }
            if canMain10 { return .hevc10Bit420 }
            return .sdr8Bit420
        }
    }
    #endif

    /// Inspect an HEVC `CMVideoFormatDescription` rebuilt from parameter sets
    /// to determine its bit depth, chroma subsampling, and full-range flag.
    static func detect(from formatDescription: CMFormatDescription) -> (profile: VideoColorProfile, fullRange: Bool) {
        let extensions = CMFormatDescriptionGetExtensions(formatDescription) as? [String: Any] ?? [:]
        let bitsPerComponent = (extensions["BitsPerComponent"] as? NSNumber)?.intValue ?? 8
        let fullRange = (extensions["FullRangeVideo"] as? NSNumber)?.boolValue ?? true
        var chromaFormat = 1
        var bitDepth = bitsPerComponent

        if let atoms = extensions["SampleDescriptionExtensionAtoms"] as? [String: Any],
           let hvcC = atoms["hvcC"] as? Data,
           hvcC.count > 18 {
            chromaFormat = Int(hvcC[hvcC.startIndex + 16] & 0x03)
            let lumaDepth = Int(hvcC[hvcC.startIndex + 17] & 0x07) + 8
            let chromaDepth = Int(hvcC[hvcC.startIndex + 18] & 0x07) + 8
            bitDepth = max(bitDepth, lumaDepth, chromaDepth)
        }

        if bitDepth >= 10 && chromaFormat == 2 {
            return (.hevc10Bit422, fullRange)
        }
        if bitDepth >= 10 {
            return (.hevc10Bit420, fullRange)
        }
        return (.sdr8Bit420, fullRange)
    }

    /// Ordered candidate CVPixelBuffer output formats for hardware decode.
    func decoderOutputPixelFormats(fullRange: Bool) -> [OSType] {
        switch self {
        case .hevc10Bit422:
            return fullRange
                ? [
                    kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                ]
                : [
                    kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
                    kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                ]
        case .hevc10Bit420:
            return fullRange
                ? [
                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                ]
                : [
                    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                ]
        case .sdr8Bit420:
            return [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        }
    }
}

#if os(macOS)
/// Runtime-probed VideoToolbox hardware capabilities for 10-bit and 4:2:2 HEVC,
/// evaluated once per process.
struct VideoColorCapabilities: Equatable, Sendable {
    let encodeMain10: Bool
    let encodeMain42210: Bool
    let decodeMain10: Bool
    let decodeMain42210: Bool

    static let current: VideoColorCapabilities = probeHardware()

    private static func probeHardware() -> VideoColorCapabilities {
        VideoColorCapabilities(
            encodeMain10: probeHardwareEncode(.hevc10Bit420),
            encodeMain42210: probeHardwareEncode(.hevc10Bit422),
            decodeMain10: probeHardwareDecode(.hevc10Bit420),
            decodeMain42210: probeHardwareDecode(.hevc10Bit422)
        )
    }

    private static func probeHardwareEncode(_ profile: VideoColorProfile) -> Bool {
        var specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
        ]
        // Apple's low-latency rate controller silently downgrades Main42210 to
        // 8-bit 4:2:0, so Main42210 uses standard real-time hardware mode.
        if profile != .hevc10Bit422 {
            specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
        }
        let imageAttributes: [CFString: Any]? = profile.encoderSourcePixelFormat.map {
            [kCVPixelBufferPixelFormatTypeKey: $0]
        }
        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: 320, height: 240,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: imageAttributes as CFDictionary?,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else { return false }
        defer { VTCompressionSessionInvalidate(session) }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        guard VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile.vtHEVCProfileLevel
        ) == noErr else { return false }

        var hardware: CFTypeRef?
        let hardwareStatus = VTSessionCopyProperty(
            session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
            allocator: kCFAllocatorDefault, valueOut: &hardware
        )
        guard (hardwareStatus == noErr && hardware as? Bool == true)
                || hardwareStatus == kVTPropertyNotSupportedErr else { return false }

        return VTCompressionSessionPrepareToEncodeFrames(session) == noErr
    }

    private static func probeHardwareDecode(_ profile: VideoColorProfile) -> Bool {
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) else { return false }
        let rawSets = profile == .hevc10Bit422 ? main42210ParameterSets : main10ParameterSets
        let sets = rawSets.map { $0 as NSData }
        let pointers = sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = sets.map(\.length)
        var description: CMFormatDescription?
        let formatStatus = withExtendedLifetime(sets) {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description
            )
        }
        guard formatStatus == noErr, let description else { return false }

        let targetFormat: OSType = profile == .hevc10Bit422
            ? kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
            : kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: targetFormat,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description,
            decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session
        )
        guard status == noErr, let session else { return false }
        defer { VTDecompressionSessionInvalidate(session) }

        var hardware: CFTypeRef?
        let hardwareStatus = VTSessionCopyProperty(
            session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
            allocator: kCFAllocatorDefault, valueOut: &hardware
        )
        return hardwareStatus == noErr && hardware as? Bool == true
    }

    /// Minimal valid 320x240 HEVC Main10 (10-bit 4:2:0) VPS/SPS/PPS parameter sets.
    private static let main10ParameterSets: [Data] = [
        Data([
            0x40, 0x01, 0x0c, 0x01, 0xff, 0xff, 0x02, 0x20, 0x00, 0x00, 0x03, 0x00,
            0xb0, 0x00, 0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x3c, 0x17, 0x02, 0x40
        ]),
        Data([
            0x42, 0x01, 0x01, 0x02, 0x20, 0x00, 0x00, 0x03, 0x00, 0xb0, 0x00, 0x00,
            0x03, 0x00, 0x00, 0x03, 0x00, 0x3c, 0xa0, 0x0a, 0x08, 0x0f, 0x13, 0x62,
            0x05, 0xee, 0x45, 0x91, 0x4b, 0xff, 0x2e, 0x7f, 0x13, 0xfa, 0x9b, 0x81,
            0x01, 0x01, 0x00, 0x40
        ]),
        Data([0x44, 0x01, 0xc0, 0x72, 0xf0, 0x53, 0x24])
    ]

    /// Minimal valid 320x240 HEVC Main42210 (10-bit 4:2:2) VPS/SPS/PPS parameter sets.
    private static let main42210ParameterSets: [Data] = [
        Data([
            0x40, 0x01, 0x0c, 0x01, 0xff, 0xff, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00,
            0xbd, 0x08, 0x00, 0x00, 0x03, 0x00, 0x00, 0x3c, 0x17, 0x02, 0x40
        ]),
        Data([
            0x42, 0x01, 0x01, 0x04, 0x08, 0x00, 0x00, 0x03, 0x00, 0xbd, 0x08, 0x00,
            0x00, 0x03, 0x00, 0x00, 0x3c, 0xb0, 0x0a, 0x08, 0x0f, 0x13, 0x62, 0x05,
            0xee, 0x45, 0x91, 0x4b, 0xff, 0x2e, 0x7f, 0x13, 0xfa, 0x9b, 0x81, 0x01,
            0x01, 0x00, 0x40
        ]),
        Data([0x44, 0x01, 0xc0, 0x72, 0xf0, 0x53, 0x24])
    ]
}
#endif
