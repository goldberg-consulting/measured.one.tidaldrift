import Foundation

/// Only a recent authenticated pong matching a picture already on screen
/// can extend its lifetime. A normal heartbeat only proves network reachability.
struct ViewerPictureRefresh {
    enum Action { case wait, request, timeout }
    var displayedSequence: UInt32?
    private var confirmedAt: Date?
    private var requestedAt: Date?

    mutating func confirmIdle(_ pong: LocalCastPacket, at now: Date, live: Bool) {
        let sent = Date(timeIntervalSince1970: pong.timestamp)
        guard live, (0..<2).contains(now.timeIntervalSince(sent)),
              IdlePicture.confirms(pong.payload, sequence: displayedSequence) else { return }
        confirmedAt = sent
        requestedAt = nil
    }

    mutating func check(at now: Date, mediaAge: TimeInterval, live: Bool) -> Action {
        let idleAge = confirmedAt.map { now.timeIntervalSince($0) } ?? .infinity
        let elapsed = live && idleAge >= 0 ? min(mediaAge, idleAge) : mediaAge
        guard elapsed >= 5, now.timeIntervalSince(requestedAt ?? .distantPast) >= 3 else { return .wait }
        let alreadyRequested = requestedAt != nil
        requestedAt = now
        return live && alreadyRequested && elapsed >= 10 ? .timeout : .request
    }
}
