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
}
