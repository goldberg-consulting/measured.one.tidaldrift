import CoreMedia
import XCTest

@testable import TidalDrift

final class PictureRefinementTests: XCTestCase {
    private func makeFrame(flat: Bool = false) throws -> CVPixelBuffer {
        var output: CVPixelBuffer?
        let width = 412
        let height = 145
        XCTAssertEqual(
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &output), kCVReturnSuccess)
        let frame = try XCTUnwrap(output)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(frame, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let p = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(frame)
        for y in 0..<height {
            for x in 0..<width {
                let offset = row * y + x * 4
                p[offset] = !flat && x >= 192 && x % 2 == 0 ? 255 : 0
                p[offset + 1] = 100
                p[offset + 2] = 50
                p[offset + 3] = 255
            }
        }
        return frame
    }

    func testOnlyEdgesRefinedAndPixelsRoundTripIncludingPartialTiles() throws {
        let data = try XCTUnwrap(PictureRefinement.encode(makeFrame(), budget: 32_000))
        XCTAssertLessThanOrEqual(data.count, 32_000)
        let padded = Data([1]) + data
        let tiles = try XCTUnwrap(PictureRefinement.decode(padded.dropFirst(), canvas: (412, 145)))
        XCTAssertEqual(tiles.count, 4)
        XCTAssertEqual(tiles.reduce(0) { $0 + $1.width * $1.height }, (412 - 192) * 145)
        for tile in tiles {
            XCTAssertGreaterThanOrEqual(tile.x, 192)
            XCTAssertTrue(tile.x + tile.width <= 412 && tile.y + tile.height <= 145)
            var expected = Data()
            for _ in 0..<tile.height {
                for x in tile.x..<(tile.x + tile.width) {
                    expected.append(contentsOf: [x % 2 == 0 ? 255 : 0, 100, 50, 255])
                }
            }
            XCTAssertEqual(tile.bgra, expected)
        }
        XCTAssertNil(try PictureRefinement.encode(makeFrame(flat: true), budget: 32_000))
        XCTAssertNil(try PictureRefinement.encode(makeFrame(), budget: 16))
        XCTAssertNil(try PictureRefinement.encode(makeFrame(), budget: 32_000, cancelled: { true }))
    }

    func testRejectsTruncatedOversizedAndOutOfBoundsBeforeApplyingAnything() throws {
        let data = try XCTUnwrap(PictureRefinement.encode(makeFrame(), budget: 32_000))
        XCTAssertNil(PictureRefinement.decode(data.dropLast(), canvas: (412, 145)))
        XCTAssertNil(PictureRefinement.decode(data, canvas: (412, 140)))
        XCTAssertNil(PictureRefinement.decode(data + Data([0]), canvas: (412, 145)))
        var large = data
        large[8] = 0xff
        large[9] = 0xff
        XCTAssertNil(PictureRefinement.decode(large, canvas: (16_384, 16_384)))
        XCTAssertNil(
            PictureRefinement.decode(Data(repeating: 0, count: PictureRefinement.maximumBytes + 1), canvas: (412, 145)))
    }

    func testMotionCancelsOlderCandidateAndOnlyMatchingEncodedPictureCanRefine() throws {
        let refiner = SettledPictureRefiner()
        let frame = try makeFrame()
        let done = expectation(description: "Most recent frame after settling")
        refiner.stage(frame, pts: .zero, budget: 32_000) { _, _ in XCTFail("Superseded picture") }
        refiner.encoded(pts: .zero, sequence: 1)
        let next = CMTime(value: 1, timescale: 120)
        refiner.stage(frame, pts: next, budget: 32_000) { sequence, data in
            XCTAssertEqual(sequence, 2)
            XCTAssertFalse(data.isEmpty)
            done.fulfill()
        }
        refiner.encoded(pts: next, sequence: 2)
        refiner.encoded(pts: .zero, sequence: 1)
        wait(for: [done], timeout: 2)
    }

    // MARK: - Filtered LZFSE & Multi-Wave Progressive Refinement

    func testFilteredLzfseLosslessRoundTripAndShrinksSyntheticDesktopTile() throws {
        let width = 192
        let height = 96
        // Smooth desktop gradient background + crisp high-contrast code-like vertical stems.
        // Horizontal byte-delta (PNG Sub) turns smooth horizontal gradients into constant
        // deltas, compressing dramatically smaller than plain LZFSE.
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Void in
            let p = raw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                let glyphRow: Bool = (y % 16) >= 3 && (y % 16) <= 11
                let yRed: Int = (y * 30) / height
                let yGreen: Int = (y * 20) / height
                for x in 0..<width {
                    let offset: Int = (y * width + x) * 4
                    let glyphCol: Bool = (x % 9) == 2 || (x % 9) == 5
                    let isGlyph: Bool = glyphRow && glyphCol
                    let rValue: Int = 24 + (x * 180) / width + yRed
                    let gValue: Int = 28 + (x * 160) / width + yGreen
                    let bValue: Int = 36 + (x * 140) / width
                    let baseR = UInt8(truncatingIfNeeded: rValue)
                    let baseG = UInt8(truncatingIfNeeded: gValue)
                    let baseB = UInt8(truncatingIfNeeded: bValue)
                    p[offset] = isGlyph ? 245 : baseB
                    p[offset + 1] = isGlyph ? 245 : baseG
                    p[offset + 2] = isGlyph ? 250 : baseR
                    p[offset + 3] = 255
                }
            }
        }

        let legacyPayload = try XCTUnwrap(
            TileCodec.encode(x: 0, y: 0, width: width, height: height, bgra: pixels, allowFiltered: false)
        )
        XCTAssertNotEqual(legacyPayload[8], TileEncoding.filteredLzfse.rawValue,
                          "Legacy allowFiltered=false must preserve wire compatibility")

        let filteredPayload = try XCTUnwrap(
            TileCodec.encode(x: 0, y: 0, width: width, height: height, bgra: pixels, allowFiltered: true)
        )
        XCTAssertEqual(filteredPayload[8], TileEncoding.filteredLzfse.rawValue)
        XCTAssertLessThan(filteredPayload.count, pixels.count)
        XCTAssertLessThan(filteredPayload.count, legacyPayload.count,
                          "Sub-filtered LZFSE should compress desktop gradient+text smaller than plain LZFSE")

        let decoded = try XCTUnwrap(TileCodec.decode(filteredPayload, canvas: (width, height)))
        XCTAssertEqual(decoded.bgra, pixels)
    }

    func testMultiWavePlanAndEncodeWaveCoverFortyEightDistinctTilesInPriorityOrder() throws {
        // 8 x 7 = 56 tiles of 192x96 (1536x672), exceeding 4 waves x 12 tiles = 48 tiles.
        let width = PictureRefinement.tileWidth * 8
        let height = PictureRefinement.tileHeight * 7
        let frame = try makeMultiTileTextFrame(width: width, height: height)

        let plan = try XCTUnwrap(PictureRefinement.plan(frame))
        XCTAssertEqual(plan.waveCount, PictureRefinement.maxWaves)
        XCTAssertEqual(plan.candidates.count, PictureRefinement.maxTiles * PictureRefinement.maxWaves)

        // Verify non-increasing score priority order across all planned tiles.
        for idx in 1..<plan.candidates.count {
            XCTAssertGreaterThanOrEqual(plan.candidates[idx - 1].score, plan.candidates[idx].score)
        }

        var seenCoords: Set<String> = []
        for wave in 0..<plan.waveCount {
            let payload = try XCTUnwrap(
                PictureRefinement.encodeWave(frame, plan: plan, wave: wave, budget: PictureRefinement.maximumBytes)
            )
            if wave == 0 {
                XCTAssertNotEqual(payload.first, PictureRefinement.waveHeaderMagic)
            } else {
                XCTAssertEqual(payload.first, PictureRefinement.waveHeaderMagic)
            }
            let decoded = try XCTUnwrap(PictureRefinement.decodeWave(payload, canvas: (width, height)))
            XCTAssertEqual(Int(decoded.wave), wave)
            XCTAssertEqual(decoded.tiles.count, PictureRefinement.maxTiles)
            for tile in decoded.tiles {
                let key = "\(tile.x),\(tile.y)"
                XCTAssertTrue(seenCoords.insert(key).inserted, "Duplicate tile \(key) across waves")
            }
        }
        XCTAssertEqual(seenCoords.count, 48)

        // Invalid wave headers must be rejected.
        XCTAssertNil(PictureRefinement.decodeWave(Data([PictureRefinement.waveHeaderMagic]), canvas: (width, height)))
        XCTAssertNil(PictureRefinement.decodeWave(Data([PictureRefinement.waveHeaderMagic, 0, 0, 0, 0, 10]), canvas: (width, height)))
        XCTAssertNil(PictureRefinement.decodeWave(Data([PictureRefinement.waveHeaderMagic, 8, 0, 0, 0, 10]), canvas: (width, height)))
    }

    func testSettledRefinerDeliversMultipleWavesAndCancelsRemainingWavesOnMotion() throws {
        let width = PictureRefinement.tileWidth * 8
        let height = PictureRefinement.tileHeight * 7
        let frame = try makeMultiTileTextFrame(width: width, height: height)

        // 1. Full 4-wave progressive delivery when screen stays still.
        let refiner = SettledPictureRefiner()
        let allWavesDone = expectation(description: "All 4 refinement waves delivered")
        let lock = NSLock()
        var receivedWaves: [UInt8] = []

        refiner.stage(frame, pts: .zero, budget: PictureRefinement.maximumBytes, maxWaves: 4, waveIntervalMs: 25) { sequence, data in
            XCTAssertEqual(sequence, 7)
            if let decoded = PictureRefinement.decodeWave(data, canvas: (width, height)) {
                let count = lock.withLock { () -> Int in
                    receivedWaves.append(decoded.wave)
                    return receivedWaves.count
                }
                if count == 4 { allWavesDone.fulfill() }
            }
        }
        refiner.encoded(pts: .zero, sequence: 7)
        wait(for: [allWavesDone], timeout: 3)
        XCTAssertEqual(lock.withLock { receivedWaves }, [0, 1, 2, 3])

        // 2. Cancelling after wave 0 immediately suppresses waves 1..3.
        let cancelRefiner = SettledPictureRefiner()
        let wave0Received = expectation(description: "Wave 0 arrives before motion cancels remainder")
        var wavesAfterCancel: [UInt8] = []
        cancelRefiner.stage(frame, pts: .zero, budget: PictureRefinement.maximumBytes, maxWaves: 4, waveIntervalMs: 40) { _, data in
            guard let decoded = PictureRefinement.decodeWave(data, canvas: (width, height)) else { return }
            let count = lock.withLock { () -> Int in
                wavesAfterCancel.append(decoded.wave)
                return wavesAfterCancel.count
            }
            if count == 1 {
                cancelRefiner.cancel()
                wave0Received.fulfill()
            }
        }
        cancelRefiner.encoded(pts: .zero, sequence: 9)
        wait(for: [wave0Received], timeout: 2)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(lock.withLock { wavesAfterCancel }, [0])
    }

    func testViewerCanvasDeduplicatesMultiWaveRefinementsAndRejectsDuplicatesAndStale() {
        var canvas = ViewerCanvas()
        XCTAssertFalse(canvas.canAcceptRefinement(for: 42))
        XCTAssertFalse(canvas.acceptRefinement(for: 42, wave: 0))

        canvas.decoded(42)
        XCTAssertTrue(canvas.canAcceptRefinement(for: 42))
        XCTAssertTrue(canvas.acceptRefinement(for: 42, wave: 0))
        XCTAssertFalse(canvas.acceptRefinement(for: 42, wave: 0), "Duplicate wave 0 must be rejected")
        XCTAssertTrue(canvas.acceptRefinement(for: 42, wave: 2))
        XCTAssertTrue(canvas.acceptRefinement(for: 42, wave: 1))
        XCTAssertTrue(canvas.acceptRefinement(for: 42, wave: 3))
        XCTAssertFalse(canvas.acceptRefinement(for: 42, wave: 2), "Duplicate wave 2 must be rejected")
        XCTAssertFalse(canvas.acceptRefinement(for: 42, wave: 8), "Out-of-range wave index must be rejected")
        XCTAssertFalse(canvas.acceptRefinement(for: 41, wave: 4), "Stale sequence must be rejected")

        canvas.changed()
        XCTAssertFalse(canvas.canAcceptRefinement(for: 42))
        XCTAssertFalse(canvas.acceptRefinement(for: 42, wave: 4))
    }

    private func makeMultiTileTextFrame(width: Int, height: Int) throws -> CVPixelBuffer {
        var output: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &output),
            kCVReturnSuccess
        )
        let frame = try XCTUnwrap(output)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(frame, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let p = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(frame)
        for y in 0..<height {
            let tileRow = y / PictureRefinement.tileHeight
            for x in 0..<width {
                let tileCol = x / PictureRefinement.tileWidth
                let offset = row * y + x * 4
                let contrast = UInt8(min(255, 80 + (tileRow * 8 + tileCol) * 3))
                let stripe = (x % 2 == 0)
                p[offset] = stripe ? contrast : 10
                p[offset + 1] = stripe ? 20 : contrast
                p[offset + 2] = stripe ? 240 : 15
                p[offset + 3] = 255
            }
        }
        return frame
    }
}
