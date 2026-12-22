import CoreMedia
import XCTest
@testable import TidalDrift

final class VideoFramingTests: XCTestCase {
    private func block(_ data: Data, splitAt split: Int? = nil) throws -> CMBlockBuffer {
        var result: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateEmpty(allocator: nil, capacity: 2, flags: 0, blockBufferOut: &result), noErr)
        let block = try XCTUnwrap(result)
        for count in split.map({ [$0, data.count - $0] }) ?? [data.count] {
            XCTAssertEqual(CMBlockBufferAppendMemoryBlock(block, memoryBlock: nil, length: count,
                blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: count,
                flags: kCMBlockBufferAssureMemoryNowFlag), noErr)
        }
        if split != nil {
            XCTAssertFalse(CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: data.count))
        }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            XCTAssertEqual(CMBlockBufferReplaceDataBytes(with: try XCTUnwrap(bytes.baseAddress),
                blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count), noErr)
        }
        return block
    }

    private func contents(_ block: CMBlockBuffer) throws -> Data {
        var result = Data(count: CMBlockBufferGetDataLength(block))
        try result.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            XCTAssertEqual(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count,
                destination: try XCTUnwrap(bytes.baseAddress)), noErr)
        }
        return result
    }

    func testFragmentedSyncPicturesRoundTripWithoutLosingSlices() throws {
        XCTAssertFalse(VideoEncoder().useLengthPrefixedVideo)
        for codec in [LocalCastConfiguration.Codec.h264, .hevc] {
            let sets = codec == .h264 ? [Data([0x67, 0x64, 0, 31]), Data([0x68, 0xA0])]
                : [Data([0x40, 1, 22]), Data([0x42, 1, 21]), Data([0x44, 1, 23])]
            let slices = codec == .h264 ? [Data([0x65, 1, 0, 0, 3, 1]), Data([0x65, 2])]
                : [Data([0x26, 1, 9]), Data([0x26, 1, 10])]
            let body = VideoAccessUnit.lengthPrefixed(slices)
            for split in [2, 6, body.count - 1] {
                let source = try block(body, splitAt: split)
                for native in [true, false] {
                    let packet = try XCTUnwrap(VideoEncoder.packet(block: source, codec: codec,
                        isKeyFrame: true, parameterSets: sets, lengthPrefixed: native))
                    if !native {
                        let expected = (sets + slices).reduce(into: Data()) {
                            $0.append(contentsOf: [0, 0, 0, 1])
                            $0.append($1)
                        }
                        XCTAssertEqual(packet, expected)
                    }
                    let offsetPacket = (Data([0xAA]) + packet).dropFirst()
                    XCTAssertTrue(VideoAccessUnit.startsPictureSequence(offsetPacket))
                    let unit = try XCTUnwrap(VideoAccessUnit(data: offsetPacket))
                    XCTAssertEqual(unit.codecHint, codec)
                    XCTAssertEqual(unit.nalUnits, sets + slices)
                    XCTAssertEqual(unit.parameterSets(codec: codec)?.count, sets.count)
                    XCTAssertTrue(unit.isRandomAccess(codec: codec))
                    XCTAssertEqual(try contents(XCTUnwrap(unit.pictureBlock(codec: codec))), body)
                }
            }
        }
    }

    func testNativeDeltaWithStartCodeShapedLengthUsesFramingMarker() throws {
        let slice = Data(repeating: 0x41, count: 300)
        let body = VideoAccessUnit.lengthPrefixed([slice])
        XCTAssertEqual(Array(body.prefix(3)), [0, 0, 1])
        let packet = try XCTUnwrap(VideoEncoder.packet(block: block(body), codec: .h264,
            isKeyFrame: false, parameterSets: [], lengthPrefixed: true))
        XCTAssertEqual(Array(packet.prefix(5)), [0x54, 0x44, 0x56, 0x31, 0])
        XCTAssertEqual(packet.dropFirst(5), body)
        XCTAssertFalse(VideoAccessUnit.startsPictureSequence(packet))
        let unit = try XCTUnwrap(VideoAccessUnit(data: packet))
        XCTAssertEqual(unit.codecHint, .h264)
        XCTAssertFalse(unit.isRandomAccess(codec: .h264))
        XCTAssertEqual(try contents(XCTUnwrap(unit.pictureBlock(codec: .h264))), body)
    }

    func testInterleavedMetadataPreservesBothSlicesAndEscapedBytes() throws {
        let first = Data([0x41, 0, 0, 3, 1, 3])
        let second = Data([0x41, 7])
        let elements = [first, Data([6, 5, 4]), second]
        let body = VideoAccessUnit.lengthPrefixed([first, second])
        let native = Data(VideoAccessUnit.header(codec: .h264, isKeyFrame: false))
            + VideoAccessUnit.lengthPrefixed(elements)
        let legacy = elements.reduce(into: Data()) { $0.append(contentsOf: [0, 0, 1]); $0.append($1) }
        for packet in [native, legacy] {
            let unit = try XCTUnwrap(VideoAccessUnit(data: packet))
            XCTAssertEqual(try contents(XCTUnwrap(unit.pictureBlock(codec: .h264))), body)
        }
    }

    func testMalformedLastNALRejectsEntirePacketAndRequestsRecovery() throws {
        let prefix = VideoAccessUnit.lengthPrefixed([Data([0x41, 0x11])])
        let header = Data(VideoAccessUnit.header(codec: .h264, isKeyFrame: false))
        let decoder = VideoDecoder()
        var errors = [String]()
        decoder.onError = { errors.append($0) }
        for suffix in [Data([0]), Data([0, 0, 0, 0]), Data([0, 0, 0, 5, 0x41]), Data(repeating: 255, count: 4)] {
            let badBody = prefix + suffix
            for native in [false, true] {
                XCTAssertNil(VideoEncoder.packet(block: try block(badBody), codec: .h264, isKeyFrame: false,
                                                  parameterSets: [], lengthPrefixed: native))
            }
            XCTAssertNil(VideoAccessUnit(data: header + badBody))
            decoder.decode(header + badBody)
            XCTAssertTrue(decoder.waitingForKeyframe)
        }
        XCTAssertEqual(errors.count, 1)
        XCTAssertNil(VideoAccessUnit(data: header + VideoAccessUnit.lengthPrefixed([Data([0x65, 1])])))
        let falseSync = Data(VideoAccessUnit.header(codec: .h264, isKeyFrame: true)) + prefix
        XCTAssertNil(VideoAccessUnit(data: falseSync))
        XCTAssertFalse(VideoAccessUnit.startsPictureSequence(falseSync))
        XCTAssertNil(VideoAccessUnit(data: header.dropLast() + Data([8]) + prefix))
        XCTAssertNil(VideoAccessUnit(data: header))
    }
}
