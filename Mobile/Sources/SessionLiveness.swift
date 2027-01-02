import Foundation

enum SessionLiveness {
    static let localCastProofTimeout: TimeInterval = 12
    static let localCastPictureTimeout: TimeInterval = 60

    enum LocalCastConnectionState: Equatable {
        case connecting, waking, timedOut
    }

    static func localCastConnection(after elapsed: TimeInterval) -> LocalCastConnectionState {
        if elapsed >= 60 { return .timedOut }
        return elapsed >= 10 ? .waking : .connecting
    }

    static let screenSharingHandshakeTimeout: TimeInterval = 12
    static let screenSharingFirstPictureTimeout: TimeInterval = 15
}

/// Owned by the session worker. A decoder gap cannot be healed by a
/// heartbeat about the old picture; wait for another decoded picture.
struct LocalCastPictureLiveness {
    enum Action: Equatable { case wait, request, expired }

    private var refresh = ViewerPictureRefresh()
    private(set) var hasPicture = false
    private var lastPicture: Date?
    private var acceptingIdlePongs = false

    mutating func recordPicture(sequence: UInt32?, at now: Date) {
        if refresh.displayedSequence != sequence {
            refresh = ViewerPictureRefresh()
            refresh.displayedSequence = sequence
        }
        hasPicture = true
        lastPicture = now
        acceptingIdlePongs = true
    }

    mutating func invalidatePicture() {
        acceptingIdlePongs = false
    }

    /// Call only after transport authentication.
    mutating func recordPong(_ pong: LocalCastPacket, at now: Date) {
        guard acceptingIdlePongs else { return }
        let sent = Date(timeIntervalSince1970: pong.timestamp)
        guard (0..<2).contains(now.timeIntervalSince(sent)),
              IdlePicture.confirms(pong.payload, sequence: refresh.displayedSequence) else { return }
        refresh.confirmIdle(pong, at: now, live: true)
        lastPicture = max(lastPicture ?? sent, sent)
    }

    func allowsInput(at now: Date) -> Bool {
        lastPicture.map { now.timeIntervalSince($0) < 3 } ?? false
    }

    func isStalled(at now: Date) -> Bool {
        hasPicture && !allowsInput(at: now)
    }

    mutating func check(at now: Date, waitingSince: Date) -> Action {
        let age = now.timeIntervalSince(lastPicture ?? waitingSince)
        if age >= SessionLiveness.localCastPictureTimeout { return .expired }
        switch refresh.check(at: now, mediaAge: age, live: hasPicture) {
        case .wait: return .wait
        // The shared helper marks an early picture timeout, not a dead transport.
        case .request, .timeout: return .request
        }
    }
}

/// LocalCast sends the current flags on each event, not the flags from key-down.
struct LocalCastHeldKeys {
    private var held: Set<UInt16> = []

    mutating func event(for key: MacKey, down: Bool) -> MacKey {
        if down {
            held.insert(key.code)
            return key
        }
        held.remove(key.code)
        var released = key
        let flag: UInt64
        switch key.code {
        case 54, 55: flag = MacKey.command
        case 56, 60: flag = MacKey.shift
        case 58, 61: flag = MacKey.option
        case 59, 62: flag = MacKey.control
        case 57: flag = 1 << 16 // Caps Lock
        case 63: flag = 1 << 23 // Function
        default: flag = 0
        }
        released.flags &= ~flag
        return released
    }

    mutating func releaseAll() -> [MacKey] {
        defer { held.removeAll() }
        return held.sorted().map { MacKey(code: $0) }
    }
}
