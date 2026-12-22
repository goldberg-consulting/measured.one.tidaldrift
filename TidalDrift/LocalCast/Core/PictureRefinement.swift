import Foundation
import CoreVideo
import CoreMedia

/// Optional, bounded batch of independent lossless BGRA patches. The packet
/// sequence is the base picture's sequence, never a hole in the video stream.
enum PictureRefinement {
    static let maximumBytes = 240 * 1024
    static let maxTiles = 12
    static let tileWidth = 192
    static let tileHeight = 96

    static func encode(_ image: CVPixelBuffer, budget: Int, cancelled: () -> Bool = { false }) -> Data? {
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        let limit = min(maximumBytes, budget)
        guard limit > 16, width > 0, height > 0, width <= 16_384, height <= 16_384,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let strideBytes = CVPixelBufferGetBytesPerRow(image)
        // Sparse adjacent-pixel samples favor crisp strokes and saturated edges
        // that 4:2:0 video softens. Flat areas consume no extra bandwidth.
        var candidates: [(x: Int, y: Int, score: Int)] = []
        for y in stride(from: 0, to: height, by: tileHeight) {
            if cancelled() { return nil }
            for x in stride(from: 0, to: width, by: tileWidth) {
                let right = min(width, x + tileWidth), bottom = min(height, y + tileHeight)
                var score = 0
                for row in stride(from: y, to: bottom, by: 6) {
                    let start = pixels.advanced(by: row * strideBytes)
                    for column in stride(from: x + (row / 6) % 5, to: right - 1, by: 5) {
                        let p = start.advanced(by: column * 4)
                        let b = Int(p[0]) - Int(p[4])
                        let g = Int(p[1]) - Int(p[5])
                        let r = Int(p[2]) - Int(p[6])
                        if max(abs(r), abs(g), abs(b)) >= 48 {
                            score += 1 + (max(r,g,b) - min(r,g,b)) / 48
                        }
                    }
                }
                if score >= 4 { candidates.append((x, y, score)) }
            }
        }
        var batch = Data()
        for item in candidates.sorted(by: { $0.score > $1.score }).prefix(maxTiles) {
            if cancelled() { return nil }
            let w = min(tileWidth, width - item.x), h = min(tileHeight, height - item.y)
            var bgra = Data(count: w * h * 4)
            bgra.withUnsafeMutableBytes { buffer in
                guard let dest = buffer.baseAddress else { return }
                for row in 0..<h {
                    memcpy(dest.advanced(by: row * w * 4),
                           pixels.advanced(by: (item.y + row) * strideBytes + item.x * 4), w * 4)
                }
            }
            guard let tile = TileCodec.encode(x: item.x, y: item.y, width: w, height: h, bgra: bgra),
                  batch.count + 4 + tile.count <= limit else { continue }
            withUnsafeBytes(of: UInt32(tile.count).bigEndian) { batch.append(contentsOf: $0) }
            batch.append(tile)
        }
        return batch.isEmpty ? nil : batch
    }

    static func decode(_ data: Data, canvas: (width: Int, height: Int)) -> [TileCodec.Tile]? {
        guard !data.isEmpty, data.count <= maximumBytes else { return nil }
        var remaining = data[...]
        var tiles: [TileCodec.Tile] = []
        while !remaining.isEmpty {
            guard tiles.count < maxTiles, remaining.count >= 4 else { return nil }
            let length = remaining.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            remaining = remaining.dropFirst(4)
            guard length > TileCodec.headerSize, length <= remaining.count else { return nil }
            let bytes = remaining.prefix(length)
            // Enforce the per-patch bound before TileCodec allocates BGRA.
            let width = Int(bytes[bytes.startIndex + 4]) << 8 | Int(bytes[bytes.startIndex + 5])
            let height = Int(bytes[bytes.startIndex + 6]) << 8 | Int(bytes[bytes.startIndex + 7])
            guard width <= tileWidth, height <= tileHeight,
                  let tile = TileCodec.decode(bytes, canvas: canvas) else { return nil }
            tiles.append(tile)
            remaining = remaining.dropFirst(length)
        }
        return tiles
    }
}

/// Holds only the most recent candidate. Delayed blocks capture a token, never
/// a queue of full 5K IOSurfaces. No CPU reads occur during continuous motion.
final class SettledPictureRefiner {
    private let queue = DispatchQueue(label: "com.tidaldrift.localcast.refine", qos: .utility)
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var candidate: (image: CVPixelBuffer, pts: CMTime, sequence: UInt32?)?

    func cancel() {
        lock.withLock {
            generation &+= 1
            candidate = nil
        }
    }

    func stage(_ image: CVPixelBuffer, pts: CMTime, budget: Int,
               deliver: @escaping (UInt32, Data) -> Void) {
        guard pts.isNumeric else { cancel(); return }
        let token = lock.withLock {
            generation &+= 1
            candidate = (image, pts, nil)
            return generation
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self else { return }
            let frame = self.lock.withLock { () -> (CVPixelBuffer, UInt32)? in
                guard self.generation == token else { return nil }
                defer { self.candidate = nil }
                guard let candidate = self.candidate, let sequence = candidate.sequence else { return nil }
                return (candidate.image, sequence)
            }
            let cancelled = { self.lock.withLock { self.generation != token } }
            guard let (image, sequence) = frame,
                  let data = PictureRefinement.encode(image, budget: budget, cancelled: cancelled),
                  !cancelled() else { return }
            deliver(sequence, data)
        }
    }

    func encoded(pts: CMTime, sequence: UInt32) {
        lock.withLock {
            guard candidate?.pts == pts else { return }
            candidate?.sequence = sequence
        }
    }
}
