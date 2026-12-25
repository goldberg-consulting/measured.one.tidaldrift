import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import MetalKit
import Network
import ScreenCaptureKit
import VideoToolbox
import XCTest
@testable import TidalDrift

final class StreamingP2Tests: XCTestCase {

    // MARK: - Slice 1: Path-MTU Probing

    func test_pathMTUProber_wireRoundTripAndJumboStateMachine() throws {
        var prober = PathMTUProber()
        XCTAssertNil(prober.validatedPathMTU)
        XCTAssertFalse(prober.hasValidatedJumbo)
        XCTAssertEqual(prober.state, .idle)

        // First probe targets 4000 B datagram (path MTU 4028).
        let first = try XCTUnwrap(prober.nextProbe(at: 10.0))
        XCTAssertEqual(first.datagramBytes, 4000)
        XCTAssertEqual(first.targetMTU, 4028)
        XCTAssertEqual(first.payload.count + PathMTUProber.wireOverheadBytes, 4000)
        XCTAssertEqual(prober.state, .probing)

        // Cooldown prevents spamming probes before probeInterval elapses.
        XCTAssertNil(prober.nextProbe(at: 10.5))

        // Client decodes probe and builds 5-byte ack.
        guard case .probe(let id1, let mtu1, let bytes1) = PathMTUProber.decode(first.payload) else {
            return XCTFail("Expected probe message")
        }
        XCTAssertEqual(id1, first.probeID)
        XCTAssertEqual(mtu1, 4028)
        XCTAssertEqual(bytes1, 4000)

        let ack1 = PathMTUProber.encodeAck(probeID: id1, receivedDatagramBytes: bytes1)
        XCTAssertEqual(ack1.count, 5)
        guard case .ack(let ackID1, let ackBytes1) = PathMTUProber.decode(ack1) else {
            return XCTFail("Expected ack message")
        }
        XCTAssertEqual(ackID1, id1)
        XCTAssertEqual(ackBytes1, 4000)

        // Wrong probe ID or truncated byte count is ignored.
        XCTAssertNil(prober.receiveAck(probeID: id1 &+ 1, receivedDatagramBytes: 4000))
        XCTAssertNil(prober.receiveAck(probeID: id1, receivedDatagramBytes: 1400))

        // Valid ack advances to 4028 and immediately unlocks the 8900 B jumbo probe.
        XCTAssertEqual(prober.receiveAck(probeID: id1, receivedDatagramBytes: 4000), 4028)
        XCTAssertEqual(prober.validatedPathMTU, 4028)
        XCTAssertFalse(prober.hasValidatedJumbo)

        let second = try XCTUnwrap(prober.nextProbe(at: 10.6))
        XCTAssertEqual(second.datagramBytes, 8900)
        XCTAssertEqual(second.targetMTU, 9000)
        XCTAssertEqual(second.payload.count + PathMTUProber.wireOverheadBytes, 8900)

        // Ack below 8800 B does not validate jumbo; >= 8800 B validates 9000.
        XCTAssertNil(prober.receiveAck(probeID: second.probeID, receivedDatagramBytes: 8799))
        XCTAssertEqual(prober.receiveAck(probeID: second.probeID, receivedDatagramBytes: 8900), 9000)
        XCTAssertEqual(prober.validatedPathMTU, 9000)
        XCTAssertTrue(prober.hasValidatedJumbo)
        XCTAssertEqual(prober.state, .completed)
        XCTAssertNil(prober.nextProbe(at: 20.0))

        // Reset clears validated MTU and re-arms probing.
        prober.reset()
        XCTAssertNil(prober.validatedPathMTU)
        XCTAssertFalse(prober.hasValidatedJumbo)
        XCTAssertEqual(prober.state, .idle)
        XCTAssertNotNil(prober.nextProbe(at: 21.0))
    }

    func test_pathMTUProber_stopsAfterMaxFailedAttempts() {
        var prober = PathMTUProber()
        let firstAttempt = prober.nextProbe(at: 0)
        XCTAssertEqual(firstAttempt?.datagramBytes, 4000)
        let retryAttempt = prober.nextProbe(at: 2.0)
        XCTAssertEqual(retryAttempt?.datagramBytes, 4000)
        XCTAssertNil(prober.nextProbe(at: 4.0))
        XCTAssertEqual(prober.state, .completed)
        XCTAssertNil(prober.validatedPathMTU)
    }

    func test_unfragmentedJumboMTUProbePassesTransportHandleReceivedData() throws {
        let key = SessionCrypto.generateSessionKey()
        let receiver = UDPTransport()
        receiver.sessionKey = key
        let collector = PacketReceiver()
        receiver.delegate = collector

        let payload = PathMTUProber.encodeProbe(probeID: 7, targetMTU: 9000, datagramBytes: 8900)
        let packet = LocalCastPacket(type: .mtuProbe, sequenceNumber: 7, timestamp: 100.0, payload: payload)
        let encrypted = try XCTUnwrap(SessionCrypto.encrypt(packet.serialize(), using: key))
        XCTAssertEqual(encrypted.count, UDPTransport.jumboPayloadSize - 10)

        // Build unfragmented datagram header matching UDPTransport.performSend.
        var datagram = Data(capacity: 10 + encrypted.count)
        let length = UInt16(encrypted.count)
        datagram.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 1, UInt8(length >> 8), UInt8(length & 0xFF)])
        datagram.append(encrypted)
        XCTAssertEqual(datagram.count, 8900)

        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5904)
        receiver.handleReceivedData(datagram, from: endpoint)

        let received = try XCTUnwrap(collector.packets.first)
        XCTAssertTrue(received.authenticated)
        XCTAssertEqual(received.packet.type, .mtuProbe)
        guard case .probe(let id, let mtu, let bytes) = PathMTUProber.decode(received.packet.payload) else {
            return XCTFail("Expected decoded jumbo probe")
        }
        XCTAssertEqual(id, 7)
        XCTAssertEqual(mtu, 9000)
        XCTAssertEqual(bytes, 8900)
    }

    func test_hostSession_promotesJumboOnAutoFastLANAndResetsOnRevertOrDisconnect() throws {
        var config = LocalCastConfiguration()
        config.transportProfile = .auto
        let host = NoCaptureHost(configuration: config, password: "test-password")
        host.isRunning = true
        host.lastUserActivityDeclaration = .distantFuture
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5904)
        host.setActiveClient(endpoint: endpoint, connection: nil)

        let baseCeiling = host.transport.keyframeByteCeiling()
        XCTAssertNil(host.validatedPathMTU)
        XCTAssertNil(host.drivePathMTUProbeIfNeeded(at: 1.0), "Resilient baseline should not probe jumbo MTU")

        // 3 clean sub-1.5ms ticks promote Auto -> Fast LAN and start probing.
        let cleanTelemetry = LocalCastClientTelemetry(
            droppedPerSec: 0, fecRecoveredPerSec: 0, latencyMs: 0.4, bufferDepth: 1, bitrateMbps: 80
        )
        let cleanPayload = try JSONEncoder().encode(cleanTelemetry)
        for tick in 1...3 {
            let stats = LocalCastPacket(
                type: .stats, sequenceNumber: UInt32(tick),
                timestamp: TimeInterval(tick), payload: cleanPayload
            )
            host.udpTransport(host.transport, didReceivePacket: stats, wasAuthenticated: true, from: endpoint)
        }
        XCTAssertTrue(host.transport.isFastLAN)
        XCTAssertEqual(host.transport.keyframeByteCeiling(), baseCeiling, "Must stay at 1400 B until jumbo probe acks")

        // First probe (4000 B) was already dispatched by tick 3's telemetry; ack it.
        let ack1 = LocalCastPacket(
            type: .mtuProbe, sequenceNumber: 1, timestamp: 4.0,
            payload: PathMTUProber.encodeAck(probeID: 1, receivedDatagramBytes: 4000)
        )
        host.udpTransport(host.transport, didReceivePacket: ack1, wasAuthenticated: true, from: endpoint)
        XCTAssertEqual(host.validatedPathMTU, 4028)
        XCTAssertEqual(host.transport.keyframeByteCeiling(), baseCeiling)

        // Acking probe #1 immediately triggered probe #2 (8900 B); ack it.
        let ack2 = LocalCastPacket(
            type: .mtuProbe, sequenceNumber: 2, timestamp: 5.0,
            payload: PathMTUProber.encodeAck(probeID: 2, receivedDatagramBytes: 8900)
        )
        host.udpTransport(host.transport, didReceivePacket: ack2, wasAuthenticated: true, from: endpoint)
        XCTAssertEqual(host.validatedPathMTU, 9000)
        XCTAssertGreaterThan(host.transport.keyframeByteCeiling(), baseCeiling * 5)

        // 2 bad telemetry ticks revert Fast LAN -> Resilient and reset MTU to 1400 B.
        let badTelemetry = LocalCastClientTelemetry(
            droppedPerSec: 3, fecRecoveredPerSec: 0, latencyMs: 8.0, bufferDepth: 2, bitrateMbps: 40
        )
        let badPayload = try JSONEncoder().encode(badTelemetry)
        for tick in 6...7 {
            let stats = LocalCastPacket(
                type: .stats, sequenceNumber: UInt32(tick),
                timestamp: TimeInterval(tick), payload: badPayload
            )
            host.udpTransport(host.transport, didReceivePacket: stats, wasAuthenticated: true, from: endpoint)
        }
        XCTAssertFalse(host.transport.isFastLAN)
        XCTAssertNil(host.validatedPathMTU)
        XCTAssertEqual(host.transport.keyframeByteCeiling(), baseCeiling)

        // Re-promote via explicit fastLAN, validate jumbo, then verify disconnect clears it.
        var explicit = config
        explicit.transportProfile = .fastLAN
        host.configuration = explicit
        let expHost = NoCaptureHost(configuration: explicit, password: "test-password")
        expHost.isRunning = true
        expHost.lastUserActivityDeclaration = .distantFuture
        expHost.transport.sessionKey = SessionCrypto.generateSessionKey()
        expHost.authState = .authenticated
        expHost.setActiveClient(endpoint: endpoint, connection: nil)

        let p1 = try XCTUnwrap(expHost.drivePathMTUProbeIfNeeded(at: 10.0))
        expHost.handleMTUProbeAck(payload: PathMTUProber.encodeAck(probeID: p1.probeID, receivedDatagramBytes: 4000), at: 10.1)
        expHost.handleMTUProbeAck(payload: PathMTUProber.encodeAck(probeID: p1.probeID &+ 1, receivedDatagramBytes: 8900), at: 10.2)
        XCTAssertEqual(expHost.validatedPathMTU, 9000)

        let bye = LocalCastPacket(type: .disconnect, sequenceNumber: 99, timestamp: 11.0, payload: Data())
        expHost.udpTransport(expHost.transport, didReceivePacket: bye, wasAuthenticated: true, from: endpoint)
        XCTAssertNil(expHost.validatedPathMTU)
        XCTAssertEqual(expHost.transport.keyframeByteCeiling(), baseCeiling)
    }

    // MARK: - Slice 3: Recoverable Capacity Resolution Ladder

    func test_capacityLadder_stepDownCleanRecoveryAntiFlapAndJumboPromotion() {
        var ladder = CapacityLadderPolicy()
        XCTAssertNil(ladder.currentCap)

        // Step down from 5K -> 4K -> 1440p.
        XCTAssertEqual(ladder.stepDown(from: 5120, at: 10.0), 3840)
        XCTAssertEqual(ladder.currentCap, 3840)
        XCTAssertEqual(ladder.stepDown(from: 3840, at: 11.0), 2560)
        XCTAssertEqual(ladder.currentCap, 2560)
        XCTAssertEqual(ladder.nextRestoreAllowedAt, 26.0, accuracy: 0.001)

        // Ticks during cooldown or while ABR is below ceiling do not advance recovery.
        for t in 12...25 {
            XCTAssertEqual(ladder.observeCleanTick(at: Double(t), atCapacityCeiling: true), .none)
        }
        XCTAssertEqual(ladder.cleanTicks, 0)
        XCTAssertEqual(ladder.observeCleanTick(at: 26.0, atCapacityCeiling: false), .none)
        XCTAssertEqual(ladder.cleanTicks, 0)

        // 14 clean ticks past cooldown stay on 2560; 15th restores one rung to 3840.
        for i in 0..<14 {
            XCTAssertEqual(ladder.observeCleanTick(at: 26.0 + Double(i), atCapacityCeiling: true), .none)
        }
        XCTAssertEqual(ladder.cleanTicks, 14)
        let firstStepUp = ladder.observeCleanTick(at: 40.0, atCapacityCeiling: true)
        guard case .some(let firstCap) = firstStepUp else {
            return XCTFail("Expected step-up on 15th clean tick")
        }
        XCTAssertEqual(firstCap, 3840)
        XCTAssertEqual(ladder.currentCap, 3840)
        XCTAssertEqual(ladder.restoresUsed, 1)

        // A packet drop resets clean streak and extends cooldown.
        XCTAssertEqual(ladder.observeCleanTick(at: 56.0, atCapacityCeiling: true), .none)
        XCTAssertEqual(ladder.cleanTicks, 1)
        ladder.observeDrop(at: 57.0)
        XCTAssertEqual(ladder.cleanTicks, 0)
        XCTAssertEqual(ladder.nextRestoreAllowedAt, 72.0, accuracy: 0.001)

        // 15 clean ticks past new cooldown clear the cap back to uncapped (nil).
        for i in 0..<14 {
            XCTAssertEqual(ladder.observeCleanTick(at: 72.0 + Double(i), atCapacityCeiling: true), .none)
        }
        let secondStepUp = ladder.observeCleanTick(at: 86.0, atCapacityCeiling: true)
        guard case .some(let secondCap) = secondStepUp else {
            return XCTFail("Expected uncap on second 15-tick clean window")
        }
        XCTAssertNil(secondCap)
        XCTAssertNil(ladder.currentCap)
        XCTAssertEqual(ladder.restoresUsed, 2)

        // Anti-flapping cap: after maxRestores (2), further step-downs will not auto-restore.
        XCTAssertEqual(ladder.stepDown(from: 5120, at: 90.0), 3840)
        for i in 0..<30 {
            XCTAssertEqual(ladder.observeCleanTick(at: 110.0 + Double(i), atCapacityCeiling: true), .none)
        }
        XCTAssertEqual(ladder.currentCap, 3840)

        // Jumbo MTU promotion overrides even an exhausted restore budget immediately.
        XCTAssertTrue(ladder.promoteForJumboMTU())
        XCTAssertNil(ladder.currentCap)
        XCTAssertFalse(ladder.promoteForJumboMTU())
    }

    func test_hostSession_jumboMTUValidationClearsCapacityCapImmediately() throws {
        var config = LocalCastConfiguration()
        config.transportProfile = .fastLAN
        config.maxDimensionOverride = 5120
        let host = NoCaptureHost(configuration: config, password: "test-password")
        host.isRunning = true
        host.lastUserActivityDeclaration = .distantFuture
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5904)
        host.setActiveClient(endpoint: endpoint, connection: nil)

        // Serialize on adaptiveQueue so setActiveClient's queued resetAdaptiveBitrate
        // finishes before simulating a prior over-capacity step-down on 5K -> 4K.
        host.adaptiveQueue.sync {
            host.capacityLock.withLock {
                _ = host._capacityLadder.stepDown(from: 5120, at: 1.0)
            }
        }
        XCTAssertEqual(host.effectiveMaxCaptureDimension, 3840)

        // Validate 4000 B then 8900 B jumbo MTU probes.
        let p1 = try XCTUnwrap(host.drivePathMTUProbeIfNeeded(at: 2.0))
        host.handleMTUProbeAck(payload: PathMTUProber.encodeAck(probeID: p1.probeID, receivedDatagramBytes: 4000), at: 2.1)
        host.handleMTUProbeAck(payload: PathMTUProber.encodeAck(probeID: p1.probeID &+ 1, receivedDatagramBytes: 8900), at: 2.2)

        // Drain adaptiveQueue where promoteCapacityLadderForJumboMTU executes.
        host.adaptiveQueue.sync {}
        XCTAssertEqual(host.validatedPathMTU, 9000)
        XCTAssertEqual(host.capacityDimensionCap, 0)
        XCTAssertEqual(host.effectiveMaxCaptureDimension, 5120)
    }

    func test_hostSession_hdr10AutoPromotesMain10AndFallsBackForSDRViewer() throws {
        var config = LocalCastConfiguration()
        config.codec = .hevc
        config.colorMode = .standard8Bit
        config.colorSpaceMode = .hdr10
        let host = NoCaptureHost(configuration: config, password: "test-password")
        host.isRunning = true
        host.lastUserActivityDeclaration = .distantFuture
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5904)
        host.setActiveClient(endpoint: endpoint, connection: nil)

        // SDR viewer -> cannot decode Main10 -> HDR10 falls back cleanly to Display P3.
        let sdrViewer = ViewerDisplayProfile(
            pixelWidth: 2560, pixelHeight: 1440, scaleFactor: 2.0, maxRefreshRate: 60,
            supportsHEVCMain10: false, supportsHEVCMain42210: false
        )
        host.viewerDisplayProfile = sdrViewer
        XCTAssertEqual(host.effectiveColorProfile, .sdr8Bit420)
        XCTAssertEqual(host.effectiveColorSpaceMode, .displayP3)

        // Main10 viewer -> HDR10 promotes standard8Bit to HEVC Main10 when host supports it.
        let hdrViewer = ViewerDisplayProfile(
            pixelWidth: 2560, pixelHeight: 1440, scaleFactor: 2.0, maxRefreshRate: 120,
            supportsHEVCMain10: true, supportsHEVCMain42210: false
        )
        host.viewerDisplayProfile = hdrViewer
        if VideoColorCapabilities.current.encodeMain10 {
            XCTAssertEqual(host.effectiveColorProfile, .hevc10Bit420)
            if #available(macOS 15.0, *) {
                XCTAssertEqual(host.effectiveColorSpaceMode, .hdr10)
            } else {
                XCTAssertEqual(host.effectiveColorSpaceMode, .displayP3)
            }
        }
    }

    func test_bitratePolicy_relaxCapacityCeilingRestoresSmoothly() {
        var policy = StreamingBitratePolicy()
        policy.cutForCapacity()
        XCTAssertEqual(policy.scale, 0.8, accuracy: 1e-9)
        XCTAssertTrue(policy.isAtCapacityCeiling)

        policy.relaxCapacityCeiling(full: true, at: 10.0)
        XCTAssertFalse(policy.isAtCapacityCeiling)
        // Smooth climb (+0.1 every 2.5s), not an abrupt jump to 1.0.
        policy.observe(droppedFrames: 0, at: 11.0, enabled: true)
        XCTAssertEqual(policy.scale, 0.8, accuracy: 1e-9)
        policy.observe(droppedFrames: 0, at: 12.5, enabled: true)
        XCTAssertEqual(policy.scale, 0.9, accuracy: 1e-9)
        policy.observe(droppedFrames: 0, at: 15.0, enabled: true)
        XCTAssertEqual(policy.scale, 1.0, accuracy: 1e-9)
    }

    // MARK: - Slice 4: Wide-Gamut Display P3 & HDR10 (BT.2020 PQ) + Metal EDR

    func test_colorConversion_bt2020FullAndVideoRange_preservesBlackWhiteAndNeutral() {
        let maxUnorm: Float = 65_535.0
        let neutralChroma = Float(512 << 6) / maxUnorm

        let full2020 = VideoColorConversion(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020
        )
        let fullBlack = full2020.rgb(y: 0, cb: neutralChroma, cr: neutralChroma)
        let fullWhite = full2020.rgb(y: Float(1023 << 6) / maxUnorm, cb: neutralChroma, cr: neutralChroma)
        for ch in 0..<3 {
            XCTAssertEqual(fullBlack[ch], 0, accuracy: 0.0001)
            XCTAssertEqual(fullWhite[ch], 1, accuracy: 0.0001)
        }

        let video2020 = VideoColorConversion(
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020
        )
        let videoBlack = video2020.rgb(y: Float(64 << 6) / maxUnorm, cb: neutralChroma, cr: neutralChroma)
        let videoWhite = video2020.rgb(y: Float(940 << 6) / maxUnorm, cb: neutralChroma, cr: neutralChroma)
        let videoMidGray = video2020.rgb(y: Float(502 << 6) / maxUnorm, cb: neutralChroma, cr: neutralChroma)
        for ch in 0..<3 {
            XCTAssertEqual(videoBlack[ch], 0, accuracy: 0.0001)
            XCTAssertEqual(videoWhite[ch], 1, accuracy: 0.0001)
            XCTAssertEqual(videoMidGray[ch], 0.5, accuracy: 0.002)
        }
    }

    func test_metalColorSpaceSelection_detectsSRGBDisplayP3AndHDR10PQ() {
        XCTAssertEqual(
            MetalColorSpaceSelection.resolve(primaries: nil, transferFunction: nil),
            .srgb
        )
        XCTAssertEqual(
            MetalColorSpaceSelection.resolve(
                primaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
                transferFunction: kCVImageBufferTransferFunction_ITU_R_709_2
            ),
            .srgb
        )
        let p3 = MetalColorSpaceSelection.resolve(
            primaries: kCVImageBufferColorPrimaries_P3_D65,
            transferFunction: kCVImageBufferTransferFunction_ITU_R_709_2
        )
        XCTAssertEqual(p3, .displayP3)
        XCTAssertFalse(p3.wantsExtendedDynamicRange)

        let hdr = MetalColorSpaceSelection.resolve(
            primaries: kCVImageBufferColorPrimaries_ITU_R_2020,
            transferFunction: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        )
        XCTAssertEqual(hdr, .hdr10PQ)
        XCTAssertTrue(hdr.wantsExtendedDynamicRange)
    }

    func test_screenCaptureColorSpaceConfiguration_matchesMode() {
        let srgbConfig = SCStreamConfiguration()
        ScreenCaptureManager.configureColorSpace(
            srgbConfig, mode: .srgb, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        )
        XCTAssertEqual(srgbConfig.colorSpaceName, CGColorSpace.sRGB)

        let p3Config = SCStreamConfiguration()
        ScreenCaptureManager.configureColorSpace(
            p3Config, mode: .displayP3, pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        )
        XCTAssertEqual(p3Config.colorSpaceName, CGColorSpace.displayP3)

        let hdrConfig = SCStreamConfiguration()
        ScreenCaptureManager.configureColorSpace(
            hdrConfig, mode: .hdr10, pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        )
        if #available(macOS 15.0, *) {
            XCTAssertEqual(hdrConfig.captureDynamicRange, .hdrCanonicalDisplay)
            XCTAssertEqual(hdrConfig.colorSpaceName, CGColorSpace.itur_2100_PQ)
            let attempts = ScreenCaptureManager.captureAttempts(
                preferredFormat: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                colorSpaceMode: .hdr10
            )
            XCTAssertEqual(attempts.first?.pixelFormat, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            XCTAssertEqual(attempts.first?.colorSpaceMode, .hdr10)
            XCTAssertTrue(attempts.contains(where: { $0.colorSpaceMode == .displayP3 }))
        }
    }

    @MainActor
    func test_hardwareHEVCMain10_displayP3AndHDR10PQ_roundTripUpdatesMetalLayerColorSpace() throws {
        let requireHW = ProcessInfo.processInfo.environment["LOCALCAST_REQUIRE_HARDWARE_TESTS"] == "1"
        guard let device = MTLCreateSystemDefaultDevice() else {
            if requireHW { return XCTFail("Release hardware must provide a Metal device.") }
            throw XCTSkip("Metal device unavailable.")
        }
        let caps = VideoColorCapabilities.current
        guard caps.encodeMain10 && caps.decodeMain10 else {
            if requireHW { return XCTFail("Apple Silicon must support HEVC Main10.") }
            throw XCTSkip("HEVC Main10 hardware unavailable.")
        }

        let width = 320
        let height = 240
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: width, height: height), device: device)
        view.colorPixelFormat = .bgr10a2Unorm
        let renderer = try XCTUnwrap(MetalRenderer(mtkView: view))
        renderer.latencyMode = .low
        defer { view.isPaused = true }

        // 1. Display P3 over HEVC Main10
        let p3Decoded = try encodeAndDecode(
            width: width, height: height,
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            requestedProfile: .hevc10Bit420,
            colorSpaceMode: .displayP3
        )
        XCTAssertEqual(p3Decoded.encoderProfile, .hevc10Bit420)
        XCTAssertEqual(p3Decoded.encoderSpace, .displayP3)
        XCTAssertEqual(MetalColorSpaceSelection.resolve(imageBuffer: p3Decoded.buffer), .displayP3)

        renderer.update(with: p3Decoded.buffer, sequence: 1)
        renderer.draw(in: view)
        XCTAssertEqual(renderer.activeColorSpace, .displayP3)
        if let metalLayer = view.layer as? CAMetalLayer {
            XCTAssertEqual(metalLayer.colorspace?.name, CGColorSpace.displayP3)
            XCTAssertFalse(metalLayer.wantsExtendedDynamicRangeContent)
        }

        // 2. HDR10 (BT.2020 PQ) auto-promotes .sdr8Bit420 request to HEVC Main10
        let hdrDecoded = try encodeAndDecode(
            width: width, height: height,
            pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            requestedProfile: .sdr8Bit420,
            colorSpaceMode: .hdr10
        )
        XCTAssertEqual(hdrDecoded.encoderProfile, .hevc10Bit420)
        XCTAssertEqual(hdrDecoded.encoderSpace, .hdr10)
        XCTAssertEqual(MetalColorSpaceSelection.resolve(imageBuffer: hdrDecoded.buffer), .hdr10PQ)

        renderer.update(with: hdrDecoded.buffer, sequence: 2)
        renderer.draw(in: view)
        XCTAssertEqual(renderer.activeColorSpace, .hdr10PQ)
        if let metalLayer = view.layer as? CAMetalLayer {
            XCTAssertEqual(metalLayer.colorspace?.name, CGColorSpace.itur_2100_PQ)
            XCTAssertTrue(metalLayer.wantsExtendedDynamicRangeContent)
        }

        // 3. Reset returns the layer cleanly to sRGB / SDR.
        renderer.resetPresentation()
        XCTAssertEqual(renderer.activeColorSpace, .srgb)
        if let metalLayer = view.layer as? CAMetalLayer {
            XCTAssertEqual(metalLayer.colorspace?.name, CGColorSpace.sRGB)
            XCTAssertFalse(metalLayer.wantsExtendedDynamicRangeContent)
        }
    }

    // MARK: - Helpers

    private final class NoCaptureHost: HostSession {
        override func beginCaptureForClient() {}
    }

    private final class PacketReceiver: UDPTransportDelegate {
        var packets: [(packet: LocalCastPacket, authenticated: Bool)] = []
        func udpTransport(_ transport: UDPTransport, didReceivePacket packet: LocalCastPacket,
                          wasAuthenticated: Bool, from endpoint: NWEndpoint) {
            packets.append((packet, wasAuthenticated))
        }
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

    private func encodeAndDecode(
        width: Int,
        height: Int,
        pixelFormat: OSType,
        requestedProfile: VideoColorProfile,
        colorSpaceMode: LocalCastConfiguration.ColorSpaceMode
    ) throws -> (buffer: CVImageBuffer, encoderProfile: VideoColorProfile, encoderSpace: LocalCastConfiguration.ColorSpaceMode) {
        let encoder = VideoEncoder()
        let decoder = VideoDecoder()
        let collector = DecodeCollector()
        encoder.delegate = collector
        decoder.delegate = collector
        decoder.onError = { message in XCTFail("Decoder error (\(colorSpaceMode.rawValue)): \(message)") }
        defer { encoder.invalidate(); decoder.invalidate() }

        XCTAssertTrue(
            encoder.setup(
                width: width, height: height, codec: .hevc,
                bitrateMbps: 10, fps: 60, quality: 0.9,
                allowDimensionFallback: false,
                colorProfile: requestedProfile,
                colorSpaceMode: colorSpaceMode
            )
        )
        let sample = try makeSampleBuffer(
            width: width, height: height, pixelFormat: pixelFormat, colorSpaceMode: colorSpaceMode
        )
        encoder.encode(sample) { message in XCTFail("Encode failed: \(message)") }
        XCTAssertTrue(encoder.flushPendingFrames())
        let packet = try XCTUnwrap(collector.packets.first)
        decoder.decode(packet)
        decoder.waitForAsynchronousFrames()
        let decoded = try XCTUnwrap(collector.decodedBuffers.first)
        return (decoded, encoder.activeColorProfile, encoder.activeColorSpaceMode)
    }

    private func makeSampleBuffer(
        width: Int,
        height: Int,
        pixelFormat: OSType,
        colorSpaceMode: LocalCastConfiguration.ColorSpaceMode
    ) throws -> CMSampleBuffer {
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
        let color = VideoEncoder.colorProperties(for: colorSpaceMode)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, color.primaries, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, color.transfer, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, color.matrix, .shouldPropagate)

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        for plane in 0..<planeCount {
            if let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) {
                let bytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
                    * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
                memset(base, 128, bytes)
            }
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
