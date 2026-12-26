import Foundation
import Network

struct LocalCastPacket {
    enum PacketType: UInt8 {
        case videoFrame = 1
        case inputEvent = 2
        case heartbeat = 3
        case stats = 4
        case keyframeRequest = 5
        case config = 6
        case appListRequest = 7      // Client requests list of streamable apps
        case appListResponse = 8     // Host sends list of streamable apps
        case streamAppRequest = 9    // Client requests to stream a specific app/window
        case streamAppResponse = 10  // Host confirms streaming started
        case windowResize = 11       // Client requests host to resize the streamed window
        case authRequest = 12        // Client sends 32-byte clientNonce and pairing version
        case authChallenge = 13      // Host sends 32-byte hostNonce + encrypted session key
        case authComplete = 14       // Client sends proof encrypted with session key
        case authSuccess = 15        // Host confirms auth, encrypted with session key
        case focusAppRequest = 16    // Client asks host to bring an app to the foreground
        case isolateAppRequest = 17   // Client asks host to hide all apps except one (for VNC single-app view)
        case restoreAppsRequest = 18  // Client asks host to unhide previously isolated apps
        case qualityUpdate = 19       // Client sends streaming quality tuning snapshot to host
        case tileUpdate = 20          // Host sends a changed screen region (region-aware streaming)
        case disconnect = 21          // Client notifies host it is leaving so the host can re-arm auth
        case clipboardUpdate = 22     // Either side announces a clipboard change (inline content or bulk offer)
        case clipboardFetchRequest = 23 // Host asks the client to connect and push offered clipboard content (payload: offer token)
        case requestH264 = 25        // Authenticated viewer requests session-only HEVC fallback
        case clipboardActionResult = 24 // Completion/failure of an explicit paste or targeted file drop
        case mediaFeedback = 26      // Authenticated viewer capabilities and last decoded video sequence
        case refinement = 27         // Optional BGRA patch. Sequence references its full video picture.
        case displayProfile = 28     // Authenticated viewer backing pixels, scale factor, refresh rate, and codec caps
        case mtuProbe = 29           // Unfragmented Path-MTU probe (host -> client) and small ack (client -> host)
        case cursorShape = 30        // Host sends active NSCursor shape (LRU cache ID + optional PNG/hotspot)
    }
    
    static let headerSize = 13 // 1 (type) + 4 (seq) + 8 (timestamp)
    
    let type: PacketType
    let sequenceNumber: UInt32
    let timestamp: TimeInterval
    let payload: Data
    
    /// Serialize only the 13-byte wire header without copying `payload`.
    func serializeHeader() -> Data {
        var header = Data(count: Self.headerSize)
        writeHeader(into: &header)
        return header
    }

    func serialize() -> Data {
        var data = Data(count: Self.headerSize + payload.count)
        writeHeader(into: &data)
        if !payload.isEmpty {
            data.withUnsafeMutableBytes { dst in
                payload.withUnsafeBytes { src in
                    guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                    dstBase.advanced(by: Self.headerSize).copyMemory(from: srcBase, byteCount: payload.count)
                }
            }
        }
        return data
    }

    private func writeHeader(into data: inout Data) {
        let typeByte = type.rawValue
        let seq = sequenceNumber
        let tsBits = timestamp.bitPattern
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count >= Self.headerSize else { return }
            base[0] = typeByte
            base[1] = UInt8(truncatingIfNeeded: seq >> 24)
            base[2] = UInt8(truncatingIfNeeded: seq >> 16)
            base[3] = UInt8(truncatingIfNeeded: seq >> 8)
            base[4] = UInt8(truncatingIfNeeded: seq)
            base[5] = UInt8(truncatingIfNeeded: tsBits >> 56)
            base[6] = UInt8(truncatingIfNeeded: tsBits >> 48)
            base[7] = UInt8(truncatingIfNeeded: tsBits >> 40)
            base[8] = UInt8(truncatingIfNeeded: tsBits >> 32)
            base[9] = UInt8(truncatingIfNeeded: tsBits >> 24)
            base[10] = UInt8(truncatingIfNeeded: tsBits >> 16)
            base[11] = UInt8(truncatingIfNeeded: tsBits >> 8)
            base[12] = UInt8(truncatingIfNeeded: tsBits)
        }
    }
    
    static func deserialize(_ data: Data) -> LocalCastPacket? {
        guard data.count >= headerSize else { return nil }
        
        return data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> LocalCastPacket? in
            guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            guard let packetType = PacketType(rawValue: base[0]) else { return nil }
            
            let seq = UInt32(base[1]) << 24 | UInt32(base[2]) << 16 | UInt32(base[3]) << 8 | UInt32(base[4])
            let tsBits = UInt64(base[5]) << 56 | UInt64(base[6]) << 48 | UInt64(base[7]) << 40 | UInt64(base[8]) << 32
                       | UInt64(base[9]) << 24 | UInt64(base[10]) << 16 | UInt64(base[11]) << 8 | UInt64(base[12])
            let ts = Double(bitPattern: tsBits)
            guard ts.isFinite else { return nil }

            let payload = data.dropFirst(headerSize)
            return LocalCastPacket(type: packetType, sequenceNumber: seq, timestamp: ts, payload: payload)
        }
    }
}

/// Lightweight client -> host stream-health telemetry used to adapt bitrate and
/// pacing. Sent about once per second over the existing control path.
struct LocalCastClientTelemetry: Codable {
    let droppedPerSec: Int
    let fecRecoveredPerSec: Int
    let latencyMs: Double
    let bufferDepth: Int
    let bitrateMbps: Double
}

/// Sent after authentication and repeated with heartbeats. Old hosts ignore
/// the new packet type. An old viewer never opts in to new video framing.
struct ViewerMediaFeedback: Equatable {
    let acceptsTiles: Bool
    let decodedSequence: UInt32?

    init(acceptsTiles: Bool, decodedSequence: UInt32?) {
        self.acceptsTiles = acceptsTiles
        self.decodedSequence = decodedSequence
    }

    // Version 1 implies length-prefixed video. Tile-capable v1 viewers also
    // understand optional refinements that never advance the media sequence.
    var payload: Data {
        var data = Data([1, acceptsTiles ? 1 : 0])
        if let decodedSequence {
            withUnsafeBytes(of: decodedSequence.bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    init?(payload: Data) {
        guard payload.count == 2 || payload.count == 6,
              payload.first == 1, payload[payload.startIndex + 1] <= 1 else { return nil }
        acceptsTiles = payload[payload.startIndex + 1] == 1
        decodedSequence = payload.count == 6
            ? payload.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } : nil
    }
}

/// Viewer display geometry and hardware decode capabilities sent after
/// authentication so a host can match virtual-display pixels, HiDPI density,
/// and refresh rate 1:1 with the client screen.
struct ViewerDisplayProfile: Codable, Equatable, Sendable {
    let pixelWidth: Int
    let pixelHeight: Int
    let scaleFactor: Double
    let maxRefreshRate: Int
    let supportsHEVCMain10: Bool
    let supportsHEVCMain42210: Bool

    /// Clamp untrusted wire values into bounds safe for CGVirtualDisplay and
    /// VideoToolbox, rejecting degenerate or non-finite inputs.
    var sanitized: ViewerDisplayProfile? {
        guard pixelWidth >= 640, pixelHeight >= 480,
              scaleFactor.isFinite, scaleFactor >= 1.0, scaleFactor <= 4.0,
              maxRefreshRate >= 24, maxRefreshRate <= 240 else { return nil }
        let width = min(pixelWidth, 6144) & ~1
        let height = min(pixelHeight, 3456) & ~1
        let hz = min(max(maxRefreshRate, 30), 120)
        return ViewerDisplayProfile(
            pixelWidth: width,
            pixelHeight: height,
            scaleFactor: scaleFactor,
            maxRefreshRate: hz,
            supportsHEVCMain10: supportsHEVCMain10,
            supportsHEVCMain42210: supportsHEVCMain42210
        )
    }
}

/// 10-byte wire framing header prepended to every LocalCast UDP datagram:
/// `[frameId: UInt32 BE][fragmentIndex: UInt16 BE][totalFragments: UInt16 BE][payloadLength: UInt16 BE]`
struct FragmentHeader {
    static let size = 10  // 4 + 2 + 2 + 2
    let frameId: UInt32
    let fragmentIndex: UInt16
    let totalFragments: UInt16
    let payloadLength: UInt16

    static func unfragmented(_ payload: Data) -> Data {
        var datagram = Data(count: size + payload.count)
        let header = FragmentHeader(
            frameId: 0,
            fragmentIndex: 0,
            totalFragments: 1,
            payloadLength: UInt16(payload.count)
        )
        datagram.withUnsafeMutableBytes { dst in
            guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            header.write(into: dstBase)
            payload.withUnsafeBytes { src in
                guard let srcBase = src.baseAddress, !payload.isEmpty else { return }
                UnsafeMutableRawPointer(dstBase.advanced(by: size)).copyMemory(from: srcBase, byteCount: payload.count)
            }
        }
        return datagram
    }

    func write(into b: UnsafeMutablePointer<UInt8>) {
        b[0] = UInt8(truncatingIfNeeded: frameId >> 24)
        b[1] = UInt8(truncatingIfNeeded: frameId >> 16)
        b[2] = UInt8(truncatingIfNeeded: frameId >> 8)
        b[3] = UInt8(truncatingIfNeeded: frameId)
        b[4] = UInt8(truncatingIfNeeded: fragmentIndex >> 8)
        b[5] = UInt8(truncatingIfNeeded: fragmentIndex)
        b[6] = UInt8(truncatingIfNeeded: totalFragments >> 8)
        b[7] = UInt8(truncatingIfNeeded: totalFragments)
        b[8] = UInt8(truncatingIfNeeded: payloadLength >> 8)
        b[9] = UInt8(truncatingIfNeeded: payloadLength)
    }

    func append(into data: inout Data) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Self.size) { buf in
            guard let ptr = buf.baseAddress else { return }
            write(into: ptr)
            data.append(ptr, count: Self.size)
        }
    }

    static func deserialize(_ data: Data) -> FragmentHeader? {
        data.withUnsafeBytes { deserialize($0) }
    }

    static func deserialize(_ buf: UnsafeRawBufferPointer) -> FragmentHeader? {
        guard buf.count >= size, let b = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let fid = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
        let fidx = UInt16(b[4]) << 8 | UInt16(b[5])
        let ftotal = UInt16(b[6]) << 8 | UInt16(b[7])
        let plen = UInt16(b[8]) << 8 | UInt16(b[9])
        return FragmentHeader(frameId: fid, fragmentIndex: fidx, totalFragments: ftotal, payloadLength: plen)
    }
}
