import Foundation

/// The only plaintext media mode is explicitly selected by the host. Enforce
/// this where the transport snapshots its key, including during teardown.
enum LocalCastPlaintextMode {
    case viewer, protectedHost, viewOnlyHost

    func allows(_ type: LocalCastPacket.PacketType) -> Bool {
        switch self {
        case .viewer:
            return [.authRequest, .authComplete, .heartbeat, .keyframeRequest, .disconnect].contains(type)
        case .protectedHost:
            return type == .authChallenge || type == .heartbeat
        case .viewOnlyHost:
            return [.heartbeat, .videoFrame, .tileUpdate].contains(type)
        }
    }
}

/// Positive lists keep newly added commands disabled until explicitly reviewed.
enum HostAccess {
    case pairing, viewOnly, authenticated

    static let viewOnlyFlag: UInt8 = 0x10
    static let requiresPasswordFlag: UInt8 = 0x20
    static let largeBulkChunksFlag: UInt8 = 0x40

    func capabilities(accessibility: Bool) -> UInt8 {
        switch self {
        case .pairing: return Self.requiresPasswordFlag
        case .viewOnly: return Self.viewOnlyFlag
        case .authenticated: return (accessibility ? 0x01 : 0) | 0x02 | 0x04 | 0x08 | Self.largeBulkChunksFlag
        }
    }

    func allows(_ type: LocalCastPacket.PacketType, authenticated: Bool) -> Bool {
        switch self {
        case .pairing:
            return !authenticated && [.authRequest, .authComplete, .heartbeat].contains(type)
        case .viewOnly:
            return !authenticated && [.heartbeat, .keyframeRequest, .disconnect].contains(type)
        case .authenticated:
            guard authenticated else { return false }
            switch type {
            case .inputEvent, .heartbeat, .keyframeRequest, .appListRequest, .streamAppRequest,
                 .windowResize, .focusAppRequest, .isolateAppRequest, .restoreAppsRequest,
                 .qualityUpdate, .clipboardUpdate, .stats, .disconnect, .requestH264, .mediaFeedback,
                 .displayProfile, .mtuProbe:
                return true
            default:
                return false
            }
        }
    }
}

/// Authenticated packet identity includes the sender timestamp. This preserves
/// v2 compatibility with clients which send sequence 0 for control messages.
/// Keep a closed lower bound after eviction so a replay cannot become fresh
/// again. Sender time is compared only with other timestamps from this key.
struct HostReplayWindow {
    private struct Identity: Hashable {
        let type: UInt8
        let sequence: UInt32
        let timestamp: TimeInterval
    }
    private let capacity: Int
    private var recent: Set<Identity> = []
    private var entries: [Identity] = []
    private var next = 0
    private var floor = -Double.infinity

    init(capacity: Int = 2048) { self.capacity = max(1, capacity) }

    mutating func admit(_ packet: LocalCastPacket) -> Bool {
        guard packet.timestamp.isFinite, packet.timestamp > floor else { return false }
        let id = Identity(type: packet.type.rawValue, sequence: packet.sequenceNumber, timestamp: packet.timestamp)
        guard recent.insert(id).inserted else { return false }
        if entries.count < capacity {
            entries.append(id)
        } else {
            let expired = entries[next]
            recent.remove(expired)
            floor = max(floor, expired.timestamp)
            entries[next] = id
            next = (next + 1) % capacity
        }
        return true
    }
}
