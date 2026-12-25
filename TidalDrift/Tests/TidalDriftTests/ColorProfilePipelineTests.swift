import AppKit
import CoreMedia
import CoreVideo
import MetalKit
import Network
import VideoToolbox
import XCTest
@testable import TidalDrift

final class ColorProfilePipelineTests: XCTestCase {

    // MARK: - Negotiation & capture format selection

    func test_negotiation_respectsCodecModeAuthAndCapabilities() {
        let fullHost = VideoColorCapabilities(
            encodeMain10: true, encodeMain42210: true, decodeMain10: true, decodeMain42210: true
        )
        let main10Host = VideoColorCapabilities(
            encodeMain10: true, encodeMain42210: false, decodeMain10: true, decodeMain42210: false
        )
        let legacyHost = VideoColorCapabilities(
            encodeMain10: false, encodeMain42210: false, decodeMain10: false, decodeMain42210: false
        )
        let fullViewer = ViewerDisplayProfile(
            pixelWidth: 2560, pixelHeight: 1600, scaleFactor: 2.0, maxRefreshRate: 120,
            supportsHEVCMain10: true, supportsHEVCMain42210: true
        )
        let main10Viewer = ViewerDisplayProfile(
            pixelWidth: 2560, pixelHeight: 1600, scaleFactor: 2.0, maxRefreshRate: 120,
            supportsHEVCMain10: true, supportsHEVCMain42210: false
        )
        let sdrViewer = ViewerDisplayProfile(
            pixelWidth: 1920, pixelHeight: 1080, scaleFactor: 1.0, maxRefreshRate: 60,
            supportsHEVCMain10: false, supportsHEVCMain42210: false
        )

        // H.264, unauthenticated, legacy viewer, or standard8Bit always resolve to 8-bit 4:2:0.
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .h264, mode: .auto, hostCapabilities: fullHost,
            viewerProfile: fullViewer, viewerAuthenticated: true
        ), .sdr8Bit420)
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .auto, hostCapabilities: fullHost,
            viewerProfile: fullViewer, viewerAuthenticated: false
        ), .sdr8Bit420)
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .auto, hostCapabilities: fullHost,
            viewerProfile: nil, viewerAuthenticated: true
        ), .sdr8Bit420)
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .standard8Bit, hostCapabilities: fullHost,
            viewerProfile: fullViewer, viewerAuthenticated: true
        ), .sdr8Bit420)

        // Auto prefers low-latency zero-copy Main10 (10-bit 4:2:0) to preserve
        // EnableLowLatencyRateControl; explicit chroma42210Bit selects 10-bit 4:2:2
        // when both ends support it and steps down cleanly.
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .auto, hostCapabilities: fullHost,
            viewerProfile: fullViewer, viewerAuthenticated: true
        ), .hevc10Bit420)
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .chroma42210Bit, hostCapabilities: fullHost,
            viewerProfile: fullViewer, viewerAuthenticated: true
        ), .hevc10Bit422)
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .chroma42210Bit, hostCapabilities: fullHost,
            viewerProfile: main10Viewer, viewerAuthenticated: true
        ), .hevc10Bit420)
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .auto, hostCapabilities: main10Host,
            viewerProfile: fullViewer, viewerAuthenticated: true
        ), .hevc10Bit420)
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .auto, hostCapabilities: fullHost,
            viewerProfile: sdrViewer, viewerAuthenticated: true
        ), .sdr8Bit420)
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .auto, hostCapabilities: legacyHost,
            viewerProfile: fullViewer, viewerAuthenticated: true
        ), .sdr8Bit420)

        // HighColor10Bit caps at Main10 even when both sides support 4:2:2.
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .highColor10Bit, hostCapabilities: fullHost,
            viewerProfile: fullViewer, viewerAuthenticated: true
        ), .hevc10Bit420)
        XCTAssertEqual(VideoColorProfile.negotiate(
            codec: .hevc, mode: .highColor10Bit, hostCapabilities: fullHost,
            viewerProfile: sdrViewer, viewerAuthenticated: true
        ), .sdr8Bit420)
    }

    func test_preferredCapturePixelFormat_matchesProfileAndRegionMode() {
        XCTAssertEqual(
            VideoColorProfile.sdr8Bit420.preferredCapturePixelFormat(regionAware: false),
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        )
        XCTAssertEqual(
            VideoColorProfile.hevc10Bit420.preferredCapturePixelFormat(regionAware: false),
            kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        )
        XCTAssertEqual(
            VideoColorProfile.hevc10Bit422.preferredCapturePixelFormat(regionAware: false),
            kCVPixelFormatType_32BGRA
        )
        for profile in VideoColorProfile.allCases {
            XCTAssertEqual(
                profile.preferredCapturePixelFormat(regionAware: true),
                kCVPixelFormatType_32BGRA
            )
        }
    }

    func test_hostSession_negotiatesColorProfileFromAuthenticatedDisplayProfile() throws {
        var config = LocalCastConfiguration()
        config.codec = .hevc
        config.colorMode = .auto
        let host = NoCaptureHost(configuration: config, password: "test-password")
        host.isRunning = true
        host.lastUserActivityDeclaration = .distantFuture
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5904)
        host.setActiveClient(endpoint: endpoint, connection: nil)

        // Before viewer display profile arrives, fall back to 8-bit 4:2:0.
        XCTAssertEqual(host.effectiveColorProfile, .sdr8Bit420)

        let viewer = ViewerDisplayProfile(
            pixelWidth: 2560, pixelHeight: 1600, scaleFactor: 2.0, maxRefreshRate: 120,
            supportsHEVCMain10: true, supportsHEVCMain42210: true
        )
        let payload = try JSONEncoder().encode(viewer)
        let packet = LocalCastPacket(type: .displayProfile, sequenceNumber: 1, timestamp: 10, payload: payload)
        host.udpTransport(host.transport, didReceivePacket: packet, wasAuthenticated: true, from: endpoint)

        let expected = VideoColorProfile.negotiate(
            codec: .hevc, mode: .auto,
            hostCapabilities: .current,
            viewerProfile: viewer,
            viewerAuthenticated: true
        )
        XCTAssertEqual(host.effectiveColorProfile, expected)
    }

    // MARK: - 10-bit VideoColorConversion

    func test_colorConversion_10BitFullAndVideoRange_preservesBlackWhiteAndNeutral() {
        let fullFormats: [OSType] = [
            kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        ]
        let videoFormats: [OSType] = [
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        ]
        let maxUnorm: Float = 65_535.0
        let neutralChroma = Float(512 << 6) / maxUnorm

        for format in fullFormats {
            XCTAssertFalse(VideoColorConversion.isVideoRange(format))
            XCTAssertTrue(VideoColorConversion.is10BitBiPlanar(format))
            XCTAssertTrue(VideoColorConversion.isBiPlanarYCbCr(format))
            let conversion = VideoColorConversion(pixelFormat: format)
            let black = conversion.rgb(y: 0, cb: neutralChroma, cr: neutralChroma)
            let white = conversion.rgb(y: Float(1023 << 6) / maxUnorm, cb: neutralChroma, cr: neutralChroma)
            for channel in 0..<3 {
                XCTAssertEqual(black[channel], 0, accuracy: 0.0001)
                XCTAssertEqual(white[channel], 1, accuracy: 0.0001)
            }
        }

        for format in videoFormats {
            XCTAssertTrue(VideoColorConversion.isVideoRange(format))
            XCTAssertTrue(VideoColorConversion.is10BitBiPlanar(format))
            XCTAssertTrue(VideoColorConversion.isBiPlanarYCbCr(format))
            let conversion = VideoColorConversion(pixelFormat: format)
            let black = conversion.rgb(y: Float(64 << 6) / maxUnorm, cb: neutralChroma, cr: neutralChroma)
            let white = conversion.rgb(y: Float(940 << 6) / maxUnorm, cb: neutralChroma, cr: neutralChroma)
            for channel in 0..<3 {
                XCTAssertEqual(black[channel], 0, accuracy: 0.0001)
                XCTAssertEqual(white[channel], 1, accuracy: 0.0001)
            }
        }

        XCTAssertFalse(VideoColorConversion.isBiPlanarYCbCr(kCVPixelFormatType_32BGRA))
        XCTAssertFalse(VideoColorConversion.is10BitBiPlanar(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
    }

    // MARK: - Hardware HEVC Main / Main10 / Main42210 encode -> decode -> Metal round-trips

    @MainActor
    func test_hardwareRoundTrip_hevcMain_main10_and_main42210_intoMetalTextures() throws {
        let requireHW = ProcessInfo.processInfo.environment["LOCALCAST_REQUIRE_HARDWARE_TESTS"] == "1"
        guard let device = MTLCreateSystemDefaultDevice() else {
            if requireHW { return XCTFail("Release hardware must provide a Metal device.") }
            throw XCTSkip("Metal device unavailable.")
        }
        let caps = VideoColorCapabilities.current
        if requireHW {
            XCTAssertTrue(caps.encodeMain10, "Apple Silicon must support HEVC Main10 hardware encode")
            XCTAssertTrue(caps.decodeMain10, "Apple Silicon must support HEVC Main10 hardware decode")
        }

        struct Case {
            let profile: VideoColorProfile
            let inputFormat: OSType
            let expectedDecodedFormat: OSType
            let expectedChromaHeight: Int
            let supported: Bool
        }

        let width = 320
        let height = 240
        let cases: [Case] = [
            Case(
                profile: .sdr8Bit420,
                inputFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                expectedDecodedFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                expectedChromaHeight: height / 2,
                supported: VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
            ),
            Case(
                profile: .hevc10Bit420,
                inputFormat: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                expectedDecodedFormat: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                expectedChromaHeight: height / 2,
                supported: caps.encodeMain10 && caps.decodeMain10
            ),
            Case(
                profile: .hevc10Bit422,
                inputFormat: kCVPixelFormatType_32BGRA,
                expectedDecodedFormat: kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                expectedChromaHeight: height,
                supported: caps.encodeMain42210 && caps.decodeMain42210
            )
        ]

        let viewFormats: [MTLPixelFormat] = [.bgra8Unorm, .bgr10a2Unorm]
        for testCase in cases {
            guard testCase.supported else { continue }
            let encoder = VideoEncoder()
            let decoder = VideoDecoder()
            let collector = DecodeCollector()
            encoder.delegate = collector
            decoder.delegate = collector
            decoder.onError = { message in XCTFail("Decoder error (\(testCase.profile.rawValue)): \(message)") }
            defer { encoder.invalidate(); decoder.invalidate() }

            XCTAssertTrue(
                encoder.setup(
                    width: width, height: height, codec: .hevc,
                    bitrateMbps: 10, fps: 60, quality: 0.9,
                    allowDimensionFallback: false, colorProfile: testCase.profile
                ),
                "Encoder setup failed for \(testCase.profile.rawValue)"
            )
            XCTAssertTrue(encoder.isHardwareAccelerated)
            XCTAssertEqual(encoder.codecName, "HEVC")
            XCTAssertEqual(encoder.activeColorProfile, testCase.profile)

            let sample = try makeSampleBuffer(width: width, height: height, pixelFormat: testCase.inputFormat)
            encoder.encode(sample) { message in XCTFail("Encode failed: \(message)") }
            XCTAssertTrue(encoder.flushPendingFrames())
            let packet = try XCTUnwrap(collector.packets.first)
            decoder.decode(packet)
            decoder.waitForAsynchronousFrames()

            let decoded = try XCTUnwrap(collector.decodedBuffers.first, "Missing decoded frame for \(testCase.profile.rawValue)")
            XCTAssertTrue(decoder.isHardwareAccelerated)
            XCTAssertEqual(decoder.codecName, "HEVC")
            XCTAssertEqual(decoder.activeColorProfile, testCase.profile)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(decoded), testCase.expectedDecodedFormat)
            XCTAssertEqual(CVPixelBufferGetWidthOfPlane(decoded, 0), width)
            XCTAssertEqual(CVPixelBufferGetHeightOfPlane(decoded, 0), height)
            XCTAssertEqual(CVPixelBufferGetWidthOfPlane(decoded, 1), width / 2)
            XCTAssertEqual(CVPixelBufferGetHeightOfPlane(decoded, 1), testCase.expectedChromaHeight)

            for viewFormat in viewFormats {
                let view = MTKView(frame: CGRect(x: 0, y: 0, width: width, height: height), device: device)
                view.colorPixelFormat = viewFormat
                let renderer = try XCTUnwrap(MetalRenderer(mtkView: view))
                renderer.latencyMode = .low
                renderer.onRenderError = { message in
                    XCTFail("Metal render failed (\(testCase.profile.rawValue), \(viewFormat)): \(message)")
                }
                renderer.update(with: decoded, sequence: 1)
                XCTAssertEqual(renderer.currentBufferDepth, 1)
                renderer.draw(in: view)
                XCTAssertEqual(renderer.currentBufferDepth, 0)
                view.isPaused = true
            }
        }
    }

    @MainActor
    func test_liveMetalWindowPresents10BitAnd422OnBGR10A2View() async throws {
        guard ProcessInfo.processInfo.environment["LOCALCAST_REQUIRE_HARDWARE_TESTS"] == "1" else {
            throw XCTSkip("Run on a Mac with an unlocked display and LOCALCAST_REQUIRE_HARDWARE_TESTS=1.")
        }
        _ = NSApplication.shared
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let rect = NSRect(x: 0, y: 0, width: 320, height: 240)
        let view = MTKView(frame: rect, device: device)
        view.colorPixelFormat = .bgr10a2Unorm
        let renderer = try XCTUnwrap(MetalRenderer(mtkView: view))
        let window = NSWindow(contentRect: rect, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "TidalDrift 10-bit Metal test"
        window.contentView = view
        window.center()
        window.orderFrontRegardless()
        defer {
            renderer.onFramePresented = nil
            renderer.onRenderError = nil
            view.isPaused = true
            window.close()
        }
        renderer.onRenderError = { message in XCTFail("10-bit presentation failed: \(message)") }

        let formats: [(String, OSType)] = [
            ("NV12 8-bit", kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
            ("P010 10-bit 4:2:0", kCVPixelFormatType_420YpCbCr10BiPlanarFullRange),
            ("P210 10-bit 4:2:2", kCVPixelFormatType_422YpCbCr10BiPlanarFullRange)
        ]
        for (index, entry) in formats.enumerated() {
            if index > 0 { renderer.rebuildPresentation() }
            let shown = expectation(description: "Display \(entry.0)")
            renderer.onFramePresented = { shown.fulfill() }
            let sample = try makeSampleBuffer(width: 320, height: 240, pixelFormat: entry.1)
            renderer.update(with: try XCTUnwrap(CMSampleBufferGetImageBuffer(sample)), sequence: UInt32(index + 1))
            await fulfillment(of: [shown], timeout: 5)

            let patched = expectation(description: "Patch BGRA tile over \(entry.0)")
            renderer.onFramePresented = { patched.fulfill() }
            renderer.applyTile(x: 0, y: 0, width: 16, height: 16, bgra: Data(repeating: 255, count: 16 * 16 * 4))
            await fulfillment(of: [patched], timeout: 5)
            renderer.onFramePresented = nil
        }
    }

    // MARK: - Helpers

    private final class NoCaptureHost: HostSession {
        override func beginCaptureForClient() {}
    }

    private final class DecodeCollector: VideoEncoderDelegate, VideoDecoderDelegate {
        var packets: [Data] = []
        var decodedBuffers: [CVImageBuffer] = []
        func videoEncoder(_ encoder: VideoEncoder, didOutput packet: Data, isKeyFrame: Bool, timestamp: CMTime) {
            packets.append(packet)
        }
        func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer) {
            decodedBuffers.append(imageBuffer)
        }
    }

    private func makeSampleBuffer(width: Int, height: Int, pixelFormat: OSType) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, pixelFormat,
                attributes as CFDictionary, &buffer
            ),
            kCVReturnSuccess
        )
        let pixelBuffer = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        if planeCount > 0 {
            for plane in 0..<planeCount {
                if let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) {
                    let bytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
                        * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
                    memset(base, 128, bytes)
                }
            }
        } else if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, 128, CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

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
            presentationTimeStamp: .zero,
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
