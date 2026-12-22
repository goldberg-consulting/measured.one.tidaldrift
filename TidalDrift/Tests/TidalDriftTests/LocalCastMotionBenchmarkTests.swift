import CoreMedia
import CoreVideo
import XCTest
@testable import TidalDrift

/// Codec pipeline only. No ScreenCaptureKit, network or presentation work.
final class LocalCastMotionBenchmarkTests: XCTestCase {
    func testHEVC5120x2880() throws { try benchmark(.hevc, height: 2880) }
    func testHEVC5120x1440() throws { try benchmark(.hevc, height: 1440) }
    func testH2645120x2880() throws { try benchmark(.h264, height: 2880) }
    func testH2645120x1440() throws { try benchmark(.h264, height: 1440) }

    private func benchmark(_ codec: LocalCastConfiguration.Codec, height: Int) throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["LOCALCAST_BENCHMARK_5K"] == "1", "Opt in on a physical Mac.")
        if codec == .h264 {
            try XCTSkipUnless(environment["LOCALCAST_BENCHMARK_H264"] == "1", "Optional H.264 comparison.")
        }

        let width = 5120
        let fps = Int(environment["LOCALCAST_BENCHMARK_FPS"] ?? "") ?? 120
        let bitrate = Int(environment["LOCALCAST_BENCHMARK_MBPS"] ?? "") ?? 200
        guard (15...120).contains(fps), (5...400).contains(bitrate) else {
            return XCTFail("Expected 15–120 fps and 5–400 Mbps.")
        }
        let timeScale = CMTimeScale(fps)
        let name = codec == .hevc ? "HEVC" : "H.264"
        let encoder = VideoEncoder()
        encoder.useLengthPrefixedVideo = environment["LOCALCAST_BENCHMARK_ANNEXB"] != "1"
        let framing = encoder.useLengthPrefixedVideo ? "length-prefixed" : "Annex B"
        let decoder = VideoDecoder()
        let probe = MotionProbe(decoder: decoder, width: width, height: height, timeScale: timeScale)
        encoder.delegate = probe
        decoder.delegate = probe
        decoder.onError = { message in XCTFail(message) }
        defer {
            encoder.invalidate()
            probe.drainDecoder()
            decoder.invalidate()
        }
        guard encoder.setup(width: width, height: height, codec: codec, bitrateMbps: bitrate, fps: fps,
                            quality: 1, allowDimensionFallback: false),
              encoder.codecName == name, encoder.isHardwareAccelerated else {
            return XCTFail("Hardware \(name) encoder unavailable at \(width)x\(height).")
        }

        // Precompute immutable IOSurfaces so creating the test pattern does
        // not count toward throughput or write into a frame still in flight.
        let pictures = try (0..<8).map { try picture(width: width, height: height, phase: $0, useIOSurface: true) }
        let warmup = 8
        let measured = 120
        let samples = try (0..<(warmup + measured + pictures.count)).map { index in
            let image = pictures[index % pictures.count]
            var description: CMVideoFormatDescription?
            XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                imageBuffer: image, formatDescriptionOut: &description), noErr)
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: timeScale),
                presentationTimeStamp: CMTime(value: Int64(index), timescale: timeScale), decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                imageBuffer: image, formatDescription: try XCTUnwrap(description), sampleTiming: &timing,
                sampleBufferOut: &sample), noErr)
            return try XCTUnwrap(sample)
        }

        _ = try probe.run(samples.prefix(warmup), encoder: encoder)
        let result = try probe.run(samples.dropFirst(warmup).prefix(measured), encoder: encoder)
        // Compare one full motion cycle outside the timed run. Reading back
        // decoded IOSurfaces on the CPU would distort the throughput result.
        let psnr = try probe.measureQuality(samples.suffix(pictures.count), encoder: encoder)
        XCTAssertTrue(decoder.isHardwareAccelerated)
        XCTAssertEqual(decoder.codecName, name)
        print("LOCALCAST motion \(width)x\(height) \(name) \(framing), \(measured) frames, \(bitrate) Mbps target, \(fps) Hz PTS: " +
              "encode \(percentiles(result.encode)), decode \(percentiles(result.decode)), " +
              String(format: "pipelined %.2f fps, luma PSNR %.2f dB", result.fps, psnr))
    }

    func testLumaMetricExcludesRowPaddingAndDetectsMotion() throws {
        let first = try picture(width: 326, height: 64, phase: 0)
        let same = try picture(width: 326, height: 64, phase: 0)
        let moved = try picture(width: 326, height: 64, phase: 1)
        XCTAssertEqual(try MotionProbe.squaredError(first, same), 0)
        XCTAssertGreaterThan(try MotionProbe.squaredError(first, moved), 0)
    }

    private func percentiles(_ durations: [TimeInterval]) -> String {
        let sorted = durations.sorted()
        func ms(_ fraction: Double) -> Double {
            1000 * sorted[Int(ceil(Double(sorted.count) * fraction)) - 1]
        }
        return String(format: "p50 %.2f ms p95 %.2f ms", ms(0.50), ms(0.95))
    }

    private func picture(width: Int, height: Int, phase: Int, useIOSurface: Bool = false) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, width, height,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, useIOSurface ? attributes as CFDictionary : nil, &buffer), kCVReturnSuccess)
        let image = try XCTUnwrap(buffer)
        guard CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else {
            throw BenchmarkError.bufferLock
        }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0))
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 1))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(image, 1) * CVPixelBufferGetHeightOfPlane(image, 1))

        // Bars move horizontally by 40 pixels. One-pixel strokes scroll
        // vertically through the gaps. Both patterns wrap after eight phases.
        let bars = (0..<width).map { x -> UInt8 in (x + phase * 40) % 320 < 64 ? 235 : 20 }
        let strokes = (0..<width).map { x -> UInt8 in
            x % 13 == 0 || x % 13 == 3 || x % 13 == 9 ? 255 - bars[x] : bars[x]
        }
        for y in 0..<height {
            let row = luma.advanced(by: y * stride)
            let offset = (y + phase * 4) % 32
            if offset == 0 {
                memset(row, 255, width)
            } else {
                let pixels = offset < 15 ? strokes : bars
                pixels.withUnsafeBufferPointer { source in
                    if let base = source.baseAddress { memcpy(row, base, width) }
                }
            }
        }
        return image
    }
}

private enum BenchmarkError: Error {
    case bufferLock, stalledPipeline, missingPictures
}

private final class MotionProbe: VideoEncoderDelegate, VideoDecoderDelegate {
    private let decoder: VideoDecoder
    private let width: Int
    private let height: Int
    private let timeScale: CMTimeScale
    private let decodeQueue = DispatchQueue(label: "localcast.motion-benchmark.decode")
    private let slots = DispatchSemaphore(value: 3)
    private let completed = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var submitted: [Int64: TimeInterval] = [:]  // lock
    private var decodedCount = 0                       // lock
    private var encodeTimes: [TimeInterval] = []       // decodeQueue
    private var decodeTimes: [TimeInterval] = []       // decodeQueue
    private var comparePicture = false                // decodeQueue
    private var comparison: CVPixelBuffer?            // decodeQueue

    init(decoder: VideoDecoder, width: Int, height: Int, timeScale: CMTimeScale) {
        self.decoder = decoder
        self.width = width
        self.height = height
        self.timeScale = timeScale
    }

    func measureQuality(_ samples: ArraySlice<CMSampleBuffer>, encoder: VideoEncoder) throws -> Double {
        decodeQueue.sync { comparePicture = true }
        defer { decodeQueue.sync { comparePicture = false; comparison = nil } }
        var total = 0.0
        for index in samples.indices {
            let reference = try XCTUnwrap(CMSampleBufferGetImageBuffer(samples[index]))
            _ = try run(samples[index...index], encoder: encoder)
            let decoded = try decodeQueue.sync { () throws -> CVPixelBuffer in
                defer { comparison = nil }
                return try XCTUnwrap(comparison)
            }
            total += try Self.squaredError(reference, decoded)
        }
        let mse = total / Double(width * height * samples.count)
        return mse == 0 ? .infinity : 10 * log10(255 * 255 / mse)
    }

    static func squaredError(_ reference: CVPixelBuffer, _ decoded: CVPixelBuffer) throws -> Double {
        let width = CVPixelBufferGetWidth(reference)
        let height = CVPixelBufferGetHeight(reference)
        guard CVPixelBufferGetPixelFormatType(reference) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPixelFormatType(decoded) == CVPixelBufferGetPixelFormatType(reference),
              CVPixelBufferGetWidth(decoded) == width, CVPixelBufferGetHeight(decoded) == height,
              CVPixelBufferLockBaseAddress(reference, .readOnly) == kCVReturnSuccess else { throw BenchmarkError.bufferLock }
        defer { CVPixelBufferUnlockBaseAddress(reference, .readOnly) }
        guard CVPixelBufferLockBaseAddress(decoded, .readOnly) == kCVReturnSuccess else { throw BenchmarkError.bufferLock }
        defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
        let a = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(reference, 0)).assumingMemoryBound(to: UInt8.self)
        let b = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(decoded, 0)).assumingMemoryBound(to: UInt8.self)
        let strideA = CVPixelBufferGetBytesPerRowOfPlane(reference, 0)
        let strideB = CVPixelBufferGetBytesPerRowOfPlane(decoded, 0)
        var sum = 0
        for row in 0..<height {
            let src = a.advanced(by: row * strideA)
            let dst = b.advanced(by: row * strideB)
            for x in 0..<width {
                let delta = Int(src[x]) - Int(dst[x])
                sum += delta * delta
            }
        }
        return Double(sum)
    }

    func run(_ samples: ArraySlice<CMSampleBuffer>, encoder: VideoEncoder) throws
        -> (encode: [TimeInterval], decode: [TimeInterval], fps: Double) {
        let start = ProcessInfo.processInfo.systemUptime
        for sample in samples {
            guard slots.wait(timeout: .now() + 5) == .success else { throw BenchmarkError.stalledPipeline }
            let index = CMSampleBufferGetPresentationTimeStamp(sample).value
            lock.withLock { submitted[index] = ProcessInfo.processInfo.systemUptime }
            encoder.encode(sample) { message in XCTFail(message) }
        }
        for _ in samples {
            guard completed.wait(timeout: .now() + 5) == .success else { throw BenchmarkError.stalledPipeline }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        try lock.withLock {
            guard submitted.isEmpty, decodedCount == samples.count else { throw BenchmarkError.missingPictures }
            decodedCount = 0
        }
        return decodeQueue.sync {
            defer { encodeTimes = []; decodeTimes = [] }
            return (encodeTimes, decodeTimes, Double(samples.count) / elapsed)
        }
    }

    func drainDecoder() { decodeQueue.sync {} }

    func videoEncoder(_ encoder: VideoEncoder, didOutput packet: Data, isKeyFrame: Bool, timestamp: CMTime) {
        let encoded = ProcessInfo.processInfo.systemUptime
        let index = timestamp.convertScale(timeScale, method: .default).value
        guard let start = lock.withLock({ submitted.removeValue(forKey: index) }) else {
            return XCTFail("Unexpected encoder PTS \(timestamp)")
        }
        decodeQueue.async {
            // The project decoder submits synchronously. Exclude queue wait
            // from decode time, but include it in the pipelined FPS result.
            let decoding = ProcessInfo.processInfo.systemUptime
            self.decoder.decode(packet)
            self.decodeTimes.append(ProcessInfo.processInfo.systemUptime - decoding)
            self.encodeTimes.append(encoded - start)
            self.slots.signal()
            self.completed.signal()
        }
    }

    func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer) {
        XCTAssertEqual(CVPixelBufferGetWidth(imageBuffer), width)
        XCTAssertEqual(CVPixelBufferGetHeight(imageBuffer), height)
        if comparePicture { comparison = imageBuffer }
        lock.withLock { decodedCount += 1 }
    }
}
