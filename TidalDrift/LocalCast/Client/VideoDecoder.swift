import Foundation
import VideoToolbox
import OSLog
import CoreMedia
import QuartzCore

protocol VideoDecoderDelegate: AnyObject {
    func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer)
    func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer, sequence: UInt32?)
}

extension VideoDecoderDelegate {
    func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer, sequence: UInt32?) {
        videoDecoder(decoder, didDecode: imageBuffer)
    }
}

/// Decodes complete access units with mandatory hardware acceleration and
/// bounded asynchronous pipelining so VideoAccessUnit parsing and CMBlockBuffer
/// preparation overlap with Apple Silicon AVE hardware execution.
final class VideoDecoder {
    private let logger = Logger(subsystem: "com.tidaldrift", category: "VideoDecoder")
    weak var delegate: VideoDecoderDelegate?
    /// Called on the decode worker or VideoToolbox callback thread. Owners must
    /// hop UI updates to MainActor.
    var onError: ((String) -> Void)?

    /// When true (default), submits frames with `._EnableAsynchronousDecompression`
    /// bounded to 2 in-flight pictures. Because the encoder enforces
    /// `AllowFrameReordering = false`, VideoToolbox delivers decoded buffers in
    /// strict submission order.
    let asynchronousDecompression: Bool

    private let sessionLock = NSRecursiveLock()
    private let inFlightSemaphore = DispatchSemaphore(value: 2)
    private var decompressionSession: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var parameterSets: [Int: Data] = [:]
    private var codec: LocalCastConfiguration.Codec = .h264
    private var colorProfile: VideoColorProfile = .sdr8Bit420
    private var hardwareAccelerated = false
    private var lastError: String?
    private var needsKeyFrame = true
    private var sessionGeneration: UInt64 = 0

    init(asynchronous: Bool = true) {
        self.asynchronousDecompression = asynchronous
    }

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
        let session = sessionLock.withLock { () -> VTDecompressionSession? in
            sessionGeneration &+= 1
            let current = decompressionSession
            decompressionSession = nil
            return current
        }
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    func decode(_ data: Data, sequence: UInt32? = nil) {
        guard let accessUnit = VideoAccessUnit(data: data) else {
            failPicture("Invalid compressed video. Waiting for a fresh keyframe.")
            return
        }

        var retiredSession: VTDecompressionSession?
        var prepared: (session: VTDecompressionSession, format: CMVideoFormatDescription, block: CMBlockBuffer, generation: UInt64)?

        sessionLock.lock()
        if let incomingCodec = accessUnit.codecHint, incomingCodec != codec {
            retiredSession = detachSessionLocked()
            parameterSets.removeAll()
            codec = incomingCodec
        }

        let parameterTypes = VideoAccessUnit.parameterTypes(codec)
        guard let nextSets = accessUnit.parameterSets(codec: codec),
              nextSets.isEmpty || nextSets.count == parameterTypes.count else {
            let old = detachSessionLocked()
            sessionLock.unlock()
            if let old { VTDecompressionSessionInvalidate(old) }
            if let retiredSession { VTDecompressionSessionInvalidate(retiredSession) }
            reportError("Incomplete video configuration. Waiting for a fresh keyframe.")
            return
        }
        // Apply the complete set atomically so a changed SPS cannot be paired
        // with an old PPS. Ordinary predicted pictures carry no parameter sets.
        if !nextSets.isEmpty, nextSets != parameterSets {
            let old = detachSessionLocked()
            if let old {
                sessionLock.unlock()
                VTDecompressionSessionInvalidate(old)
                sessionLock.lock()
            }
            parameterSets = nextSets
        }
        let isSync = accessUnit.isRandomAccess(codec: codec)
        if needsKeyFrame, !isSync {
            sessionLock.unlock()
            if let retiredSession { VTDecompressionSessionInvalidate(retiredSession) }
            return
        }
        if decompressionSession == nil {
            guard parameterTypes.allSatisfy({ parameterSets[$0] != nil }) else {
                sessionLock.unlock()
                if let retiredSession { VTDecompressionSessionInvalidate(retiredSession) }
                return
            }
            guard createSessionLocked(parameterTypes: parameterTypes) else {
                sessionLock.unlock()
                if let retiredSession { VTDecompressionSessionInvalidate(retiredSession) }
                return
            }
        }
        guard let block = accessUnit.pictureBlock(codec: codec) else {
            let old = detachSessionLocked()
            sessionLock.unlock()
            if let old { VTDecompressionSessionInvalidate(old) }
            if let retiredSession { VTDecompressionSessionInvalidate(retiredSession) }
            reportError("Incomplete video picture. Waiting for a fresh keyframe.")
            return
        }
        if let session = decompressionSession, let format = formatDescription {
            if isSync { needsKeyFrame = false }
            prepared = (session, format, block, sessionGeneration)
        }
        sessionLock.unlock()

        if let retiredSession { VTDecompressionSessionInvalidate(retiredSession) }
        guard let prepared else { return }
        decodePicture(
            session: prepared.session,
            formatDescription: prepared.format,
            block: prepared.block,
            generation: prepared.generation,
            sequence: sequence
        )
    }

    /// Block until every in-flight asynchronous decode callback has completed.
    /// Useful for teardown boundaries and deterministic hardware tests.
    func waitForAsynchronousFrames() {
        let session = sessionLock.withLock { decompressionSession }
        guard let session else { return }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
    }

    private func createSessionLocked(parameterTypes: [Int]) -> Bool {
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
                imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                decompressionSessionOut: &candidate)
            lastStatus = status
            guard status == noErr, let candidate else { continue }
            var hardware: CFTypeRef?
            let hardwareStatus = VTSessionCopyProperty(
                candidate,
                key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                allocator: kCFAllocatorDefault, valueOut: &hardware
            )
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
        // Prevent macOS from downclocking AVE on battery/quiet power profiles.
        VTSessionSetProperty(createdSession, key: kVTDecompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
        decompressionSession = createdSession
        formatDescription = description
        colorProfile = Self.colorProfile(forOutputFormat: selectedPixelFormat)
        hardwareAccelerated = true
        lastError = nil
        logger.info("Hardware \(self.codecName) decoder ready (\(self.colorProfile.displayName), async=\(self.asynchronousDecompression))")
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

    private func decodePicture(
        session: VTDecompressionSession,
        formatDescription: CMVideoFormatDescription,
        block: CMBlockBuffer,
        generation: UInt64,
        sequence: UInt32?
    ) {
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var size = CMBlockBufferGetDataLength(block)
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        )
        guard sampleStatus == noErr, let sample else {
            failPicture("Invalid video sample (\(sampleStatus)). Waiting for a fresh keyframe.")
            return
        }

        if asynchronousDecompression {
            // Bound in-flight pictures to 2 so parsing overlaps AVE execution
            // without accumulating decoder backlog or stalling teardown.
            inFlightSemaphore.wait()
            let stillCurrent = sessionLock.withLock { sessionGeneration == generation }
            guard stillCurrent else {
                inFlightSemaphore.signal()
                return
            }
            var flagsOut = VTDecodeInfoFlags()
            let status = VTDecompressionSessionDecodeFrame(
                session,
                sampleBuffer: sample,
                flags: [._EnableAsynchronousDecompression],
                infoFlagsOut: &flagsOut
            ) { [weak self] outputStatus, outputFlags, imageBuffer, _, _ in
                guard let self else { return }
                defer { self.inFlightSemaphore.signal() }
                let current = self.sessionLock.withLock { self.sessionGeneration == generation }
                guard current else { return }
                guard outputStatus == noErr, !outputFlags.contains(.frameDropped), let image = imageBuffer else {
                    self.failPicture(
                        outputStatus == noErr
                            ? "Video frame dropped. Waiting for a fresh keyframe."
                            : "Video decoder needs a fresh keyframe (\(outputStatus)).",
                        ifGeneration: generation
                    )
                    return
                }
                self.sessionLock.withLock {
                    if self.sessionGeneration == generation { self.needsKeyFrame = false }
                }
                self.delegate?.videoDecoder(self, didDecode: image, sequence: sequence)
            }
            if status != noErr {
                inFlightSemaphore.signal()
                failPicture("Video decoder needs a fresh keyframe (\(status)).", ifGeneration: generation)
            }
            return
        }

        var outputStatus: OSStatus = noErr
        var outputFlags = VTDecodeInfoFlags()
        var decodedImage: CVImageBuffer?
        var flagsOut = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [],
            infoFlagsOut: &flagsOut
        ) { cbStatus, cbFlags, imageBuffer, _, _ in
            outputStatus = cbStatus
            outputFlags = cbFlags
            if cbStatus == noErr, !cbFlags.contains(.frameDropped) {
                decodedImage = imageBuffer
            }
        }
        let error = status != noErr ? status : outputStatus
        guard error == noErr, !outputFlags.contains(.frameDropped), !flagsOut.contains(.frameDropped),
              let image = decodedImage else {
            failPicture(
                error == noErr
                    ? "Video frame dropped. Waiting for a fresh keyframe."
                    : "Video decoder needs a fresh keyframe (\(error)).",
                ifGeneration: generation
            )
            return
        }
        sessionLock.withLock { needsKeyFrame = false }
        delegate?.videoDecoder(self, didDecode: image, sequence: sequence)
    }

    private func failPicture(_ message: String, ifGeneration expectedGeneration: UInt64? = nil) {
        let old: VTDecompressionSession? = sessionLock.withLock {
            if let expectedGeneration, sessionGeneration != expectedGeneration { return nil }
            return detachSessionLocked()
        }
        if let old { VTDecompressionSessionInvalidate(old) }
        if let expectedGeneration, sessionLock.withLock({ sessionGeneration == expectedGeneration }) { return }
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
        let old: VTDecompressionSession? = sessionLock.withLock {
            let session = detachSessionLocked()
            parameterSets.removeAll()
            codec = .h264
            lastError = nil
            return session
        }
        if let old { VTDecompressionSessionInvalidate(old) }
    }

    private func detachSessionLocked() -> VTDecompressionSession? {
        sessionGeneration &+= 1
        let old = decompressionSession
        decompressionSession = nil
        formatDescription = nil
        colorProfile = .sdr8Bit420
        hardwareAccelerated = false
        needsKeyFrame = true
        return old
    }

    private func reportError(_ message: String) {
        let shouldReport: Bool = sessionLock.withLock {
            guard message != lastError else { return false }
            lastError = message
            return true
        }
        guard shouldReport else { return }
        logger.error("\(message)")
        onError?(message)
    }
}
