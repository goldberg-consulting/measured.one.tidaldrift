import CoreMedia
import CoreVideo
import Network
import VideoToolbox
import XCTest
@testable import TidalDrift

final class StreamingSharpnessTests: XCTestCase {

    // MARK: - Slice 1: Capture interval, low-latency QP mapping, decoder continuity

    func test_screenCaptureFrameInterval_isNinetyPercentOfTargetPeriod() {
        for fps in [30, 60, 120] {
            let interval = ScreenCaptureManager.frameInterval(for: fps)
            XCTAssertEqual(CMTimeGetSeconds(interval), 0.9 / Double(fps), accuracy: 0.00001)
        }
    }

    func test_encoderMaxAllowedFrameQP_isMonotonicAndClampsUnsafeInputs() {
        XCTAssertEqual(VideoEncoder.maxAllowedFrameQP(forQuality: 1.0), 30)
        XCTAssertEqual(VideoEncoder.maxAllowedFrameQP(forQuality: 0.0), 48)
        XCTAssertLessThan(
            VideoEncoder.maxAllowedFrameQP(forQuality: 0.92),
            VideoEncoder.maxAllowedFrameQP(forQuality: 0.55)
        )
        XCTAssertEqual(VideoEncoder.maxAllowedFrameQP(forQuality: 5.0), 30)
        XCTAssertEqual(VideoEncoder.maxAllowedFrameQP(forQuality: -2.0), 48)
        XCTAssertEqual(
            VideoEncoder.maxAllowedFrameQP(forQuality: .nan),
            VideoEncoder.maxAllowedFrameQP(forQuality: 0.8)
        )
    }

    func test_streamingTuning_usesLongSafetyNetGOP() {
        let tuning = StreamingTuning()
        tuning.quality = 0.0
        XCTAssertEqual(tuning.effectiveKeyframeInterval, 15.0, accuracy: 0.001)
        tuning.quality = 1.0
        XCTAssertEqual(tuning.effectiveKeyframeInterval, 60.0, accuracy: 0.001)
    }

    func test_hardwareEncoder_liveQualityUpdateSucceedsInLowLatencyMode() throws {
        let encoder = VideoEncoder()
        defer { encoder.invalidate() }
        guard encoder.setup(width: 640, height: 360, codec: .hevc, bitrateMbps: 20, fps: 60, quality: 0.80) else {
            throw XCTSkip("Hardware HEVC encoder unavailable in this test environment.")
        }
        XCTAssertTrue(encoder.updateLiveParameters(quality: 0.92))
        XCTAssertTrue(encoder.updateLiveParameters(bitrateMbps: 40))
        XCTAssertTrue(encoder.updateLiveParameters(keyframeIntervalSeconds: 30.0))
    }

    func test_videoDecoder_awaitRandomAccessKeepsSessionAliveAndResumesOnNextIDR() throws {
        let encoder = VideoEncoder()
        let decoder = VideoDecoder()
        let collector = PacketCollector()
        encoder.delegate = collector
        decoder.delegate = collector
        defer { encoder.invalidate(); decoder.invalidate() }

        guard encoder.setup(width: 320, height: 240, codec: .h264, bitrateMbps: 5, fps: 60) else {
            throw XCTSkip("Hardware H.264 encoder unavailable in this test environment.")
        }

        // Encode IDR #1, delta #2, then forced IDR #3.
        let sample = try makeNV12SampleBuffer(width: 320, height: 240, ptsValue: 0)
        encoder.encode(sample)
        encoder.encode(try makeNV12SampleBuffer(width: 320, height: 240, ptsValue: 1))
        encoder.forceKeyFrame()
        encoder.encode(try makeNV12SampleBuffer(width: 320, height: 240, ptsValue: 2))
        XCTAssertTrue(encoder.flushPendingFrames())
        XCTAssertGreaterThanOrEqual(collector.packets.count, 3)

        // Decode IDR #1 -> session becomes hardware-accelerated and live.
        decoder.decode(collector.packets[0].data)
        decoder.waitForAsynchronousFrames()
        XCTAssertEqual(collector.decodedCount, 1)
        XCTAssertTrue(decoder.isHardwareAccelerated)
        XCTAssertFalse(decoder.waitingForKeyframe)

        // Simulate sequence gap: awaitRandomAccess keeps hardware session alive
        // while dropping deltas until the next sync picture arrives.
        decoder.awaitRandomAccess()
        XCTAssertTrue(decoder.waitingForKeyframe)
        XCTAssertTrue(decoder.isHardwareAccelerated, "Session should stay warm across packet-loss gaps")

        if !collector.packets[1].isKeyFrame {
            decoder.decode(collector.packets[1].data)
            decoder.waitForAsynchronousFrames()
            XCTAssertEqual(collector.decodedCount, 1, "Delta must be ignored while awaiting IDR")
        }

        let nextIDR = try XCTUnwrap(collector.packets.dropFirst(1).first(where: \.isKeyFrame))
        decoder.decode(nextIDR.data)
        decoder.waitForAsynchronousFrames()
        XCTAssertEqual(collector.decodedCount, 2)
        XCTAssertFalse(decoder.waitingForKeyframe)
    }

    // MARK: - Slice 2: FEC default policy

    func test_defaultConfiguration_enablesFECForWiFiResilience() {
        let config = LocalCastConfiguration()
        XCTAssertTrue(config.forwardErrorCorrection)
        XCTAssertFalse(config.matchViewerDisplay)
    }

    // MARK: - Slice 3: Metal scaling selection & 1:1 logical window sizing

    func test_metalScalingMode_selectsExactLanczosAndBicubicByRatio() {
        XCTAssertEqual(
            MetalScalingMode.choose(source: CGSize(width: 2560, height: 1440),
                                    fittedDest: CGSize(width: 2560, height: 1440)),
            .exact1to1
        )
        XCTAssertEqual(
            MetalScalingMode.choose(source: CGSize(width: 5120, height: 2880),
                                    fittedDest: CGSize(width: 2560, height: 1440)),
            .lanczosDownscale
        )
        XCTAssertEqual(
            MetalScalingMode.choose(source: CGSize(width: 1920, height: 1080),
                                    fittedDest: CGSize(width: 2560, height: 1440)),
            .bicubicUpscale
        )
        XCTAssertEqual(MemoryLayout<MetalScalingUniforms>.stride, 24)
        let exact = MetalScalingUniforms(source: CGSize(width: 1920, height: 1080),
                                         fittedDest: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(exact.sharpenStrength, 0)
    }

    func test_initialWindowSize_mapsRetinaPixelsOneToOneWhenFittingScreen() {
        // 2560x1440 physical pixels on a 2x Retina display -> 1280x720 points = exact 1:1 pixels.
        let retinaVisible = CGRect(x: 0, y: 0, width: 1728, height: 1080)
        let size = LocalCastViewerWindowController.initialWindowSize(
            remotePixels: CGSize(width: 2560, height: 1440),
            backingScaleFactor: 2.0,
            visibleFrame: retinaVisible
        )
        XCTAssertEqual(size.width, 1280)
        XCTAssertEqual(size.height, 720)

        // 5K host (5120x2880 = 2560x1440 points at 2x) clamps cleanly to 85% of visible frame.
        let clamped = LocalCastViewerWindowController.initialWindowSize(
            remotePixels: CGSize(width: 5120, height: 2880),
            backingScaleFactor: 2.0,
            visibleFrame: retinaVisible
        )
        XCTAssertLessThanOrEqual(clamped.width, retinaVisible.width * 0.85 + 1)
        XCTAssertLessThanOrEqual(clamped.height, retinaVisible.height * 0.85 + 1)
        XCTAssertEqual(clamped.width / clamped.height, 16.0 / 9.0, accuracy: 0.01)
    }

    // MARK: - Slice 4: ViewerDisplayProfile, VirtualDisplaySpec & HostAccess

    func test_viewerDisplayProfile_sanitizesBoundsAndRejectsInvalidPayloads() {
        let oversized = ViewerDisplayProfile(
            pixelWidth: 9999, pixelHeight: 5555, scaleFactor: 2.0, maxRefreshRate: 240,
            supportsHEVCMain10: true, supportsHEVCMain42210: false
        )
        let clean = oversized.sanitized
        XCTAssertEqual(clean?.pixelWidth, 6144)
        XCTAssertEqual(clean?.pixelHeight, 3456)
        XCTAssertEqual(clean?.maxRefreshRate, 120)

        let tiny = ViewerDisplayProfile(
            pixelWidth: 320, pixelHeight: 240, scaleFactor: 2.0, maxRefreshRate: 60,
            supportsHEVCMain10: true, supportsHEVCMain42210: false
        )
        XCTAssertNil(tiny.sanitized)

        let nonFinite = ViewerDisplayProfile(
            pixelWidth: 2560, pixelHeight: 1440, scaleFactor: .nan, maxRefreshRate: 60,
            supportsHEVCMain10: true, supportsHEVCMain42210: false
        )
        XCTAssertNil(nonFinite.sanitized)
    }

    func test_virtualDisplaySpec_derivesHiDPIAndAspectProportionalPhysicalSize() {
        let macBook = ViewerDisplayProfile(
            pixelWidth: 3024, pixelHeight: 1964, scaleFactor: 2.0, maxRefreshRate: 120,
            supportsHEVCMain10: true, supportsHEVCMain42210: false
        )
        let spec = VirtualDisplaySpec(profile: macBook)
        XCTAssertEqual(spec.pixelsWide, 3024)
        XCTAssertEqual(spec.pixelsHigh, 1964)
        XCTAssertEqual(spec.refreshRate, 120)
        XCTAssertTrue(spec.hiDPI)
        XCTAssertEqual(
            spec.sizeInMillimeters.width / spec.sizeInMillimeters.height,
            3024.0 / 1964.0,
            accuracy: 0.02
        )

        let nonRetina = ViewerDisplayProfile(
            pixelWidth: 1920, pixelHeight: 1080, scaleFactor: 1.0, maxRefreshRate: 60,
            supportsHEVCMain10: false, supportsHEVCMain42210: false
        )
        XCTAssertFalse(VirtualDisplaySpec(profile: nonRetina).hiDPI)
    }

    func test_hostSession_acceptsDisplayProfileOnlyWhenAuthenticatedAndClearsOnDisconnect() throws {
        XCTAssertFalse(HostAccess.pairing.allows(.displayProfile, authenticated: false))
        XCTAssertFalse(HostAccess.viewOnly.allows(.displayProfile, authenticated: false))
        XCTAssertFalse(HostAccess.authenticated.allows(.displayProfile, authenticated: false))
        XCTAssertTrue(HostAccess.authenticated.allows(.displayProfile, authenticated: true))

        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5904)
        let host = NoCaptureHost(configuration: LocalCastConfiguration(), password: "test-password")
        host.isRunning = true
        host.lastUserActivityDeclaration = .distantFuture
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        host.setActiveClient(endpoint: endpoint, connection: nil)

        let profile = ViewerDisplayProfile(
            pixelWidth: 2560, pixelHeight: 1600, scaleFactor: 2.0, maxRefreshRate: 120,
            supportsHEVCMain10: true, supportsHEVCMain42210: false
        )
        let payload = try JSONEncoder().encode(profile)
        let packet = LocalCastPacket(type: .displayProfile, sequenceNumber: 1, timestamp: 10, payload: payload)

        host.udpTransport(host.transport, didReceivePacket: packet, wasAuthenticated: false, from: endpoint)
        XCTAssertNil(host.viewerDisplayProfile)

        host.udpTransport(host.transport, didReceivePacket: packet, wasAuthenticated: true, from: endpoint)
        XCTAssertEqual(host.viewerDisplayProfile, profile)

        let bye = LocalCastPacket(type: .disconnect, sequenceNumber: 2, timestamp: 11, payload: Data())
        host.udpTransport(host.transport, didReceivePacket: bye, wasAuthenticated: true, from: endpoint)
        XCTAssertNil(host.viewerDisplayProfile)
    }

    // MARK: - Helpers

    private final class NoCaptureHost: HostSession {
        override func beginCaptureForClient() {}
    }

    private final class PacketCollector: VideoEncoderDelegate, VideoDecoderDelegate {
        var packets: [(data: Data, isKeyFrame: Bool)] = []
        var decodedCount = 0
        func videoEncoder(_ encoder: VideoEncoder, didOutput packet: Data, isKeyFrame: Bool, timestamp: CMTime) {
            packets.append((packet, isKeyFrame))
        }
        func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer) {
            decodedCount += 1
        }
    }

    private func makeNV12SampleBuffer(width: Int, height: Int, ptsValue: Int64) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        XCTAssertEqual(
            CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                attributes as CFDictionary, &buffer),
            kCVReturnSuccess
        )
        let pixelBuffer = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        for plane in 0..<CVPixelBufferGetPlaneCount(pixelBuffer) {
            if let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) {
                memset(base, 128, CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
                       * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane))
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        var description: CMVideoFormatDescription?
        XCTAssertEqual(
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                         imageBuffer: pixelBuffer,
                                                         formatDescriptionOut: &description),
            noErr
        )
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: ptsValue, timescale: 60),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        XCTAssertEqual(
            CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                     imageBuffer: pixelBuffer,
                                                     formatDescription: try XCTUnwrap(description),
                                                     sampleTiming: &timing,
                                                     sampleBufferOut: &sample),
            noErr
        )
        return try XCTUnwrap(sample)
    }
}
