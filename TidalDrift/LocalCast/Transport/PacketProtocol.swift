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
    
    func serialize() -> Data {
        var data = Data(capacity: Self.headerSize + payload.count)
        data.append(type.rawValue)
        
        var seq = sequenceNumber.bigEndian
        data.append(Data(bytes: &seq, count: 4))
        
        var ts = timestamp.bitPattern.bigEndian
        data.append(Data(bytes: &ts, count: 8))
        
        data.append(payload)
        return data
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
