import Foundation

/// End-to-end Path-MTU probing state machine for unlocking 8900 B jumbo UDP
/// datagrams on 2.5GbE/10GbE LANs without breaking standard 1500 B networks.
///
/// Wire format (carried inside `LocalCastPacket.PacketType.mtuProbe`):
/// - Host -> Client probe:
///   `[0x01][probeID: UInt16 BE][targetMTU: UInt16 BE][zero padding...]`
///   Sent unfragmented directly on the UDP socket so the wire datagram equals
///   the candidate byte length (`4000` or `8900`).
/// - Client -> Host ack:
///   `[0x02][probeID: UInt16 BE][receivedDatagramBytes: UInt16 BE]`
struct PathMTUProber: Equatable, Sendable {
    struct Candidate: Equatable, Sendable {
        let datagramBytes: Int
        let pathMTU: Int
    }

    struct ProbeRequest: Equatable, Sendable {
        let probeID: UInt16
        let targetMTU: Int
        let datagramBytes: Int
        let payload: Data
    }

    enum Message: Equatable, Sendable {
        case probe(probeID: UInt16, targetMTU: Int, receivedDatagramBytes: Int)
        case ack(probeID: UInt16, receivedDatagramBytes: Int)
    }

    enum State: Equatable, Sendable {
        case idle
        case probing
        case completed
    }

    static let probeKind: UInt8 = 0x01
    static let ackKind: UInt8 = 0x02
    static let headerSize = 5

    /// Framing + AES-256-GCM overhead outside `LocalCastPacket.payload`:
    /// 10 B `FragmentHeader` + 1 B encryption flag + 12 B GCM nonce + 16 B GCM tag
    /// + 13 B `LocalCastPacket` header = 52 bytes.
    static let wireOverheadBytes = 10 + 1 + 12 + 16 + LocalCastPacket.headerSize

    static let jumboPathMTU = 9000
    static let jumboMinAckBytes = 8800
    static let maxAttemptsPerCandidate = 2
    static let probeInterval: TimeInterval = 1.0

    /// Candidate wire datagram lengths and their corresponding validated path MTUs.
    static let candidates: [Candidate] = [
        Candidate(datagramBytes: 4000, pathMTU: 4028),
        Candidate(datagramBytes: 8900, pathMTU: jumboPathMTU)
    ]

    private(set) var validatedPathMTU: Int?
    private(set) var state: State = .idle

    private var nextProbeID: UInt16 = 1
    private var candidateIndex = 0
    private var attemptsForCurrentCandidate = 0
    private var inFlight: (probeID: UInt16, candidate: Candidate)?
    private var nextProbeAt: TimeInterval = 0

    var hasValidatedJumbo: Bool {
        (validatedPathMTU ?? 0) >= Self.jumboPathMTU
    }

    static func == (lhs: PathMTUProber, rhs: PathMTUProber) -> Bool {
        lhs.validatedPathMTU == rhs.validatedPathMTU
            && lhs.state == rhs.state
            && lhs.nextProbeID == rhs.nextProbeID
            && lhs.candidateIndex == rhs.candidateIndex
            && lhs.attemptsForCurrentCandidate == rhs.attemptsForCurrentCandidate
            && lhs.inFlight?.probeID == rhs.inFlight?.probeID
            && lhs.inFlight?.candidate == rhs.inFlight?.candidate
            && lhs.nextProbeAt == rhs.nextProbeAt
    }

    mutating func reset() {
        validatedPathMTU = nil
        state = .idle
        candidateIndex = 0
        attemptsForCurrentCandidate = 0
        inFlight = nil
        nextProbeAt = 0
    }

    /// Emit the next probe when due, or `nil` while waiting for an ack / cooldown
    /// or after probing has completed for this session.
    mutating func nextProbe(at now: TimeInterval) -> ProbeRequest? {
        guard state != .completed else { return nil }
        guard now >= nextProbeAt else { return nil }
        guard candidateIndex < Self.candidates.count else {
            state = .completed
            inFlight = nil
            return nil
        }
        guard attemptsForCurrentCandidate < Self.maxAttemptsPerCandidate else {
            state = .completed
            inFlight = nil
            return nil
        }

        let candidate = Self.candidates[candidateIndex]
        let probeID = nextProbeID
        nextProbeID = nextProbeID == .max ? 1 : nextProbeID &+ 1
        attemptsForCurrentCandidate += 1
        state = .probing
        inFlight = (probeID: probeID, candidate: candidate)
        nextProbeAt = now + Self.probeInterval

        let payload = Self.encodeProbe(
            probeID: probeID,
            targetMTU: candidate.pathMTU,
            datagramBytes: candidate.datagramBytes
        )
        return ProbeRequest(
            probeID: probeID,
            targetMTU: candidate.pathMTU,
            datagramBytes: candidate.datagramBytes,
            payload: payload
        )
    }

    /// Record a client ack for the active probe. Returns the newly validated
    /// path MTU when it advances, or `nil` if stale, mismatched, or too small.
    @discardableResult
    mutating func receiveAck(probeID: UInt16, receivedDatagramBytes: Int) -> Int? {
        guard let pending = inFlight, pending.probeID == probeID else { return nil }
        let minimumAccepted = pending.candidate.pathMTU >= Self.jumboPathMTU
            ? Self.jumboMinAckBytes
            : max(Self.headerSize, pending.candidate.datagramBytes - 100)
        guard receivedDatagramBytes >= minimumAccepted else { return nil }

        inFlight = nil
        candidateIndex += 1
        attemptsForCurrentCandidate = 0
        nextProbeAt = 0
        if candidateIndex >= Self.candidates.count {
            state = .completed
        }

        if pending.candidate.pathMTU > (validatedPathMTU ?? 0) {
            validatedPathMTU = pending.candidate.pathMTU
            return pending.candidate.pathMTU
        }
        return nil
    }

    static func encodeProbe(probeID: UInt16, targetMTU: Int, datagramBytes: Int) -> Data {
        let payloadLength = max(headerSize, datagramBytes - wireOverheadBytes)
        var data = Data(count: payloadLength)
        data[0] = probeKind
        data[1] = UInt8(truncatingIfNeeded: probeID >> 8)
        data[2] = UInt8(truncatingIfNeeded: probeID)
        let mtu = UInt16(clamping: targetMTU)
        data[3] = UInt8(truncatingIfNeeded: mtu >> 8)
        data[4] = UInt8(truncatingIfNeeded: mtu)
        return data
    }

    static func encodeAck(probeID: UInt16, receivedDatagramBytes: Int) -> Data {
        let bytes = UInt16(clamping: receivedDatagramBytes)
        return Data([
            ackKind,
            UInt8(truncatingIfNeeded: probeID >> 8),
            UInt8(truncatingIfNeeded: probeID),
            UInt8(truncatingIfNeeded: bytes >> 8),
            UInt8(truncatingIfNeeded: bytes)
        ])
    }

    static func decode(_ payload: Data) -> Message? {
        guard payload.count >= headerSize else { return nil }
        let base = payload.startIndex
        let kind = payload[base]
        let probeID = (UInt16(payload[base + 1]) << 8) | UInt16(payload[base + 2])
        let value = Int((UInt16(payload[base + 3]) << 8) | UInt16(payload[base + 4]))
        switch kind {
        case probeKind:
            return .probe(
                probeID: probeID,
                targetMTU: value,
                receivedDatagramBytes: payload.count + wireOverheadBytes
            )
        case ackKind:
            guard payload.count == headerSize else { return nil }
            return .ack(probeID: probeID, receivedDatagramBytes: value)
        default:
            return nil
        }
    }
}
