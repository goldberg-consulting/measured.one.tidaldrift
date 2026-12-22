import Foundation

/// Keep the hardware compatibility path inside AVC Level 5.2 picture and
/// throughput limits. HEVC still follows the user's requested dimensions.
enum VideoStreamPolicy {
    static func dimension(_ requested: Int, codec: LocalCastConfiguration.Codec) -> Int {
        codec == .h264 ? min(requested, 3840) : requested
    }

    static func fps(_ requested: Int, codec: LocalCastConfiguration.Codec, width: Int, height: Int) -> Int {
        guard codec == .h264 else { return requested }
        let blocks = ((width + 15) / 16) * ((height + 15) / 16)
        guard blocks > 0 else { return min(requested, 60) }
        // Choose a display-friendly cadence instead of e.g. 64 fps at UHD.
        let ceiling = 2_073_600 / blocks
        return min(requested, [120, 90, 60, 48, 30, 24, 15].first { $0 <= ceiling } ?? 15)
    }

    static func fit(width: Int, height: Int, limit: Int, codec: LocalCastConfiguration.Codec) -> (Int, Int) {
        let cap = dimension(limit, codec: codec)
        let scale = min(1, Double(cap) / Double(max(1, width, height)))
        var w = max(2, Int(Double(width) * scale) & ~1)
        var h = max(2, Int(Double(height) * scale) & ~1)
        // A square or portrait window can exceed the picture limit even at a
        // 3840-pixel longest edge. Fit both axes, accounting for block padding.
        if codec == .h264, ((w + 15) / 16) * ((h + 15) / 16) > 36_864 {
            let ratio = min(1, sqrt(Double(36_864 * 256) / Double(w * h)))
            w = max(16, Int(Double(w) * ratio) & ~15)
            h = max(16, Int(Double(h) * ratio) & ~15)
        }
        return (w, h)
    }
}

/// One retry train per capture. The sequence floor keeps an acknowledgement
/// for the old display from cancelling the new display's first sync frame.
struct VideoStartup {
    private(set) var generation: UInt64 = 0
    private var first: UInt32?

    mutating func start(after sequence: UInt32) -> UInt64 {
        generation &+= 1
        first = sequence &+ 1
        return generation
    }

    mutating func acknowledge(_ sequence: UInt32, through sent: UInt32) {
        guard let first, Int32(bitPattern: sequence &- first) >= 0,
              Int32(bitPattern: sent &- sequence) >= 0 else { return }
        self.first = nil
    }

    func shouldRetry(_ token: UInt64) -> Bool { token == generation && first != nil }

    mutating func reset() {
        generation &+= 1
        first = nil
    }
}
