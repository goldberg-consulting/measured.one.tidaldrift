import Foundation

enum SessionLiveness {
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
        acceptingIdlePongs && now.timeIntervalSince(lastPicture ?? .distantPast) < 3
    }

    func isStalled(at now: Date) -> Bool {
        hasPicture && !allowsInput(at: now)
    }

    mutating func check(at now: Date, waitingSince: Date) -> ViewerPictureRefresh.Action {
        refresh.check(at: now, mediaAge: now.timeIntervalSince(lastPicture ?? waitingSince), live: hasPicture)
    }
}
