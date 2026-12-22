import CoreMedia
import Network
import XCTest

@testable import TidalDrift

final class VideoStreamPolicyTests: XCTestCase {
    func testScreenshotSettingsAndCompatibilityFallback() throws {
        var config = LocalCastConfiguration()
        config.maxDimensionOverride = 5120
        config.regionAware = true
        config.forwardErrorCorrection = true
        config.transportProfile = .fastLAN
        let tuning = StreamingTuning()
        tuning.quality = 1
        tuning.fpsOverride = 120
        tuning.bitrateOverride = 200
        tuning.encoderQualityOverride = 1
        let probe = FormatProbe()
        let host = HostSession(configuration: config, encoder: probe)
        host.isRunning = true
        host.updateStreamingQuality(tuning)
        let hevc = try host.prepareVideo(width: 5120, height: 2880, frameRate: 60)
        XCTAssertEqual(hevc.width, 5120)
        XCTAssertEqual(hevc.height, 2880)
        XCTAssertEqual(probe.qualitySeen, 1)
        XCTAssertEqual(host.effectiveCodec, .hevc)
        probe.rejectHEVC = true
        let fallback = try host.prepareVideo(width: 5120, height: 2880, frameRate: 60)
        XCTAssertEqual(fallback.width, 3840)
        XCTAssertEqual(fallback.height, 2160)
        XCTAssertLessThanOrEqual(fallback.fps, 60)
        XCTAssertEqual(host.effectiveCodec, .h264)
        XCTAssertEqual(host.configuration.codec, .hevc)
        XCTAssertEqual(host.configuration.maxDimensionOverride, 5120)
        XCTAssertEqual(probe.attempts, [.hevc, .hevc, .h264])
    }

    func testCompatibilityLimitsRespectAspectAndMacroblockThroughput() {
        for (width, height) in [(5120, 1440), (2880, 5120), (3840, 3840), (2048, 1152), (8192, 8192), (3838, 2456)] {
            let (w, h) = VideoStreamPolicy.fit(width: width, height: height, limit: .max, codec: .h264)
            XCTAssertLessThanOrEqual(w, width)
            XCTAssertLessThanOrEqual(h, height)
            XCTAssertLessThanOrEqual(max(w, h), 3840)
            XCTAssertEqual(Double(w) / Double(h), Double(width) / Double(height), accuracy: 0.01)
            let blocks = ((w + 15) / 16) * ((h + 15) / 16)
            XCTAssertLessThanOrEqual(blocks, 36_864)
            for request in [15, 30, 60, 120] {
                let fps = VideoStreamPolicy.fps(request, codec: .h264, width: w, height: h)
                XCTAssertLessThanOrEqual(fps, request)
                XCTAssertLessThanOrEqual(blocks * fps, 2_073_600)
            }
        }
        XCTAssertEqual(VideoStreamPolicy.fps(120, codec: .hevc, width: 5120, height: 2880), 120)
        XCTAssertEqual(VideoStreamPolicy.fps(120, codec: .h264, width: 1920, height: 1080), 120)
    }

    func testOnlyAuthenticatedViewerCanOptInAndTeardownForgetsCapabilities() {
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5904)
        var config = LocalCastConfiguration()
        config.regionAware = true
        let host = TestHost(configuration: config, password: "test")
        host.isRunning = true
        host.lastUserActivityDeclaration = .distantFuture
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        host.setActiveClient(endpoint: endpoint, connection: nil)
        let message = ViewerMediaFeedback(acceptsTiles: false, decodedSequence: nil)
        let packet = LocalCastPacket(type: .mediaFeedback, sequenceNumber: 10, timestamp: 4, payload: message.payload)
        host.udpTransport(host.transport, didReceivePacket: packet, wasAuthenticated: false, from: endpoint)
        XCTAssertFalse(host.encoder.useLengthPrefixedVideo)
        XCTAssertTrue(host.useRegionCapture)
        host.udpTransport(host.transport, didReceivePacket: packet, wasAuthenticated: true, from: endpoint)
        XCTAssertTrue(host.encoder.useLengthPrefixedVideo)
        XCTAssertFalse(host.useRegionCapture)
        let bye = LocalCastPacket(type: .disconnect, sequenceNumber: 11, timestamp: 5, payload: Data())
        host.udpTransport(host.transport, didReceivePacket: bye, wasAuthenticated: true, from: endpoint)
        XCTAssertFalse(host.encoder.useLengthPrefixedVideo)
        XCTAssertTrue(host.useRegionCapture)
    }

    func testVersionedFeedbackOnlyAcceptsExactShapes() {
        for sequence: UInt32? in [nil, 0, .max, 0xAABB_CCDD] {
            let feedback = ViewerMediaFeedback(acceptsTiles: true, decodedSequence: sequence)
            let padded = Data([10, 20]) + feedback.payload
            XCTAssertEqual(ViewerMediaFeedback(payload: padded[2...]), feedback)
        }
        for bytes: [UInt8] in [[], [1], [1, 2], [2, 1], [1, 1, 3], [1, 0, 0, 0, 0, 0, 0]] {
            XCTAssertNil(ViewerMediaFeedback(payload: Data(bytes)))
        }
    }

    func testStartupRetriesIgnoreStaleAndFutureAcksAcrossWrap() {
        var retries = VideoStartup()
        let old = retries.start(after: .max - 5)
        let current = retries.start(after: .max - 1)
        XCTAssertFalse(retries.shouldRetry(old))
        retries.acknowledge(.max - 1, through: 1)
        retries.acknowledge(2, through: 1)
        XCTAssertTrue(retries.shouldRetry(current))
        retries.acknowledge(0, through: 1)
        XCTAssertFalse(retries.shouldRetry(current))
        let last = retries.start(after: 2)
        retries.reset()
        XCTAssertFalse(retries.shouldRetry(last))
    }

    func testCanvasRejectsLateDuplicateAndSupersededEnhancements() {
        var canvas = ViewerCanvas()
        XCTAssertFalse(canvas.acceptRefinement(for: 10))
        canvas.decoded(10)
        XCTAssertFalse(canvas.acceptRefinement(for: 9))
        XCTAssertTrue(canvas.acceptRefinement(for: 10))
        XCTAssertFalse(canvas.acceptRefinement(for: 10))
        canvas.decoded(11)
        canvas.changed()
        XCTAssertFalse(canvas.acceptRefinement(for: 11))
        canvas.decoded(12)
        canvas.decoded(13)
        XCTAssertFalse(canvas.acceptRefinement(for: 12))
        XCTAssertTrue(canvas.acceptRefinement(for: 13))
    }

    func testViewerTimingWindowExcludesIdleAndResets() throws {
        var timings = ViewerTimings()
        for i in 1...100 { timings.decoded(in: Double(i) / 1000) }
        for time in [1.0, 1.01, 1.025, 1.02, 3.0] { timings.displayed(at: time) }
        let first = timings.take()
        XCTAssertEqual(first.decode, 95)
        XCTAssertEqual(try XCTUnwrap(first.display), 15, accuracy: 0.0001)
        XCTAssertNil(timings.take().decode)
        XCTAssertNil(timings.take().display)
    }

    private final class TestHost: HostSession {
        override func beginCaptureForClient() {}
    }

    private final class FormatProbe: VideoEncoder {
        var attempts: [LocalCastConfiguration.Codec] = []
        var rejectHEVC = false
        var qualitySeen: Float = 0
        override func setup(
            width: Int, height: Int, codec: LocalCastConfiguration.Codec,
            bitrateMbps: Int, fps: Int, quality: Float, allowDimensionFallback: Bool
        ) -> Bool {
            attempts.append(codec)
            qualitySeen = quality
            XCTAssertFalse(allowDimensionFallback)
            return codec == .h264 || !rejectHEVC
        }
    }
}
