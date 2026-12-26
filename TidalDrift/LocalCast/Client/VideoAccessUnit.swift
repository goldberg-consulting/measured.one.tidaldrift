import Foundation
import CoreMedia

/// One complete picture. Keep offsets into the original packet, including for
/// non-zero-based Data slices. Only the small codec parameter sets are extracted.
struct VideoAccessUnit {
    typealias Codec = LocalCastConfiguration.Codec
    private let data: Data
    private let ranges: [Range<Int>]
    private let hasLengthPrefixes: Bool
    let codecHint: Codec?

    // Negotiated TDV1: magic, flags (bit 0 sync, bit 1 HEVC), then one
    // big-endian UInt32 length per NAL, including parameter sets on sync.
    // A raw length of 256...511 would otherwise look like a 3-byte start code.
    private static let magic: [UInt8] = [0x54, 0x44, 0x56, 0x31]
    private static let headerSize = 5
    private static let maxUnits = 4096

    static func header(codec: Codec, isKeyFrame: Bool) -> [UInt8] {
        magic + [(codec == .hevc ? 2 : 0) | (isKeyFrame ? 1 : 0)]
    }

    /// Only the first packet of an epoch needs to anchor the reorder window.
    static func startsPictureSequence(_ data: Data) -> Bool {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            if bytes.starts(with: magic) {
                guard bytes.count > headerSize, bytes[4] == 1 || bytes[4] == 3 else { return false }
                return lengthRanges(bytes, start: headerSize, codec: bytes[4] == 3 ? .hevc : .h264,
                                    sync: true) != nil
            }
            let offset = startCodeLength(bytes)
            guard offset > 0, offset < bytes.count else { return false }
            return bytes[offset] & 0x9F == 7 || bytes[offset] == 0x40
        }
    }

    init?(data: Data) {
        guard !data.isEmpty else { return nil }
        var codec: Codec?
        var lengthPrefixed = true
        let parsed = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [Range<Int>]? in
            if bytes.starts(with: Self.magic) {
                guard bytes.count > Self.headerSize, bytes[4] < 4 else { return nil }
                codec = bytes[4] & 2 != 0 ? .hevc : .h264
                return Self.lengthRanges(bytes, start: Self.headerSize, codec: codec, sync: bytes[4] & 1 != 0)
            }
            let start = Self.startCodeLength(bytes)
            lengthPrefixed = start == 0
            guard let nals = start > 0 ? Self.annexBRanges(bytes, start: start)
                                      : Self.lengthRanges(bytes, start: 0) else { return nil }
            // Legacy packets identify a change of codec with a VPS or SPS.
            for nal in nals {
                let first = bytes[nal.lowerBound]
                if nal.count >= 2, first == 0x40, bytes[nal.lowerBound + 1] & 7 != 0 {
                    codec = .hevc
                    break
                }
                if nal.count >= 4, first & 0x9F == 7 { codec = .h264 }
            }
            return nals
        }
        guard let parsed else { return nil }
        self.data = data
        hasLengthPrefixes = lengthPrefixed
        ranges = parsed
        codecHint = codec
    }

    /// Shared by the encoder and decoder. Validate every length before emitting
    /// any bytes or touching decoder state. The native path only reads headers.
    static func lengthRanges(_ bytes: UnsafeRawBufferPointer, start: Int,
                             codec: Codec? = nil, sync: Bool = false) -> [Range<Int>]? {
        guard start >= 0, start < bytes.count else { return nil }
        var cursor = start
        var nals = [Range<Int>]()
        var hasPicture = false
        var sets = 0
        while cursor < bytes.count {
            guard bytes.count - cursor >= 4, nals.count < maxUnits else { return nil }
            let count = Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)))
            cursor += 4
            guard count > 0, count <= bytes.count - cursor else { return nil }
            if let codec {
                guard bytes[cursor] & 0x80 == 0 else { return nil }
                if codec == .hevc {
                    guard count >= 2, bytes[cursor + 1] & 7 != 0 else { return nil }
                }
                let type = nalType(bytes[cursor], codec)
                if isSlice(type, codec) {
                    guard count > (codec == .hevc ? 2 : 1), isSyncSlice(type, codec) == sync else { return nil }
                    hasPicture = true
                } else if let index = parameterTypes(codec).firstIndex(of: type) {
                    guard count <= 65_536 else { return nil }
                    sets |= 1 << index
                }
            }
            nals.append(cursor..<(cursor + count))
            cursor += count
        }
        if let codec {
            let requiredSets = (1 << parameterTypes(codec).count) - 1
            guard hasPicture, !sync || sets == requiredSets else { return nil }
        }
        return nals
    }

    private static func startCodeLength(_ bytes: UnsafeRawBufferPointer) -> Int {
        guard bytes.count >= 3, bytes[0] == 0, bytes[1] == 0 else { return 0 }
        if bytes[2] == 1 { return 3 }
        return bytes.count >= 4 && bytes[2] == 0 && bytes[3] == 1 ? 4 : 0
    }

    private static func annexBRanges(_ bytes: UnsafeRawBufferPointer, start: Int) -> [Range<Int>]? {
        guard let base = bytes.baseAddress else { return nil }
        var nals = [Range<Int>]()
        var first = start
        var cursor = start + 2
        // Search for 01 in bulk. Check its preceding zeros without scanning
        // every payload byte in Swift. 00 00 03 01 is an escaped sequence.
        while cursor < bytes.count,
              let match = memchr(base + cursor, 1, bytes.count - cursor) {
            let i = base.distance(to: UnsafeRawPointer(match))
            cursor = i + 1
            guard bytes[i - 1] == 0, bytes[i - 2] == 0 else { continue }
            let end = i - (i - first >= 3 && bytes[i - 3] == 0 ? 3 : 2)
            guard end > first, nals.count < maxUnits - 1 else { return nil }
            nals.append(first..<end)
            first = cursor
            cursor += 2
        }
        guard first < bytes.count else { return nil }
        nals.append(first..<bytes.count)
        return nals
    }

    static func parameterTypes(_ codec: Codec) -> [Int] { codec == .hevc ? [32, 33, 34] : [7, 8] }
    private static func nalType(_ first: UInt8, _ codec: Codec) -> Int {
        codec == .hevc ? Int((first >> 1) & 0x3F) : Int(first & 0x1F)
    }
    private static func isSlice(_ type: Int, _ codec: Codec) -> Bool {
        codec == .hevc ? type <= 31 : (1...5).contains(type)
    }
    private static func isSyncSlice(_ type: Int, _ codec: Codec) -> Bool {
        codec == .hevc ? (16...21).contains(type) : type == 5
    }

    func parameterSets(codec: Codec) -> [Int: Data]? {
        let types = Self.parameterTypes(codec)
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var sets = [Int: Data]()
            for nal in ranges {
                // The codec of a legacy P-picture is only known from decoder
                // state. Reject malformed headers before selecting its slices.
                if !hasLengthPrefixes {
                    guard bytes[nal.lowerBound] & 0x80 == 0 else { return nil }
                    if codec == .hevc {
                        guard nal.count >= 2, bytes[nal.lowerBound + 1] & 7 != 0 else { return nil }
                    }
                }
                let type = Self.nalType(bytes[nal.lowerBound], codec)
                if Self.isSlice(type, codec), nal.count <= (codec == .hevc ? 2 : 1) { return nil }
                guard types.contains(type) else { continue }
                guard nal.count <= 65_536 else { return nil }
                sets[type] = Data(bytes[nal])
            }
            return sets
        }
    }

    func isRandomAccess(codec: Codec) -> Bool {
        ranges.contains { Self.isSyncSlice(Self.nalType(data[data.startIndex + $0.lowerBound], codec), codec) }
    }

    private func pictureRanges(codec: Codec) -> [Range<Int>] {
        ranges.filter {
            ($0.count >= (codec == .hevc ? 2 : 1)) &&
                Self.isSlice(Self.nalType(data[data.startIndex + $0.lowerBound], codec), codec)
        }
    }

    /// Write all slices into a single Core Media block buffer. For contiguous
    /// native length-prefixed pictures (the common TDV1 path), wrap the
    /// retained `NSData` directly via `CMBlockBufferCustomBlockSource` to avoid
    /// copying the full compressed frame a second time before VideoToolbox.
    func pictureBlock(codec: Codec) -> CMBlockBuffer? {
        let picture = pictureRanges(codec: codec)
        guard let first = picture.first, let last = picture.last else { return nil }
        let count = picture.reduce(0) { $0 + 4 + $1.count }

        if hasLengthPrefixes, last.upperBound - first.lowerBound + 4 == count {
            let startOffset = first.lowerBound - 4
            if let zeroCopy = makeRetainedBlock(offset: startOffset, length: count) {
                return zeroCopy
            }
        }

        var block: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { return nil }
        var pointer: UnsafeMutablePointer<Int8>?
        var available = 0
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &available,
                                          totalLengthOut: nil, dataPointerOut: &pointer) == noErr,
              available == count, let pointer else { return nil }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> CMBlockBuffer? in
            guard let base = bytes.baseAddress else { return nil }
            var destination = UnsafeMutableRawPointer(pointer)
            for nal in picture {
                var length = UInt32(nal.count).bigEndian
                destination.copyMemory(from: &length, byteCount: 4)
                destination += 4
                destination.copyMemory(from: base + nal.lowerBound, byteCount: nal.count)
                destination += nal.count
            }
            return block
        }
    }

    private func makeRetainedBlock(offset: Int, length: Int) -> CMBlockBuffer? {
        let retained = data as NSData
        guard offset >= 0, length > 0, offset + length <= retained.length else { return nil }
        let refCon = Unmanaged.passRetained(retained).toOpaque()
        var source = CMBlockBufferCustomBlockSource(
            version: UInt32(kCMBlockBufferCustomBlockSourceVersion),
            AllocateBlock: nil,
            FreeBlock: { refCon, _, _ in
                guard let refCon else { return }
                Unmanaged<NSData>.fromOpaque(refCon).release()
            },
            refCon: refCon
        )
        var block: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: UnsafeMutableRawPointer(mutating: retained.bytes.advanced(by: offset)),
            blockLength: length,
            blockAllocator: nil,
            customBlockSource: &source,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &block
        )
        guard status == noErr, let block else {
            Unmanaged<NSData>.fromOpaque(refCon).release()
            return nil
        }
        return block
    }

    // Convenience helpers for inspecting access units outside the decode loop.
    var nalUnits: [Data] { ranges.map(extract) }
    func pictureNALUnits(codec: Codec) -> [Data] {
        pictureRanges(codec: codec).map(extract)
    }

    private func extract(_ range: Range<Int>) -> Data {
        data.subdata(in: (range.lowerBound + data.startIndex)..<(range.upperBound + data.startIndex))
    }

    static func lengthPrefixed(_ nalUnits: [Data]) -> Data {
        var data = Data(capacity: nalUnits.reduce(0) { $0 + $1.count + 4 })
        for nal in nalUnits {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(nal)
        }
        return data
    }
}
