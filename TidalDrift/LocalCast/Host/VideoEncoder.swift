import Foundation
import VideoToolbox
import OSLog

protocol VideoEncoderDelegate: AnyObject {
    func videoEncoder(_ encoder: VideoEncoder, didOutput packet: Data, isKeyFrame: Bool, timestamp: CMTime)
}

/// Shared by the submission queue and VT callbacks under keyframeLock.
/// A frame skipped by the encoder creates no reference for later pictures.
/// Losing an encoded picture, however, breaks the chain until a valid sync.
struct VideoOutputRecovery {
    enum Failure: String {
        case dropped, encodeError, missingSample, unsupportedCodec, invalidPacket
    }

    private var awaitingSync: Bool
    private var retryDrop = false
    private var requested = false
    private var nextRetry: TimeInterval = 0
    private var nextWarning: TimeInterval = 0
    private var rejected = 0
    private var withheld = 0

    init(awaitingSync: Bool = false) {
        self.awaitingSync = awaitingSync
    }

    var pending: Bool { requested || awaitingSync || retryDrop }

    mutating func request() {
        // Region mode repeats the request every frame while recovery is pending.
        if !awaitingSync && !retryDrop { requested = true }
    }

    mutating func shouldForce(periodic: Bool, at now: TimeInterval) -> Bool {
        guard pending || periodic else { return false }
        if awaitingSync || retryDrop {
            guard now >= nextRetry else { return false }
            nextRetry = now + 0.25
        }
        requested = false
        retryDrop = false
        return true
    }

    mutating func failed(_ reason: Failure, at now: TimeInterval) -> (rejected: Int, withheld: Int)? {
        if reason == .dropped {
            // A skipped frame may have been a requested keyframe. Retry once
            // without suppressing valid deltas from the existing chain.
            retryDrop = true
        } else {
            awaitingSync = true
        }
        rejected += 1
        guard now >= nextWarning else { return nil }
        nextWarning = now + 5
        return (rejected, withheld)
    }

    mutating func accept(sync: Bool) -> Bool {
        if sync {
            awaitingSync = false
            retryDrop = false
        }
        guard !awaitingSync else {
            withheld += 1
            return false
        }
        return true
    }
}

class VideoEncoder {
    private let logger = Logger(subsystem: "com.tidaldrift", category: "VideoEncoder")
    
    weak var delegate: VideoEncoderDelegate?

    /// Invoked off the VideoToolbox callback thread when a fatal hardware
    /// session error (`kVTInvalidSessionErr`, `kVTVideoEncoderMalfunctionErr`)
    /// cannot be rebuilt in place so the host can trigger capture recovery.
    var onFatalSessionError: ((OSStatus) -> Void)?

    private var session: VTCompressionSession?

    /// Serializes every VTCompressionSession call (create, encode, property
    /// updates, invalidate). VideoToolbox sessions are not safe for concurrent
    /// use: per-frame `encode` (capture queue), live tuning (UI), and adaptive
    /// bitrate (adaptive queue) all hit the same session, and concurrent
    /// VTSessionSetProperty + VTCompressionSessionEncodeFrame wedge the
    /// encoder's XPC service. Every caller then blocks forever in
    /// xpc_connection_send_message_with_reply_sync (observed as a main-thread
    /// hang and system-wide encoder instability that persists after the stream
    /// disconnects). Recursive because `encode` re-enters `setup` when the
    /// incoming frame size changes.
    private let sessionLock = NSRecursiveLock()

    private var outputRecovery = VideoOutputRecovery()
    private var needsSessionRebuild = false
    private var rebuildNotified = false
    private let keyframeLock = NSLock()

    // Read on the VideoToolbox callback, updated on viewer negotiation.
    // Never take the session lock in a callback or hold this across delivery.
    private let framingLock = NSLock()
    private var nativeFraming = false
    var useLengthPrefixedVideo: Bool {
        get { framingLock.withLock { nativeFraming } }
        set { framingLock.withLock { nativeFraming = newValue } }
    }
    
    // Current configuration (stored so the encoder can auto-reconfigure
    // when ScreenCaptureKit delivers frames at a different resolution than
    // the initial placeholder, e.g. after switching from full display to
    // a specific app).
    private var currentWidth: Int = 0
    private var currentHeight: Int = 0
    private var currentCodec: LocalCastConfiguration.Codec = .h264
    private var currentColorProfile: VideoColorProfile = .sdr8Bit420
    private var currentColorSpaceMode: LocalCastConfiguration.ColorSpaceMode = .srgb
    private var allowAutomaticFallback = true
    private var currentBitrateMbps: Int = 50
    private var currentFps: Int = 60
    private var currentQuality: Float = 0.8

    /// When non-nil, Fast LAN is active and keyframe DataRateLimits (used only
    /// when standard real-time mode is active, e.g. Main42210) are bounded to
    /// this many bytes per 0.1s window. Low-latency rate control omits
    /// DataRateLimits entirely in Fast LAN to avoid encoder-induced frame drops.
    private var keyframeCeilingBytes: Int?
    private var isFastLANMode = false

    private var hardwareAccelerated = false
    private var usingLowLatencyRateControl = false
    private var failedAutomaticDimensions: (width: Int, height: Int)?
    private var lastSubmissionFailure: OSStatus?
    /// Long safety-net GOP interval. Normal loss recovery is driven immediately
    /// by client keyframeRequest rather than frequent periodic IDRs, which cause
    /// visible quantization pumping and burst spikes on desktop text.
    private var keyframeIntervalSeconds = 30.0
    private var lastKeyframeTimestamp: CMTime = .invalid

    /// Map normalized quality (0...1) to a VideoToolbox MaxAllowedFrameQP cap.
    /// EnableLowLatencyRateControl rejects kVTCompressionPropertyKey_Quality
    /// (-12900), whereas MaxAllowedFrameQP is honoured on Apple Silicon. Keep
    /// the floor at QP 30 on Resilient/Wi-Fi and lower it to QP 22 on Fast LAN
    /// where 10 GbE links have abundant headroom for crisp high-contrast text.
    static func maxAllowedFrameQP(forQuality quality: Float, fastLAN: Bool = false) -> Int {
        let clamped = quality.isFinite ? min(max(Double(quality), 0), 1) : 0.8
        let floorQP = fastLAN ? 22.0 : 30.0
        return Int((48.0 - clamped * (48.0 - floorQP)).rounded())
    }

    /// Low-latency rate control manages per-frame HRD internally via
    /// AverageBitRate + MaxAllowedFrameQP; imposing DataRateLimits alongside
    /// EnableLowLatencyRateControl triggers encoder frame drops on complex
    /// 4K/5K updates. Omit DataRateLimits whenever low-latency rate control
    /// is active (especially on Fast LAN), keeping it only for standard
    /// real-time mode (e.g. HEVC Main42210).
    static func shouldApplyDataRateLimits(lowLatency: Bool, fastLAN: Bool) -> Bool {
        if lowLatency && fastLAN { return false }
        return !lowLatency
    }

    var isUsingLowLatencyRateControl: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return usingLowLatencyRateControl
    }

    var isHardwareAccelerated: Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return hardwareAccelerated
    }

    var codecName: String {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return currentCodec == .hevc ? "HEVC" : "H.264"
    }

    var activeColorProfile: VideoColorProfile {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return currentColorProfile
    }

    var activeColorSpaceMode: LocalCastConfiguration.ColorSpaceMode {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return currentColorSpaceMode
    }

    static func colorProperties(
        for mode: LocalCastConfiguration.ColorSpaceMode
    ) -> (primaries: CFString, transfer: CFString, matrix: CFString) {
        switch mode {
        case .srgb:
            return (
                kCVImageBufferColorPrimaries_ITU_R_709_2,
                kCVImageBufferTransferFunction_ITU_R_709_2,
                kCVImageBufferYCbCrMatrix_ITU_R_709_2
            )
        case .displayP3:
            return (
                kCVImageBufferColorPrimaries_P3_D65,
                kCVImageBufferTransferFunction_ITU_R_709_2,
                kCVImageBufferYCbCrMatrix_ITU_R_709_2
            )
        case .hdr10:
            return (
                kCVImageBufferColorPrimaries_ITU_R_2020,
                kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                kCVImageBufferYCbCrMatrix_ITU_R_2020
            )
        }
    }

    deinit {
        // SAFETY: The VTCompressionSession callback holds an unretained pointer to
        // self (passUnretained). We MUST invalidate the session before deallocation
        // to prevent the callback from dereferencing freed memory.
        if let session = session {
            VTCompressionSessionInvalidate(session)
        }
    }
    
    /// Use the live dimensions and tuning, including changes since capture
    /// started. setup() keeps the HEVC session if H.264 preparation fails.
    func switchToH264() -> Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard session != nil else { return false }
        return currentCodec == .h264 || setup(width: currentWidth, height: currentHeight,
            codec: .h264, bitrateMbps: currentBitrateMbps, fps: currentFps, quality: currentQuality)
    }

    /// Creates a hardware session, retaining the working session if replacement fails.
    /// Disable same-size H.264 fallback when the host must renegotiate
    /// capture dimensions before switching away from HEVC.
    @discardableResult
    func setup(
        width: Int, height: Int, codec: LocalCastConfiguration.Codec,
        bitrateMbps: Int, fps: Int, quality: Float = 0.8, allowDimensionFallback: Bool = true
    ) -> Bool {
        setup(
            width: width, height: height, codec: codec, bitrateMbps: bitrateMbps,
            fps: fps, quality: quality, allowDimensionFallback: allowDimensionFallback,
            colorProfile: .sdr8Bit420
        )
    }

    /// Creates a hardware session with an explicit negotiated color profile and
    /// color space, promoting HDR10 to HEVC Main10 and stepping down cleanly
    /// before falling back to H.264.
    @discardableResult
    func setup(
        width: Int, height: Int, codec: LocalCastConfiguration.Codec,
        bitrateMbps: Int, fps: Int, quality: Float = 0.8,
        allowDimensionFallback: Bool = true,
        colorProfile: VideoColorProfile,
        colorSpaceMode: LocalCastConfiguration.ColorSpaceMode = .srgb
    ) -> Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        failedAutomaticDimensions = nil
        lastSubmissionFailure = nil
        guard width > 0, height > 0, width <= Int(Int32.max), height <= Int(Int32.max),
              bitrateMbps > 0, bitrateMbps <= 1_000, fps > 0, fps <= 240,
              quality.isFinite, (0...1).contains(quality) else { return false }

        // HDR10 PQ requires 10-bit HEVC (Main10); promote automatically on HEVC
        // and downgrade HDR10 to Display P3 when encoding 8-bit / H.264.
        let requestedProfile: VideoColorProfile = (codec == .hevc && colorSpaceMode == .hdr10)
            ? .hevc10Bit420
            : colorProfile
        let candidates: [VideoColorProfile] = codec == .hevc ? requestedProfile.fallbackChain : [.sdr8Bit420]
        var prepared: (session: VTCompressionSession, lowLatency: Bool,
                       profile: VideoColorProfile, space: LocalCastConfiguration.ColorSpaceMode)?
        for candidate in candidates {
            let candidateSpace: LocalCastConfiguration.ColorSpaceMode =
                (colorSpaceMode == .hdr10 && (!candidate.is10Bit || codec != .hevc)) ? .displayP3 : colorSpaceMode
            if let built = createConfiguredSession(
                width: width, height: height, codec: codec,
                bitrateMbps: bitrateMbps, fps: fps, quality: quality,
                colorProfile: candidate, colorSpaceMode: candidateSpace
            ) {
                prepared = (built.session, built.lowLatency, candidate, candidateSpace)
                break
            }
        }
        guard let prepared else {
            if codec == .hevc, allowDimensionFallback {
                let fallbackSpace: LocalCastConfiguration.ColorSpaceMode = colorSpaceMode == .hdr10 ? .displayP3 : colorSpaceMode
                return setup(
                    width: width, height: height, codec: .h264,
                    bitrateMbps: bitrateMbps, fps: fps, quality: quality,
                    allowDimensionFallback: false, colorProfile: .sdr8Bit420,
                    colorSpaceMode: fallbackSpace
                )
            }
            return false
        }

        if let old = self.session { VTCompressionSessionInvalidate(old) }
        self.session = prepared.session
        hardwareAccelerated = true
        usingLowLatencyRateControl = prepared.lowLatency
        currentWidth = width
        currentHeight = height
        currentCodec = codec
        currentColorProfile = prepared.profile
        currentColorSpaceMode = prepared.space
        allowAutomaticFallback = allowDimensionFallback
        currentBitrateMbps = bitrateMbps
        currentFps = fps
        currentQuality = quality
        lastKeyframeTimestamp = .invalid
        keyframeLock.withLock {
            outputRecovery = VideoOutputRecovery(awaitingSync: true)
            needsSessionRebuild = false
            rebuildNotified = false
        }
        let profileDesc = codec == .hevc ? "HEVC \(prepared.profile.displayName)" : "H.264 High"
        logger.info("Video encoder setup complete: \(width)x\(height), \(bitrateMbps)Mbps, \(fps)fps, quality=\(quality), lowLatency=\(prepared.lowLatency), profile=\(profileDesc), space=\(prepared.space.rawValue)")
        return true
    }

    private func createConfiguredSession(
        width: Int, height: Int, codec: LocalCastConfiguration.Codec,
        bitrateMbps: Int, fps: Int, quality: Float,
        colorProfile: VideoColorProfile,
        colorSpaceMode: LocalCastConfiguration.ColorSpaceMode
    ) -> (session: VTCompressionSession, lowLatency: Bool)? {
        let vtCodec: CMVideoCodecType = codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        // Apple's low-latency rate controller silently downgrades HEVC Main42210
        // to 8-bit 4:2:0; standard real-time mode preserves true 10-bit 4:2:2.
        let lowLatencyModes = (codec == .hevc && colorProfile == .hevc10Bit422) ? [false] : [true, false]
        let sourceFormat: OSType?
        if codec == .hevc && colorSpaceMode == .hdr10 && colorProfile == .hevc10Bit420 {
            sourceFormat = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        } else if codec == .hevc {
            sourceFormat = colorProfile.encoderSourcePixelFormat
        } else {
            sourceFormat = nil
        }
        let imageAttributes: [CFString: Any]? = sourceFormat.map { [kCVPixelBufferPixelFormatTypeKey: $0] }

        var createdSession: VTCompressionSession?
        var selectedLowLatency = false
        var status: OSStatus = kVTVideoEncoderNotAvailableNowErr
        for lowLatency in lowLatencyModes {
            var specification: [CFString: Any] = [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
            ]
            if lowLatency {
                specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
            }
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                codecType: vtCodec, encoderSpecification: specification as CFDictionary,
                imageBufferAttributes: imageAttributes as CFDictionary?, compressedDataAllocator: nil,
                outputCallback: compressionCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &createdSession
            )
            if status == noErr, createdSession != nil {
                selectedLowLatency = lowLatency
                break
            }
            if let partial = createdSession { VTCompressionSessionInvalidate(partial) }
            createdSession = nil
        }
        guard status == noErr, let session = createdSession else {
            logger.error("Hardware encoder creation failed for \(width)x\(height) (\(colorProfile.rawValue)): \(status)")
            return nil
        }
        guard configureSession(
            session, codec: codec, bitrateMbps: bitrateMbps, fps: fps,
            quality: quality, colorProfile: colorProfile,
            colorSpaceMode: colorSpaceMode, lowLatency: selectedLowLatency
        ) else {
            VTCompressionSessionInvalidate(session)
            return nil
        }
        return (session, selectedLowLatency)
    }

    private func configureSession(
        _ session: VTCompressionSession, codec: LocalCastConfiguration.Codec,
        bitrateMbps: Int, fps: Int, quality: Float,
        colorProfile: VideoColorProfile,
        colorSpaceMode: LocalCastConfiguration.ColorSpaceMode,
        lowLatency: Bool
    ) -> Bool {
        var hardware: CFTypeRef?
        let hardwareStatus = VTSessionCopyProperty(
            session,
            key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
            allocator: kCFAllocatorDefault, valueOut: &hardware
        )
        guard (hardwareStatus == noErr && hardware as? Bool == true)
                || hardwareStatus == kVTPropertyNotSupportedErr else {
            logger.error("VideoToolbox could not verify hardware encoding")
            return false
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: (bitrateMbps * 1000 * 1000) as CFNumber)
        let profileLevel = codec == .hevc ? colorProfile.vtHEVCProfileLevel : kVTProfileLevel_H264_High_AutoLevel
        let profileStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profileLevel)
        if codec == .hevc && colorProfile.is10Bit && profileStatus != noErr {
            logger.warning("Hardware encoder rejected HEVC \(colorProfile.rawValue) profile (\(profileStatus)); stepping down")
            return false
        }
        let color = Self.colorProperties(for: colorSpaceMode)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: color.primaries)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: color.transfer)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: color.matrix)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: Int(Int32.max) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: keyframeIntervalSeconds as CFNumber)
        if lowLatency {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_MaxAllowedFrameQP,
                value: Self.maxAllowedFrameQP(forQuality: quality, fastLAN: isFastLANMode) as CFNumber
            )
            if #available(macOS 14.0, *) {
                VTSessionSetProperty(
                    session,
                    key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                    value: kCFBooleanTrue
                )
            }
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: quality as CFNumber)
            if #available(macOS 15.0, *) {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_SpatialAdaptiveQPLevel, value: kVTQPModulationLevel_Default as CFNumber)
            }
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
        if codec == .h264 {
            if lowLatency {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_EnableLTR, value: kCFBooleanFalse)
            }
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        }
        if Self.shouldApplyDataRateLimits(lowLatency: lowLatency, fastLAN: isFastLANMode) {
            let limitStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits(bitrateMbps: bitrateMbps))
            if limitStatus != noErr {
                logger.warning("DataRateLimits rejected (\(limitStatus)); keyframe bursts are unbounded on this encoder config")
            }
        }
        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        guard prepareStatus == noErr else {
            logger.error("Hardware encoder preparation failed (\(colorProfile.rawValue)): \(prepareStatus)")
            return false
        }
        return true
    }
    
    /// Report a submission error to this frame's owner, after releasing the
    /// session lock. An error from a retired capture must not restart its successor.
    func encode(_ sampleBuffer: CMSampleBuffer, onError: (String) -> Void = { _ in }) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        var failureMessage: String?
        sessionLock.lock()
        defer {
            sessionLock.unlock()
            if let failureMessage { onError(failureMessage) }
        }

        // Auto-reconfigure if the incoming frame resolution doesn't match the
        // encoder session. This happens when ScreenCaptureManager starts capture
        // at a different size than the encoder's initial placeholder (e.g. the
        // encoder was pre-created at 1920x1080 but the actual Retina capture is
        // 2880x1800).
        let pendingRebuild = keyframeLock.withLock { needsSessionRebuild }
        let frameWidth = CVPixelBufferGetWidth(imageBuffer)
        let frameHeight = CVPixelBufferGetHeight(imageBuffer)
        if pendingRebuild || frameWidth != currentWidth || frameHeight != currentHeight {
            if !pendingRebuild, let failed = failedAutomaticDimensions,
               failed.width == frameWidth, failed.height == frameHeight { return }
            guard setup(width: frameWidth, height: frameHeight, codec: currentCodec,
                        bitrateMbps: currentBitrateMbps, fps: currentFps, quality: currentQuality,
                        allowDimensionFallback: allowAutomaticFallback,
                        colorProfile: currentColorProfile,
                        colorSpaceMode: currentColorSpaceMode) else {
                if !pendingRebuild { failedAutomaticDimensions = (frameWidth, frameHeight) }
                failureMessage = "Hardware encoding is unavailable at \(frameWidth)x\(frameHeight). Restore the previous resolution or choose a smaller capture size."
                return
            }
        }

        guard let session = session else { return }
        
        let presentationTimestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        
        // The low-latency rate controller uses an infinite GOP. Force periodic
        // IDRs explicitly so recovery is bounded even when interval keys are ignored.
        let elapsed = CMTimeGetSeconds(CMTimeSubtract(presentationTimestamp, lastKeyframeTimestamp))
        let periodicKeyFrame = !lastKeyframeTimestamp.isValid || !elapsed.isFinite
            || elapsed < 0 || elapsed >= keyframeIntervalSeconds
        let shouldForceKeyFrame = keyframeLock.withLock {
            outputRecovery.shouldForce(periodic: periodicKeyFrame, at: ProcessInfo.processInfo.systemUptime)
        }
        
        var frameProperties: CFDictionary? = nil
        if shouldForceKeyFrame {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            logger.debug("🔑 Encoding forced keyframe NOW")
        }
        
        var flags: VTEncodeInfoFlags = []
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: imageBuffer,
            presentationTimeStamp: presentationTimestamp,
            duration: duration,
            frameProperties: frameProperties,
            sourceFrameRefcon: nil,
            infoFlagsOut: &flags
        )
        if status == noErr, !flags.contains(.frameDropped) {
            lastSubmissionFailure = nil
            if shouldForceKeyFrame { lastKeyframeTimestamp = presentationTimestamp }
        } else {
            discardInvalidOutput(status == noErr ? .dropped : .encodeError, status: status)
            if Self.isFatalSessionError(status) {
                logger.warning("Fatal VideoToolbox submission error (\(status)) — rebuilding encoder session")
                if !rebuildCurrentSessionLocked() {
                    lastSubmissionFailure = nil
                    failureMessage = "Hardware video encoder session invalidated (\(status)). Retrying stream."
                }
            } else if status != noErr, lastSubmissionFailure != status {
                lastSubmissionFailure = status
                failureMessage = "Hardware video encoding failed (\(status)). Restore the capture settings or retry the stream."
            }
        }
    }
    
    /// Update encoder parameters in-place without recreating the VTCompressionSession.
    /// VTSessionSetProperty supports live changes to bitrate, quality, and FPS.
    /// Returns true if all properties were set successfully.
    @discardableResult
    func updateLiveParameters(bitrateMbps: Int? = nil, fps: Int? = nil, quality: Float? = nil, keyframeIntervalSeconds: Double? = nil) -> Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }

        guard let session = session else {
            logger.warning("updateLiveParameters: no active session")
            return false
        }
        
        var allOk = true
        
        if let bps = bitrateMbps, bps != currentBitrateMbps {
            guard (1...1_000).contains(bps) else { return false }
            let avgBitRate = bps * 1_000_000
            let s1 = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: avgBitRate as CFNumber)
            let s2: OSStatus = Self.shouldApplyDataRateLimits(lowLatency: usingLowLatencyRateControl, fastLAN: isFastLANMode)
                ? VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits(bitrateMbps: bps))
                : noErr
            
            if s1 == noErr && s2 == noErr {
                currentBitrateMbps = bps
                logger.info("Live update: bitrate → \(bps) Mbps")
            } else {
                logger.warning("Live update bitrate failed: avg=\(s1), limit=\(s2)")
                allOk = false
            }
        }
        
        if let newFps = fps, newFps != currentFps {
            guard (1...240).contains(newFps) else { return false }
            let s = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: newFps as CFNumber)
            if s == noErr {
                currentFps = newFps
                logger.info("Live update: fps → \(newFps)")
            } else {
                logger.warning("Live update fps failed: \(s)")
                allOk = false
            }
        }
        
        if let q = quality, q != currentQuality {
            guard q.isFinite, (0...1).contains(q) else { return false }
            let s: OSStatus = usingLowLatencyRateControl
                ? VTSessionSetProperty(
                    session,
                    key: kVTCompressionPropertyKey_MaxAllowedFrameQP,
                    value: Self.maxAllowedFrameQP(forQuality: q, fastLAN: isFastLANMode) as CFNumber
                )
                : VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: q as CFNumber)
            if s == noErr {
                currentQuality = q
                logger.info("Live update: quality → \(q)")
            } else {
                logger.warning("Live update quality failed: \(s)")
                allOk = false
            }
        }
        
        if let kfi = keyframeIntervalSeconds {
            guard kfi.isFinite, (0.1...300).contains(kfi) else { return false }
            self.keyframeIntervalSeconds = kfi
            let s1 = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: kfi as CFNumber)
            let s2 = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: Int(Int32.max) as CFNumber)
            if s1 == noErr && s2 == noErr {
                logger.info("Live update: keyframe interval → \(kfi)s")
            } else {
                logger.warning("Live update keyframe interval failed: \(s1)/\(s2)")
                allOk = false
            }
        }
        
        return allOk
    }
    
    /// DataRateLimits pair bounding bursts to ~1.5x the average bitrate over a
    /// 100ms window, so a keyframe is small enough to serialize onto the wire
    /// within a frame interval. With no retransmit, a multi-MB keyframe spends
    /// 100ms+ in flight and a single lost fragment discards the whole frame;
    /// keeping keyframes near the per-window budget trades a softer IDR for a
    /// stream that survives the uplink. VideoToolbox reads the array as
    /// alternating [bytes, seconds] CFNumbers and accepts fractional seconds;
    /// callers check the VTSessionSetProperty status since support varies by
    /// codec and OS version.
    private func dataRateLimits(bitrateMbps: Int) -> CFArray {
        if let ceiling = keyframeCeilingBytes {
            // Fast LAN: bound the keyframe burst to the receiver's fragment cap.
            // A keyframe is emitted within one frame interval (< 0.1s), so this
            // caps the keyframe size directly. The implied rate (ceiling / 0.1s)
            // sits far above the average bitrate, leaving P-frames unaffected.
            return [NSNumber(value: ceiling), NSNumber(value: 0.1)] as CFArray
        }
        let bytesPerSecond = (bitrateMbps * 1_000_000) / 8
        let windowSeconds = 0.1
        let burstBytes = Int(Double(bytesPerSecond) * 1.5 * windowSeconds)
        return [NSNumber(value: burstBytes), NSNumber(value: windowSeconds)] as CFArray
    }

    /// Set the Fast LAN keyframe byte ceiling (nil means resilient mode).
    /// In low-latency rate control, omit DataRateLimits completely and instead
    /// adjust MaxAllowedFrameQP to the Fast LAN quality floor. In standard
    /// real-time mode (e.g. HEVC Main42210), re-apply DataRateLimits live.
    func setFastLAN(keyframeCeilingBytes: Int?) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        let nextFastLAN = keyframeCeilingBytes != nil
        guard keyframeCeilingBytes != self.keyframeCeilingBytes || nextFastLAN != self.isFastLANMode else { return }
        self.keyframeCeilingBytes = keyframeCeilingBytes
        self.isFastLANMode = nextFastLAN
        guard let session = session else { return }
        if usingLowLatencyRateControl {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_MaxAllowedFrameQP,
                value: Self.maxAllowedFrameQP(forQuality: currentQuality, fastLAN: nextFastLAN) as CFNumber
            )
            // Ensure no stale DataRateLimits remain active under low-latency mode.
            _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [] as CFArray)
            return
        }
        let value = dataRateLimits(bitrateMbps: currentBitrateMbps)
        let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: value)
        if status != noErr {
            logger.warning("Live DataRateLimits update failed: \(status)")
        }
    }
    
    /// Drain only at the transition to tiles. The previous video picture must
    /// get its sequence number before the first dependent patch is sent.
    func flushPendingFrames() -> Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let session else { return true }
        return VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) == noErr
    }

    /// VideoToolbox error codes indicating the hardware session was invalidated
    /// (for example, by system sleep/wake or GPU power-down) and must be rebuilt.
    static func isFatalSessionError(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr
            || status == kVTVideoEncoderMalfunctionErr
            || status == kVTVideoEncoderNotAvailableNowErr
    }

    private func rebuildCurrentSessionLocked() -> Bool {
        guard currentWidth > 0, currentHeight > 0 else { return false }
        return setup(
            width: currentWidth, height: currentHeight, codec: currentCodec,
            bitrateMbps: currentBitrateMbps, fps: currentFps, quality: currentQuality,
            allowDimensionFallback: allowAutomaticFallback,
            colorProfile: currentColorProfile,
            colorSpaceMode: currentColorSpaceMode
        )
    }

    /// Rebuild a hardware session invalidated asynchronously in VideoToolbox.
    /// Runs off the VT callback thread so `sessionLock` is never acquired inside
    /// `compressionCallback`.
    @discardableResult
    func rebuildAfterFatalError(status: OSStatus) -> Bool {
        sessionLock.lock()
        let shouldRebuild = keyframeLock.withLock { needsSessionRebuild }
        guard shouldRebuild, session != nil else {
            sessionLock.unlock()
            return false
        }
        let rebuilt = rebuildCurrentSessionLocked()
        if !rebuilt, let broken = session {
            VTCompressionSessionInvalidate(broken)
            session = nil
            hardwareAccelerated = false
        }
        sessionLock.unlock()
        if rebuilt {
            logger.info("Rebuilt hardware video encoder session after fatal VideoToolbox error (\(status))")
        } else {
            logger.error("Failed to rebuild hardware video encoder after fatal error (\(status)) — requesting capture recovery")
            onFatalSessionError?(status)
        }
        return rebuilt
    }

    /// Handle a non-zero status delivered to `compressionCallback`. Never takes
    /// `sessionLock` synchronously so VT callbacks cannot deadlock.
    func handleAsyncCompressionStatus(_ status: OSStatus) {
        discardInvalidOutput(.encodeError, status: status)
        guard Self.isFatalSessionError(status) else { return }
        let shouldDispatch = keyframeLock.withLock { () -> Bool in
            needsSessionRebuild = true
            guard !rebuildNotified else { return false }
            rebuildNotified = true
            return true
        }
        guard shouldDispatch else { return }
        logger.warning("Fatal async VideoToolbox callback error (\(status)) — scheduling encoder rebuild")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.rebuildAfterFatalError(status: status)
        }
    }

    /// Attempt a non-blocking synchronous invalidation (used on pre-sleep so
    /// `IOAllowPowerChange` is never blocked if VideoToolbox is mid-encode).
    @discardableResult
    func tryInvalidateNow() -> Bool {
        guard sessionLock.try() else { return false }
        defer { sessionLock.unlock() }
        if let session = session {
            VTCompressionSessionInvalidate(session)
            self.session = nil
        }
        hardwareAccelerated = false
        lastKeyframeTimestamp = .invalid
        keyframeLock.withLock {
            outputRecovery = VideoOutputRecovery()
            needsSessionRebuild = false
            rebuildNotified = false
        }
        return true
    }

    func invalidate() {
        sessionLock.lock()
        defer { sessionLock.unlock() }

        if let session = session {
            VTCompressionSessionInvalidate(session)
            self.session = nil
        }
        hardwareAccelerated = false
        lastKeyframeTimestamp = .invalid
        keyframeLock.withLock {
            outputRecovery = VideoOutputRecovery()
            needsSessionRebuild = false
            rebuildNotified = false
        }
    }
    
    func forceKeyFrame() {
        keyframeLock.withLock { outputRecovery.request() }
    }

    /// Keep idle and tile paths feeding the encoder while a repair is pending.
    var hasPendingForceKeyFrame: Bool {
        keyframeLock.withLock { outputRecovery.pending }
    }

    private func discardInvalidOutput(_ reason: VideoOutputRecovery.Failure, status: OSStatus = noErr) {
        let totals = keyframeLock.withLock {
            outputRecovery.failed(reason, at: ProcessInfo.processInfo.systemUptime)
        }
        if let totals {
            logger.warning("Encoder output rejected: \(reason.rawValue, privacy: .public) status=\(status) session rejects=\(totals.rejected) withheld deltas=\(totals.withheld)")
        }
    }
    
    private let compressionCallback: VTCompressionOutputCallback = { refcon, _, status, flags, sample in
        guard let refcon else { return }
        let encoder = Unmanaged<VideoEncoder>.fromOpaque(refcon).takeUnretainedValue()
        guard status == noErr else {
            encoder.handleAsyncCompressionStatus(status)
            return
        }
        guard !flags.contains(.frameDropped) else {
            encoder.discardInvalidOutput(.dropped)
            return
        }
        guard let sample,
              let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else {
            encoder.discardInvalidOutput(.missingSample)
            return
        }
        let codec: LocalCastConfiguration.Codec
        switch CMFormatDescriptionGetMediaSubType(format) {
        case kCMVideoCodecType_H264: codec = .h264
        case kCMVideoCodecType_HEVC: codec = .hevc
        default: encoder.discardInvalidOutput(.unsupportedCodec); return
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let sync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        let sets = sync ? VideoEncoder.extractParameterSets(from: format, codec: codec) : []
        guard let sets,
              let packet = VideoEncoder.packet(block: block, codec: codec, isKeyFrame: sync,
                                               parameterSets: sets, lengthPrefixed: encoder.useLengthPrefixedVideo) else {
            // Never forward a partial slice. A following P-picture may depend on it.
            encoder.discardInvalidOutput(.invalidPacket)
            return
        }
        let deliver = encoder.keyframeLock.withLock { encoder.outputRecovery.accept(sync: sync) }
        guard deliver else { return }
        encoder.delegate?.videoEncoder(encoder, didOutput: packet, isKeyFrame: sync,
                                        timestamp: CMSampleBufferGetPresentationTimeStamp(sample))
    }

    /// Assemble directly into the final packet. Core Media may spread a single
    /// picture over several memory blocks, even across a NAL length prefix.
    static func packet(block: CMBlockBuffer, codec: LocalCastConfiguration.Codec, isKeyFrame: Bool,
                       parameterSets: [Data], lengthPrefixed: Bool) -> Data? {
        let count = CMBlockBufferGetDataLength(block)
        guard count > 0, parameterSets.allSatisfy({ (1...65_536).contains($0.count) }) else { return nil }
        let header = lengthPrefixed ? VideoAccessUnit.header(codec: codec, isKeyFrame: isKeyFrame) : []
        var packet = Data(capacity: header.count + parameterSets.reduce(count) { $0 + $1.count + 4 })
        packet.append(contentsOf: header)
        for set in parameterSets {
            var length = UInt32(set.count).bigEndian
            withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
            packet.append(set)
        }
        let body = packet.count
        packet.count += count
        let valid = packet.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
            guard let base = bytes.baseAddress,
                  CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: base + body) == noErr,
                  let nals = VideoAccessUnit.lengthRanges(UnsafeRawBufferPointer(bytes), start: header.count,
                                                          codec: codec, sync: isKeyFrame) else { return false }
            if !lengthPrefixed {
                // Legacy peers expect four-byte Annex B start codes, in place
                // of the same-sized AVCC/HVCC length field.
                for nal in nals {
                    var startCode = UInt32(1).bigEndian
                    (base + (nal.lowerBound - 4)).copyMemory(from: &startCode, byteCount: 4)
                }
            }
            return true
        }
        return valid ? packet : nil
    }

    private static func extractParameterSets(from format: CMFormatDescription,
                                             codec: LocalCastConfiguration.Codec) -> [Data]? {
        let getSet = codec == .hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
                                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
        var count = 0
        var lengthSize: Int32 = 0
        guard getSet(format, 0, nil, nil, &count, &lengthSize) == noErr,
              lengthSize == 4, count > 0 else { return nil }
        var sets = [Data]()
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard getSet(format, index, &pointer, &size, nil, nil) == noErr,
                  let pointer, (1...65_536).contains(size) else { return nil }
            sets.append(Data(bytes: pointer, count: size))
        }
        return sets
    }
}
