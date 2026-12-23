import Foundation

/// Extend only authenticated replies. The original flags and capabilities
/// stay at offsets 0 and 1 so older viewers can read the same reply.
enum IdlePicture {
    private static let flag: UInt8 = 0x04

    static func pong(flags: UInt8, capabilities: UInt8, idleSequence: UInt32?) -> Data {
        guard let idleSequence else { return Data([flags, capabilities]) }
        var data = Data([flags | flag, capabilities])
        withUnsafeBytes(of: idleSequence.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    static func confirms(_ payload: Data, sequence: UInt32?) -> Bool {
        guard payload.count == 6, payload[payload.startIndex] & flag != 0, let sequence else { return false }
        return payload.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } == sequence
    }
}
