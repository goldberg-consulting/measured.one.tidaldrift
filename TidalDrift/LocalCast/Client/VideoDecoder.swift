import Foundation
import VideoToolbox
import OSLog
import CoreMedia
import QuartzCore

protocol VideoDecoderDelegate: AnyObject {
    func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer)
}

/// Decodes complete access units with mandatory hardware acceleration.
/// Session operations are serialized with teardown; output callbacks do not take
/// the session lock because VideoToolbox may invoke them on another thread.
final class VideoDecoder {
    private let logger = Logger(subsystem: "com.tidaldrift", category: "VideoDecoder")
    weak var delegate: VideoDecoderDelegate?
    /// Called on the decode worker. The owner must move UI updates to MainActor.
    var onError: ((String) -> Void)?

    private let sessionLock = NSRecursiveLock()
    private var decompressionSession: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var parameterSets: [Int: Data] = [:]
    private var codec: LocalCastConfiguration.Codec = .h264
    private var colorProfile: VideoColorProfile = .sdr8Bit420
    private var hardwareAccelerated = false
    private var lastError: String?
    private var needsKeyFrame = true

    var waitingForKeyframe: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return needsKeyFrame
    }

    var codecName: String {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return codec == .hevc ? "HEVC" : "H.264"
    }

    var activeColorProfile: VideoColorProfile {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return colorProfile
    }

    var isHardwareAccelerated: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return hardwareAccelerated
    }

    deinit {
        if let session = decompressionSession { VTDecompressionSessionInvalidate(session) }
    }

    func decode(_ data: Data) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let accessUnit = VideoAccessUnit(data: data) else {
            failPicture("Invalid compressed video. Waiting for a fresh keyframe.")
            return
        }

        if let incomingCodec = accessUnit.codecHint, incomingCodec != codec {
            resetSession()
            parameterSets.removeAll()
            codec = incomingCodec
        }

        let parameterTypes = VideoAccessUnit.parameterTypes(codec)
        guard let nextSets = accessUnit.parameterSets(codec: codec),
              nextSets.isEmpty || nextSets.count == parameterTypes.count else {
            failPicture("Incomplete video configuration. Waiting for a fresh keyframe.")
            return
        }
        // Apply the complete set atomically so a changed SPS cannot be paired
        // with an old PPS. Ordinary predicted pictures carry no parameter sets.
        if !nextSets.isEmpty, nextSets != parameterSets {
            resetSession()
            parameterSets = nextSets
        }
        if needsKeyFrame, !accessUnit.isRandomAccess(codec: codec) { return }
        if decompressionSession == nil {
            guard parameterTypes.allSatisfy({ parameterSets[$0] != nil }) else { return }
            guard createSession(parameterTypes: parameterTypes) else { return }
        }
        guard let block = accessUnit.pictureBlock(codec: codec) else {
            failPicture("Incomplete video picture. Waiting for a fresh keyframe.")
            return
        }
        decodePicture(block)
    }

    private func createSession(parameterTypes: [Int]) -> Bool {
        let sets = parameterTypes.compactMap { parameterSets[$0] }.map { $0 as NSData }
        let pointers = sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = sets.map(\.length)
        var description: CMFormatDescription?
        let formatStatus = withExtendedLifetime(sets) {
            if codec == .hevc {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
            }
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        }
        guard formatStatus == noErr, let description else {
            reportError("Invalid compressed video format (\(formatStatus)). Waiting for a fresh keyframe.")
            return false
        }
        let detected: (profile: VideoColorProfile, fullRange: Bool) = codec == .hevc
            ? VideoColorProfile.detect(from: description)
            : (.sdr8Bit420, true)
        let candidateFormats = detected.profile.decoderOutputPixelFormats(fullRange: detected.fullRange)
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true
        ]
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: Self.decompressionCallback,
            decompressionOutputRefCon: nil)
        var createdSession: VTDecompressionSession?
        var selectedPixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        var lastStatus: OSStatus = noErr
        for pixelFormat in candidateFormats {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: pixelFormat,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
            ]
            var candidate: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault, formatDescription: description,
                decoderSpecification: specification as CFDictionary,
                imageBufferAttributes: attributes as CFDictionary, outputCallback: &callback,
                decompressionSessionOut: &candidate)
            lastStatus = status
            guard status == noErr, let candidate else { continue }
            var hardware: CFTypeRef?
            let hardwareStatus = VTSessionCopyProperty(candidate,
                key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                allocator: kCFAllocatorDefault, valueOut: &hardware)
            if hardwareStatus == noErr, hardware as? Bool == true {
                createdSession = candidate
                selectedPixelFormat = pixelFormat
                break
            }
            VTDecompressionSessionInvalidate(candidate)
        }
        guard let createdSession else {
            reportError("Hardware video decoding is unavailable (\(lastStatus)). Free video resources or try H.264 on the host.")
            return false
        }
        VTSessionSetProperty(createdSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        decompressionSession = createdSession
        formatDescription = description
        colorProfile = Self.colorProfile(forOutputFormat: selectedPixelFormat)
        hardwareAccelerated = true
        lastError = nil
        logger.info("Hardware \(self.codecName) decoder ready (\(self.colorProfile.displayName))")
        return true
    }

    private static func colorProfile(forOutputFormat format: OSType) -> VideoColorProfile {
        switch format {
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
            return .hevc10Bit422
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
            return .hevc10Bit420
        default:
            return .sdr8Bit420
        }
    }

    private struct Output {
        var status: OSStatus = noErr
        var image: CVImageBuffer?
    }

    private func decodePicture(_ block: CMBlockBuffer) {
        guard let session = decompressionSession, let formatDescription else { return }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 1_000_000),
            decodeTimeStamp: .invalid)
        var size = CMBlockBufferGetDataLength(block)
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard sampleStatus == noErr, let sample else {
            failPicture("Invalid video sample (\(sampleStatus)). Waiting for a fresh keyframe.")
            return
        }
        // Both asynchronous and temporal processing flags must stay clear:
        // VideoToolbox then completes the callback before this stack value goes
        // out of scope. Submission success alone does not mean a picture exists.
        var output = Output()
        var flags = VTDecodeInfoFlags()
        let status = withUnsafeMutablePointer(to: &output) { result in
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                flags: [], frameRefcon: result, infoFlagsOut: &flags)
        }
        let error = status != noErr ? status : output.status
        guard error == noErr, !flags.contains(.frameDropped), let image = output.image else {
            failPicture(error == noErr ? "Video frame dropped. Waiting for a fresh keyframe."
                                      : "Video decoder needs a fresh keyframe (\(error)).")
            return
        }
        needsKeyFrame = false
        delegate?.videoDecoder(self, didDecode: image)
    }

    private func failPicture(_ message: String) {
        resetSession()
        reportError(message)
    }

    /// A dependent picture can reference a lost frame. Keep the active hardware
    /// decompression session and parameter sets intact, dropping deltas until
    /// the next random access unit so recovery avoids session teardown stutter.
    func awaitRandomAccess() {
        sessionLock.lock(); defer { sessionLock.unlock() }
        needsKeyFrame = true
    }

    func invalidate() {
        sessionLock.lock(); defer { sessionLock.unlock() }
        resetSession()
        parameterSets.removeAll()
        codec = .h264
        lastError = nil
    }

    private func resetSession() {
        if let session = decompressionSession { VTDecompressionSessionInvalidate(session) }
        decompressionSession = nil
        formatDescription = nil
        colorProfile = .sdr8Bit420
        hardwareAccelerated = false
        needsKeyFrame = true
    }

    private func reportError(_ message: String) {
        guard message != lastError else { return }
        lastError = message
        logger.error("\(message)")
        onError?(message)
    }

    private static let decompressionCallback: VTDecompressionOutputCallback = {
        _, frameRefcon, status, flags, imageBuffer, _, _ in
        guard let output = frameRefcon?.assumingMemoryBound(to: Output.self) else { return }
        output.pointee.status = status
        if status == noErr && !flags.contains(.frameDropped) { output.pointee.image = imageBuffer }
    }
}
