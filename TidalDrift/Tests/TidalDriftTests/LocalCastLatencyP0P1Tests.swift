import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import MetalKit
import Network
import VideoToolbox
import XCTest
@testable import TidalDrift

final class LocalCastLatencyP0P1Tests: XCTestCase {

    // MARK: - P0.1: Input Coalescing, Rate Limiting, & Native Scroll Phases

    func test_defaultConfiguration_usesUnlimitedInputRateForAuthenticatedLAN() {
        XCTAssertEqual(LocalCastConfiguration().inputRateLimit, 0)
    }

    func test_viewerInputCoalescer_coalescesMovesAndScrollsAndFlushesBeforeDiscreteEvents() {
        var emitted: [InputInjector.RemoteInput] = []
        let coalescer = ViewerInputCoalescer(flushIntervalSeconds: 0.05, queue: .main) { emitted.append($0) }

        // 5 rapid mouse moves collapse to the latest position.
        for i in 1...5 {
            coalescer.enqueue(.mouseMove(x: Double(i) * 0.1, y: Double(i) * 0.05))
        }
        XCTAssertTrue(emitted.isEmpty)

        // Discrete click flushes the coalesced move FIRST, then emits mouseDown immediately.
        coalescer.enqueue(.mouseDown(button: 0, x: 0.5, y: 0.25))
        XCTAssertEqual(emitted.count, 2)
        if case .mouseMove(let x, let y, _) = emitted[0] {
            XCTAssertEqual(x, 0.5, accuracy: 1e-9)
            XCTAssertEqual(y, 0.25, accuracy: 1e-9)
        } else {
            XCTFail("Expected coalesced mouseMove before mouseDown")
        }
        if case .mouseDown(let button, _, _, _, _) = emitted[1] {
            XCTAssertEqual(button, 0)
        } else {
            XCTFail("Expected mouseDown second")
        }

        // Continuous trackpad scrolls with matching phase accumulate deltas.
        emitted.removeAll()
        coalescer.enqueue(.scroll(
            deltaX: 1.5, deltaY: -2.0, precise: true,
            position: CGPoint(x: 0.2, y: 0.3), phase: RemoteScrollPhase.changed, momentumPhase: 0
        ))
        coalescer.enqueue(.scroll(
            deltaX: 0.5, deltaY: -3.0, precise: true,
            position: CGPoint(x: 0.25, y: 0.35), phase: RemoteScrollPhase.changed, momentumPhase: 0
        ))
        XCTAssertTrue(emitted.isEmpty)

        // Phase boundary (.ended) flushes accumulated scroll first, then sends .ended immediately.
        coalescer.enqueue(.scroll(
            deltaX: 0, deltaY: 0, precise: true,
            position: CGPoint(x: 0.25, y: 0.35), phase: RemoteScrollPhase.ended, momentumPhase: 0
        ))
        XCTAssertEqual(emitted.count, 2)
        if case .scroll(let dx, let dy, let precise, let pos, let phase, let momentum) = emitted[0] {
            XCTAssertEqual(dx, 2.0, accuracy: 1e-9)
            XCTAssertEqual(dy, -5.0, accuracy: 1e-9)
            XCTAssertTrue(precise)
            XCTAssertEqual(pos, CGPoint(x: 0.25, y: 0.35))
            XCTAssertEqual(phase, RemoteScrollPhase.changed)
            XCTAssertEqual(momentum, 0)
        } else {
            XCTFail("Expected accumulated scroll first")
        }
        if case .scroll(let dx, let dy, _, _, let phase, _) = emitted[1] {
            XCTAssertEqual(dx, 0)
            XCTAssertEqual(dy, 0)
            XCTAssertEqual(phase, RemoteScrollPhase.ended)
        } else {
            XCTFail("Expected boundary scroll second")
        }
    }

    func test_scrollPhaseWireRoundTripAndCGEventPhaseFields() throws {
        let encoded = InputInjector.RemoteInput.scroll(
            deltaX: 0, deltaY: 0, precise: true,
            position: CGPoint(x: 0.4, y: 0.6),
            phase: RemoteScrollPhase.ended,
            momentumPhase: RemoteScrollPhase.began
        ).serialize()
        XCTAssertEqual(encoded.count, 36)

        // Truncated 35-byte extension must be rejected cleanly.
        XCTAssertNil(InputInjector.RemoteInput.deserialize(Data(encoded.prefix(35))))

        guard case .scroll(let dx, let dy, let precise, let position, let phase, let momentum)? =
                InputInjector.RemoteInput.deserialize(encoded) else {
            return XCTFail("Failed to decode phase-extended scroll")
        }
        XCTAssertEqual(dx, 0)
        XCTAssertEqual(dy, 0)
        XCTAssertTrue(precise)
        XCTAssertEqual(position, CGPoint(x: 0.4, y: 0.6))
        XCTAssertEqual(phase, RemoteScrollPhase.ended)
        XCTAssertEqual(momentum, RemoteScrollPhase.began)

        // Zero-delta boundary phase must still produce a CGEvent with exact CG phase constants.
        var builder = RemoteScrollEventBuilder()
        let event = try XCTUnwrap(builder.makeEvent(
            deltaX: dx, deltaY: dy, precise: precise, location: CGPoint(x: 200, y: 300),
            phase: phase, momentumPhase: momentum
        ))
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventIsContinuous), 1)
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventScrollPhase), Int64(CGScrollPhase.ended.rawValue))
        XCTAssertEqual(event.getIntegerValueField(.scrollWheelEventMomentumPhase), Int64(CGMomentumScrollPhase.begin.rawValue))
    }

    // MARK: - P0.2: Display-Harmonic Capture FPS & Thermal Policy

    func test_streamingTuning_snapsToDisplayHarmonicFPSAcrossAllPresets() {
        let tuning = StreamingTuning()
        let validHarmonics: Set<Int> = [30, 60, 120]
        for step in stride(from: 0.0, through: 1.0, by: 0.05) {
            tuning.quality = step
            XCTAssertTrue(validHarmonics.contains(tuning.effectiveFps),
                          "Non-harmonic FPS \(tuning.effectiveFps) at quality \(step)")
        }

        // Ultra preset (0.85) must be 120 fps, never the old beating 104 fps.
        var ultraConfig = LocalCastConfiguration()
        ultraConfig.qualityPreset = .ultra
        tuning.syncFrom(ultraConfig)
        XCTAssertEqual(tuning.effectiveFps, 120)

        // Harmonic snapping against 60 Hz and 120 Hz viewer refresh rates.
        XCTAssertEqual(StreamingTuning.harmonicFps(requested: 120, displayRefreshRate: 120), 120)
        XCTAssertEqual(StreamingTuning.harmonicFps(requested: 104, displayRefreshRate: 120), 60)
        XCTAssertEqual(StreamingTuning.harmonicFps(requested: 120, displayRefreshRate: 60), 60)
        XCTAssertEqual(StreamingTuning.harmonicFps(requested: 45, displayRefreshRate: 60), 30)
    }

    func test_virtualDisplaySpec_snapsRefreshRateToDisplayHarmonics() {
        XCTAssertEqual(VirtualDisplaySpec(pixelsWide: 2560, pixelsHigh: 1440, refreshRate: 119.88, hiDPI: true).refreshRate, 120)
        XCTAssertEqual(VirtualDisplaySpec(pixelsWide: 2560, pixelsHigh: 1440, refreshRate: 59.94, hiDPI: true).refreshRate, 60)
        XCTAssertEqual(VirtualDisplaySpec(pixelsWide: 2560, pixelsHigh: 1440, refreshRate: 30.0, hiDPI: true).refreshRate, 30)
        XCTAssertEqual(VirtualDisplaySpec(pixelsWide: 2560, pixelsHigh: 1440, refreshRate: 144.0, hiDPI: true).refreshRate, 120)
    }

    // MARK: - P0.3: Low-Latency Zero-Copy Main10 Encode

    func test_videoEncoder_lowLatencyFastLANPolicyOmitsDataRateLimitsAndLowersQPFloor() throws {
        XCTAssertFalse(VideoEncoder.shouldApplyDataRateLimits(lowLatency: true, fastLAN: true))
        XCTAssertFalse(VideoEncoder.shouldApplyDataRateLimits(lowLatency: true, fastLAN: false))
        XCTAssertTrue(VideoEncoder.shouldApplyDataRateLimits(lowLatency: false, fastLAN: true))
        XCTAssertTrue(VideoEncoder.shouldApplyDataRateLimits(lowLatency: false, fastLAN: false))

        XCTAssertEqual(VideoEncoder.maxAllowedFrameQP(forQuality: 1.0, fastLAN: true), 22)
        XCTAssertEqual(VideoEncoder.maxAllowedFrameQP(forQuality: 1.0, fastLAN: false), 30)
        XCTAssertEqual(VideoEncoder.maxAllowedFrameQP(forQuality: 0.0, fastLAN: true), 48)

        guard VideoColorCapabilities.current.encodeMain10 else {
            throw XCTSkip("HEVC Main10 hardware encoder unavailable.")
        }
        let encoder = VideoEncoder()
        defer { encoder.invalidate() }
        encoder.setFastLAN(keyframeCeilingBytes: 4_000_000)
        XCTAssertTrue(encoder.setup(
            width: 640, height: 360, codec: .hevc,
            bitrateMbps: 150, fps: 120, quality: 0.92,
            allowDimensionFallback: false, colorProfile: .hevc10Bit420
        ))
        XCTAssertTrue(encoder.isUsingLowLatencyRateControl, "Main10 in Fast LAN must retain EnableLowLatencyRateControl")
        XCTAssertEqual(encoder.activeColorProfile, .hevc10Bit420)
    }

    // MARK: - P0.4: Fast LAN FEC Bypass, Idle Scheduler Bypass, & Stall Timers

    func test_explicitFastLAN_bypassesFECAndAdaptivelyRearmsOnlyOnSustainedLoss() throws {
        XCTAssertFalse(HostSession.shouldEnableFEC(configured: true, fastLANActive: true, fastLANLossFallback: false))
        XCTAssertTrue(HostSession.shouldEnableFEC(configured: true, fastLANActive: true, fastLANLossFallback: true))
        XCTAssertTrue(HostSession.shouldEnableFEC(configured: true, fastLANActive: false, fastLANLossFallback: false))
        XCTAssertFalse(HostSession.shouldEnableFEC(configured: false, fastLANActive: false, fastLANLossFallback: false))

        var config = LocalCastConfiguration()
        config.transportProfile = .fastLAN
        config.forwardErrorCorrection = true
        let host = NoCaptureHost(configuration: config, password: "test-password")
        host.isRunning = true
        host.lastUserActivityDeclaration = .distantFuture
        host.transport.sessionKey = SessionCrypto.generateSessionKey()
        host.authState = .authenticated
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 5904)
        host.setActiveClient(endpoint: endpoint, connection: nil)

        XCTAssertTrue(host.transport.isFastLAN)
        XCTAssertFalse(host.transport.fecEnabled, "Explicit Fast LAN must bypass scalar Swift GF(256) FEC")

        // 2 consecutive loss ticks re-arm FEC adaptively.
        let lossPayload = try JSONEncoder().encode(LocalCastClientTelemetry(
            droppedPerSec: 2, fecRecoveredPerSec: 0, latencyMs: 0.4, bufferDepth: 1, bitrateMbps: 100
        ))
        for tick in 1...2 {
            let stats = LocalCastPacket(type: .stats, sequenceNumber: UInt32(tick), timestamp: Double(tick), payload: lossPayload)
            host.udpTransport(host.transport, didReceivePacket: stats, wasAuthenticated: true, from: endpoint)
        }
        XCTAssertTrue(host.transport.fecEnabled, "Sustained loss must re-arm FEC even on explicit Fast LAN")

        // 5 clean ticks bypass FEC again.
        let cleanPayload = try JSONEncoder().encode(LocalCastClientTelemetry(
            droppedPerSec: 0, fecRecoveredPerSec: 0, latencyMs: 0.3, bufferDepth: 1, bitrateMbps: 150
        ))
        for tick in 3...7 {
            let stats = LocalCastPacket(type: .stats, sequenceNumber: UInt32(tick), timestamp: Double(tick), payload: cleanPayload)
            host.udpTransport(host.transport, didReceivePacket: stats, wasAuthenticated: true, from: endpoint)
        }
        XCTAssertFalse(host.transport.fecEnabled, "Clean Fast LAN ticks must re-bypass FEC")
    }

    func test_mediaSendScheduler_bypassesWhenIdleAndRespectsActivePacedFrames() {
        let connection = NWConnection(host: "127.0.0.1", port: 15999, using: .udp)
        defer { connection.cancel() }
        let block = DispatchSemaphore(value: 0)
        let started = expectation(description: "First batch entered send")
        let finished = expectation(description: "Paced frame finished")
        var sentBatches = 0
        let scheduler = MediaSendScheduler(
            settings: NetworkTuning(),
            isReady: { _ in true },
            send: { _, _ in
                sentBatches += 1
                if sentBatches == 1 {
                    started.fulfill()
                    _ = block.wait(timeout: .now() + 2)
                } else if sentBatches == 2 {
                    finished.fulfill()
                }
            },
            dropped: { XCTFail("Unexpected drop") },
            recover: { XCTFail("Unexpected recovery") }
        )

        // Idle scheduler with default (disabled) NetworkTuning allows zero-hop bypass.
        XCTAssertTrue(scheduler.canBypassIfIdle(for: connection, kind: .dependent, pacing: .immediate))
        XCTAssertFalse(scheduler.canBypassIfIdle(for: connection, kind: .refinement, pacing: .immediate))
        XCTAssertFalse(scheduler.canBypassIfIdle(for: connection, kind: .keyFrame, pacing: .init(batchSize: 16, gapMicros: 250)))

        // Once a paced frame is queued, bypass is disallowed until it drains completely.
        scheduler.enqueue(Array(repeating: Data([1]), count: 20), on: connection, kind: .keyFrame,
                          pacing: .init(batchSize: 16, gapMicros: 100))
        XCTAssertFalse(scheduler.canBypassIfIdle(for: connection, kind: .dependent, pacing: .immediate))
        wait(for: [started], timeout: 2)
        block.signal()
        wait(for: [finished], timeout: 2)
        // Drain one barrier turn on scheduler before checking idle state.
        scheduler.reset()
        let settled = expectation(description: "Idle restored")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { settled.fulfill() }
        wait(for: [settled], timeout: 1)
        XCTAssertTrue(scheduler.canBypassIfIdle(for: connection, kind: .dependent, pacing: .immediate))
        scheduler.stop()
    }

    func test_fastLANReorderDeadlineAndPruneWindowAreTightened() {
        XCTAssertEqual(UDPTransport.fastLANInFlightFrameWindow, 4)
        XCTAssertEqual(MediaReorderBuffer.reorderTimeoutMs(rttMs: 0.3, fastLAN: true), 4)
        XCTAssertEqual(MediaReorderBuffer.reorderTimeoutMs(rttMs: 1.5, fastLAN: true), 6)
        XCTAssertEqual(MediaReorderBuffer.reorderTimeoutMs(rttMs: 0, fastLAN: false), 30)

        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        var window = MediaReorderBuffer.Window(timeoutMilliseconds: 4)
        window.insert(LocalCastPacket(type: .videoFrame, sequenceNumber: 1, timestamp: 0, payload: Data([0, 0, 0, 1, 0x67, 1])), at: start)
        XCTAssertEqual(window.pop(at: start)?.packet.sequenceNumber, 1)
        window.insert(LocalCastPacket(type: .videoFrame, sequenceNumber: 3, timestamp: 0, payload: Data([0, 0, 0, 1, 0x41, 1])), at: start)
        XCTAssertNil(window.pop(at: start + .milliseconds(3)))
        let released = window.pop(at: start + .milliseconds(4))
        XCTAssertEqual(released?.packet.sequenceNumber, 3)
        XCTAssertEqual(released?.gapBefore, true)
    }

    // MARK: - P0.5 / P1.1: Metal Shader & Off-Main-Thread CAMetalLayer Presentation

    @MainActor
    func test_metalRenderer_usesDoubleBufferingZeroSinShaderAndDedicatedRenderThread() throws {
        XCTAssertFalse(MetalRenderer.shaderSource.contains("sin("),
                       "Fast shader must not evaluate sin() per pixel")

        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable.")
        }

        // Dedicated LocalCastMetalView path (production live viewer).
        let metalView = LocalCastMetalView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), device: device, pixelFormat: .bgr10a2Unorm)
        XCTAssertEqual(metalView.metalLayer.maximumDrawableCount, 2)
        let renderer = try XCTUnwrap(MetalRenderer(metalView: metalView))
        XCTAssertTrue(renderer.usesDedicatedRenderThread)
        renderer.setPaused(true, reason: .disconnected)
        XCTAssertTrue(renderer.isPresentationPaused)

        // Legacy MTKView path also sets double buffering.
        let mtkView = MTKView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: device)
        let legacyRenderer = try XCTUnwrap(MetalRenderer(mtkView: mtkView))
        if let layer = mtkView.layer as? CAMetalLayer {
            XCTAssertEqual(layer.maximumDrawableCount, 2)
        }
        legacyRenderer.setPaused(true, reason: .disconnected)
    }

    // MARK: - P1.2: Remote NSCursor Shape Sync

    func test_cursorShapeMessage_roundTripCacheEvictionAndNSCursorConstruction() throws {
        // HostAccess must reject client-sent cursorShape (host -> client only).
        XCTAssertFalse(HostAccess.authenticated.allows(.cursorShape, authenticated: true))
        XCTAssertFalse(HostAccess.viewOnly.allows(.cursorShape, authenticated: false))

        // Build a real 16x16 PNG for round-trip + NSCursor reconstruction.
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let id = CursorShapeMessage.cursorHash(bytes: png, hotSpotX: 4.5, hotSpotY: 8.25, scale: 2.0)
        let def = CursorShapeMessage.Definition(
            cursorID: id, pixelWidth: 32, pixelHeight: 32,
            hotSpotX: 4.5, hotSpotY: 8.25, scale: 2.0, pngData: png
        )

        let defWire = CursorShapeMessage.definition(def).serialize()
        guard case .definition(let decoded)? = CursorShapeMessage.deserialize(defWire) else {
            return XCTFail("Failed to decode cursor definition")
        }
        XCTAssertEqual(decoded.cursorID, id)
        XCTAssertEqual(decoded.pixelWidth, 32)
        XCTAssertEqual(decoded.pixelHeight, 32)
        XCTAssertEqual(decoded.hotSpotX, 4.5, accuracy: 0.02)
        XCTAssertEqual(decoded.hotSpotY, 8.25, accuracy: 0.02)
        XCTAssertEqual(decoded.scale, 2.0, accuracy: 0.02)
        XCTAssertEqual(decoded.pngData, png)

        let cursor = try XCTUnwrap(HostCursorMonitor.makeCursor(from: decoded))
        XCTAssertEqual(cursor.image.size.width, 16.0, accuracy: 0.1)
        XCTAssertEqual(cursor.image.size.height, 16.0, accuracy: 0.1)
        XCTAssertEqual(cursor.hotSpot.x, 4.5, accuracy: 0.02)
        XCTAssertEqual(cursor.hotSpot.y, 8.25, accuracy: 0.02)

        // 5-byte cache hit and 1-byte reset.
        let hitWire = CursorShapeMessage.cacheHit(cursorID: id).serialize()
        XCTAssertEqual(hitWire.count, 5)
        XCTAssertEqual(CursorShapeMessage.deserialize(hitWire), .cacheHit(cursorID: id))
        XCTAssertEqual(CursorShapeMessage.deserialize(CursorShapeMessage.reset.serialize()), .reset)

        // Truncated/invalid payloads rejected.
        XCTAssertNil(CursorShapeMessage.deserialize(Data()))
        XCTAssertNil(CursorShapeMessage.deserialize(Data(defWire.dropLast())))

        // LRU cache promotes accessed entries and evicts oldest.
        var cache = CursorShapeCache<String>(capacity: 2)
        cache.put(1, value: "arrow")
        cache.put(2, value: "ibeam")
        XCTAssertEqual(cache.get(1), "arrow") // 1 is now MRU; 2 is LRU
        cache.put(3, value: "hand")           // evicts 2
        XCTAssertNil(cache.get(2))
        XCTAssertEqual(cache.get(1), "arrow")
        XCTAssertEqual(cache.get(3), "hand")
    }

    // MARK: - P1.3: Flat Reassembly Slab, Copy Elimination, & Async Pipelined VideoDecoder

    func test_fragmentReassemblySlab_handlesOutOfOrderFinalShortFragmentFirstAndDuplicates() {
        let original = Data((0..<4500).map { UInt8($0 % 251) }) // 3x1390 + 330 = 4 fragments
        let stride = 1390
        var slab = FragmentReassemblySlab(totalFragments: 4, droppable: true)

        // Arrive final short fragment FIRST (index 3, 330 bytes).
        let frag3 = original[(3 * stride)...]
        let r3 = slab.insertData(index: 3, payload: frag3)
        XCTAssertTrue(r3.accepted)
        XCTAssertEqual(r3.byteDelta, 330)
        XCTAssertFalse(slab.isComplete)

        // Arrive fragment 1, establishing stride and promoting frag3 into the flat slab.
        let frag1 = original[stride..<(2 * stride)]
        let r1 = slab.insertData(index: 1, payload: frag1)
        XCTAssertTrue(r1.accepted)
        XCTAssertEqual(slab.knownStride, stride)

        // Exact duplicate is accepted with 0 byte delta; conflicting duplicate is rejected.
        let dup = slab.insertData(index: 1, payload: frag1)
        XCTAssertTrue(dup.accepted)
        XCTAssertEqual(dup.byteDelta, 0)
        let badDup = slab.insertData(index: 1, payload: Data(repeating: 0xFF, count: stride)[...])
        XCTAssertFalse(badDup.accepted)

        // Remaining fragments complete the frame with zero final concatenation copy.
        XCTAssertTrue(slab.insertData(index: 0, payload: original[0..<stride]).accepted)
        XCTAssertTrue(slab.insertData(index: 2, payload: original[(2 * stride)..<(3 * stride)]).accepted)
        XCTAssertTrue(slab.isComplete)
        XCTAssertEqual(slab.takeCompletedData(), original)
    }

    func test_sessionCryptoAndPacketSliceRoundTrip_eliminateExtraCopies() throws {
        let key = SessionCrypto.generateSessionKey()
        let payload = Data((0..<4096).map { UInt8($0 & 0xFF) })
        let packet = LocalCastPacket(type: .videoFrame, sequenceNumber: 99, timestamp: 1234.5, payload: payload)
        let encrypted = try XCTUnwrap(SessionCrypto.encrypt(packet.serialize(), using: key))
        XCTAssertEqual(encrypted.first, SessionCrypto.encryptedFlag)

        // Decrypt from a non-zero-startIndex slice.
        let prefixed = Data([0xEE, 0xFF]) + encrypted
        let decrypted = try XCTUnwrap(SessionCrypto.decrypt(prefixed.dropFirst(2), using: key))
        let decoded = try XCTUnwrap(LocalCastPacket.deserialize(decrypted))
        XCTAssertEqual(decoded.type, .videoFrame)
        XCTAssertEqual(decoded.sequenceNumber, 99)
        XCTAssertEqual(decoded.payload, payload)
    }

    func test_asyncPipelinedVideoDecoder_preservesOrderAndFlushesCleanly() throws {
        let encoder = VideoEncoder()
        let decoder = VideoDecoder(asynchronous: true)
        let collector = AsyncSequenceCollector()
        encoder.delegate = collector
        decoder.delegate = collector
        decoder.onError = { message in XCTFail("Async decoder error: \(message)") }
        defer { encoder.invalidate(); decoder.invalidate() }

        guard encoder.setup(width: 320, height: 240, codec: .h264, bitrateMbps: 6, fps: 60) else {
            throw XCTSkip("Hardware H.264 encoder unavailable.")
        }
        for i in 0..<8 {
            encoder.encode(try makeNV12SampleBuffer(width: 320, height: 240, ptsValue: Int64(i)))
        }
        XCTAssertTrue(encoder.flushPendingFrames())
        XCTAssertEqual(collector.encodedPackets.count, 8)

        for (index, packet) in collector.encodedPackets.enumerated() {
            decoder.decode(packet, sequence: UInt32(index + 1))
        }
        decoder.waitForAsynchronousFrames()

        XCTAssertEqual(collector.decodedSequences, [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertTrue(decoder.isHardwareAccelerated)
    }

    // MARK: - Helpers

    private final class NoCaptureHost: HostSession {
        override func beginCaptureForClient() {}
    }

    private final class AsyncSequenceCollector: VideoEncoderDelegate, VideoDecoderDelegate {
        private let lock = NSLock()
        var encodedPackets: [Data] = []
        var decodedSequences: [UInt32] = []

        func videoEncoder(_ encoder: VideoEncoder, didOutput packet: Data, isKeyFrame: Bool, timestamp: CMTime) {
            lock.withLock { encodedPackets.append(packet) }
        }

        func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer) {}

        func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer, sequence: UInt32?) {
            if let sequence {
                lock.withLock { decodedSequences.append(sequence) }
            }
        }
    }

    private func makeNV12SampleBuffer(width: Int, height: Int, ptsValue: Int64) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                attributes as CFDictionary, &buffer
            ),
            kCVReturnSuccess
        )
        let pixelBuffer = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        for plane in 0..<CVPixelBufferGetPlaneCount(pixelBuffer) {
            if let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) {
                memset(base, Int32((128 + Int(ptsValue) * 7) & 0xFF),
                       CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
                       * CVPixelBufferGetHeightOfPlane(pixelBuffer, plane))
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
