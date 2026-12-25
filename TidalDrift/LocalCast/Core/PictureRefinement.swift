import Foundation
import CoreVideo
import CoreMedia

/// Optional, bounded batches of independent lossless BGRA patches. The packet
/// sequence is the base picture's sequence, never a hole in the video stream.
/// Wave 0 uses the legacy `[length:UInt32][tile...]` layout; waves 1..<8 carry
/// a 2-byte `[0x57, wave]` prefix that cannot collide with any valid tile length.
enum PictureRefinement {
    static let maximumBytes = 240 * 1024
    static let maxTiles = 12
    static let maxWaves = 4
    static let waveIntervalMilliseconds = 60
    static let tileWidth = 192
    static let tileHeight = 96
    static let waveHeaderMagic: UInt8 = 0x57

    struct Candidate: Equatable {
        let x: Int
        let y: Int
        let score: Int
    }

    struct Plan: Equatable {
        let width: Int
        let height: Int
        let candidates: [Candidate]

        var waveCount: Int {
            guard !candidates.isEmpty else { return 0 }
            return min(PictureRefinement.maxWaves, (candidates.count + PictureRefinement.maxTiles - 1) / PictureRefinement.maxTiles)
        }

        func tiles(forWave wave: Int) -> ArraySlice<Candidate> {
            let start = wave * PictureRefinement.maxTiles
            guard wave >= 0, wave < PictureRefinement.maxWaves, start < candidates.count else { return [] }
            let end = min(candidates.count, start + PictureRefinement.maxTiles)
            return candidates[start..<end]
        }
    }

    /// Score all high-contrast tile regions once and rank them highest-edge
    /// density first for progressive multi-wave delivery.
    static func plan(
        _ image: CVPixelBuffer,
        maxWaves: Int = maxWaves,
        cancelled: () -> Bool = { false }
    ) -> Plan? {
        let clampedWaves = min(max(maxWaves, 0), Self.maxWaves)
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        guard clampedWaves > 0, width > 0, height > 0, width <= 16_384, height <= 16_384,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let strideBytes = CVPixelBufferGetBytesPerRow(image)

        // Sparse adjacent-pixel samples favor crisp strokes and saturated edges
        // that 4:2:0 video softens. Flat areas consume no extra bandwidth.
        var candidates: [Candidate] = []
        for y in stride(from: 0, to: height, by: tileHeight) {
            if cancelled() { return nil }
            for x in stride(from: 0, to: width, by: tileWidth) {
                let right = min(width, x + tileWidth)
                let bottom = min(height, y + tileHeight)
                let score = scoreRegion(
                    pixels: pixels, strideBytes: strideBytes,
                    x: x, y: y, right: right, bottom: bottom
                )
                if score >= 4 { candidates.append(Candidate(x: x, y: y, score: score)) }
            }
        }
        guard !candidates.isEmpty, !cancelled() else { return nil }
        let ranked = Array(candidates.sorted { $0.score > $1.score }.prefix(maxTiles * clampedWaves))
        return Plan(width: width, height: height, candidates: ranked)
    }

    private static func scoreRegion(
        pixels: UnsafePointer<UInt8>, strideBytes: Int,
        x: Int, y: Int, right: Int, bottom: Int
    ) -> Int {
        var score = 0
        for row in stride(from: y, to: bottom, by: 6) {
            let start = pixels.advanced(by: row * strideBytes)
            for column in stride(from: x + (row / 6) % 5, to: right - 1, by: 5) {
                let p = start.advanced(by: column * 4)
                let b = Int(p[0]) - Int(p[4])
                let g = Int(p[1]) - Int(p[5])
                let r = Int(p[2]) - Int(p[6])
                if max(abs(r), abs(g), abs(b)) >= 48 {
                    score += 1 + (max(r, g, b) - min(r, g, b)) / 48
                }
            }
        }
        return score
    }

    /// Encode a single wave from a pre-computed refinement plan.
    static func encodeWave(
        _ image: CVPixelBuffer,
        plan: Plan,
        wave: Int,
        budget: Int,
        allowFiltered: Bool = true,
        cancelled: () -> Bool = { false }
    ) -> Data? {
        let slice = plan.tiles(forWave: wave)
        let limit = min(maximumBytes, budget)
        guard !slice.isEmpty, wave >= 0, wave < maxWaves, limit > 16,
              CVPixelBufferGetWidth(image) == plan.width,
              CVPixelBufferGetHeight(image) == plan.height,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let strideBytes = CVPixelBufferGetBytesPerRow(image)

        var batch = Data()
        if wave > 0 {
            batch.append(waveHeaderMagic)
            batch.append(UInt8(wave))
        }
        var tileCount = 0
        for item in slice {
            if cancelled() { return nil }
            let w = min(tileWidth, plan.width - item.x)
            let h = min(tileHeight, plan.height - item.y)
            var bgra = Data(count: w * h * 4)
            bgra.withUnsafeMutableBytes { buffer in
                guard let dest = buffer.baseAddress else { return }
                for row in 0..<h {
                    memcpy(dest.advanced(by: row * w * 4),
                           pixels.advanced(by: (item.y + row) * strideBytes + item.x * 4), w * 4)
                }
            }
            guard let tile = TileCodec.encode(
                x: item.x, y: item.y, width: w, height: h, bgra: bgra, allowFiltered: allowFiltered
            ), batch.count + 4 + tile.count <= limit else { continue }
            withUnsafeBytes(of: UInt32(tile.count).bigEndian) { batch.append(contentsOf: $0) }
            batch.append(tile)
            tileCount += 1
        }
        return tileCount > 0 ? batch : nil
    }

    static func encode(_ image: CVPixelBuffer, budget: Int, cancelled: () -> Bool = { false }) -> Data? {
        guard min(maximumBytes, budget) > 16,
              let wavePlan = plan(image, maxWaves: 1, cancelled: cancelled) else { return nil }
        return encodeWave(image, plan: wavePlan, wave: 0, budget: budget, allowFiltered: true, cancelled: cancelled)
    }

    static func decodeWave(_ data: Data, canvas: (width: Int, height: Int)) -> (wave: UInt8, tiles: [TileCodec.Tile])? {
        guard !data.isEmpty, data.count <= maximumBytes else { return nil }
        let wave: UInt8
        var remaining: Data.SubSequence
        if data.first == waveHeaderMagic {
            guard data.count > 2 else { return nil }
            let index = data[data.startIndex + 1]
            guard index > 0, Int(index) < ViewerCanvas.maxRefinementWaves else { return nil }
            wave = index
            remaining = data.dropFirst(2)
        } else {
            wave = 0
            remaining = data[...]
        }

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
        return tiles.isEmpty ? nil : (wave, tiles)
    }

    static func decode(_ data: Data, canvas: (width: Int, height: Int)) -> [TileCodec.Tile]? {
        decodeWave(data, canvas: canvas)?.tiles
    }
}

/// Holds only the most recent candidate and active progressive wave state.
/// Delayed blocks capture a token, never a queue of full 5K IOSurfaces. No CPU
/// reads occur during continuous motion, and `cancel()` releases surfaces immediately.
final class SettledPictureRefiner {
    private struct ActiveWave {
        let token: UInt64
        let image: CVPixelBuffer
        let sequence: UInt32
        let plan: PictureRefinement.Plan
        let budget: Int
        let waveIntervalMs: Int
        var nextWave: Int
        let deliver: (UInt32, Data) -> Void
    }

    private let queue = DispatchQueue(label: "com.tidaldrift.localcast.refine", qos: .utility)
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var candidate: (image: CVPixelBuffer, pts: CMTime, sequence: UInt32?)?
    private var activeWave: ActiveWave?

    func cancel() {
        lock.withLock {
            generation &+= 1
            candidate = nil
            activeWave = nil
        }
    }

    func stage(
        _ image: CVPixelBuffer,
        pts: CMTime,
        budget: Int,
        maxWaves: Int = PictureRefinement.maxWaves,
        waveIntervalMs: Int = PictureRefinement.waveIntervalMilliseconds,
        deliver: @escaping (UInt32, Data) -> Void
    ) {
        guard pts.isNumeric else { cancel(); return }
        let token = lock.withLock {
            generation &+= 1
            candidate = (image, pts, nil)
            activeWave = nil
            return generation
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            self?.beginWaves(token: token, budget: budget, maxWaves: maxWaves,
                             waveIntervalMs: max(1, waveIntervalMs), deliver: deliver)
        }
    }

    func encoded(pts: CMTime, sequence: UInt32) {
        lock.withLock {
            guard candidate?.pts == pts else { return }
            candidate?.sequence = sequence
        }
    }

    private func beginWaves(
        token: UInt64,
        budget: Int,
        maxWaves: Int,
        waveIntervalMs: Int,
        deliver: @escaping (UInt32, Data) -> Void
    ) {
        let frame = lock.withLock { () -> (CVPixelBuffer, UInt32)? in
            guard generation == token else { return nil }
            defer { candidate = nil }
            guard let candidate, let sequence = candidate.sequence else { return nil }
            return (candidate.image, sequence)
        }
        let cancelled = { self.lock.withLock { self.generation != token } }
        guard let (image, sequence) = frame,
              let plan = PictureRefinement.plan(image, maxWaves: maxWaves, cancelled: cancelled),
              !cancelled() else { return }

        if let wave0 = PictureRefinement.encodeWave(
            image, plan: plan, wave: 0, budget: budget, allowFiltered: true, cancelled: cancelled
        ), !cancelled() {
            deliver(sequence, wave0)
        }

        guard plan.waveCount > 1, !cancelled() else { return }
        let installed = lock.withLock { () -> Bool in
            guard generation == token else { return false }
            activeWave = ActiveWave(
                token: token, image: image, sequence: sequence, plan: plan,
                budget: budget, waveIntervalMs: waveIntervalMs, nextWave: 1, deliver: deliver
            )
            return true
        }
        if installed {
            scheduleNextWave(token: token, afterMs: waveIntervalMs)
        }
    }

    private func scheduleNextWave(token: UInt64, afterMs: Int) {
        queue.asyncAfter(deadline: .now() + .milliseconds(afterMs)) { [weak self] in
            self?.runNextWave(token: token)
        }
    }

    private func runNextWave(token: UInt64) {
        let snapshot = lock.withLock { () -> ActiveWave? in
            guard generation == token, let wave = activeWave, wave.token == token else { return nil }
            return wave
        }
        guard let wave = snapshot else { return }
        let cancelled = { self.lock.withLock { self.generation != token } }
        if let data = PictureRefinement.encodeWave(
            wave.image, plan: wave.plan, wave: wave.nextWave,
            budget: wave.budget, allowFiltered: true, cancelled: cancelled
        ), !cancelled() {
            wave.deliver(wave.sequence, data)
        }

        let nextIndex = wave.nextWave + 1
        let shouldContinue = lock.withLock { () -> Bool in
            guard generation == token, activeWave?.token == token else { return false }
            if nextIndex < wave.plan.waveCount {
                activeWave?.nextWave = nextIndex
                return true
            }
            activeWave = nil
            return false
        }
        if shouldContinue {
            scheduleNextWave(token: token, afterMs: wave.waveIntervalMs)
        }
    }
}
