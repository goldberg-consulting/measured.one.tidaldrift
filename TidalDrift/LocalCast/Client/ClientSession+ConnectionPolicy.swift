import Foundation
import Network

/// Connection phase for diagnostics
enum ConnectionPhase: String {
    case resolving = "Resolving host..."
    case connecting = "Connecting..."
    case authenticating = "Authenticating..."
    case waking = "No response yet — waking the remote Mac..."
    case waitingForVideo = "Connected — waiting for video..."
    case streaming = "Streaming"
    case reconnecting = "Reconnecting..."
    case noRoute = "Cannot reach host — check that both Macs are on the same network"
    case firewallBlocked = "No response from host. Check that the Mac is awake, LocalCast is running, and its firewall allows connections."
    case videoTimeout = "The host is responding, but no new picture has arrived."
    case disconnected = "Disconnected"
    case authFailed = "Authentication failed — wrong password"
}

extension ClientSession {
    /// Monitor connection progress and provide diagnostics.
    static let maxDiagnosticDuration: TimeInterval = 60

    /// Silence up to this long is treated as "the host is still waking", not a
    /// firewall problem. A sleeping Mac woken by the pre-connect knock needs
    /// several seconds to run through DarkWake, full wake, and the app's
    /// wake-restart of its UDP listener (measured 5-25s lid-closed), during
    /// which every heartbeat goes unanswered. The old 6s cutoff misdiagnosed
    /// that window as "check Firewall settings".
    private static let wakeGraceDuration: TimeInterval = 25

    /// Keep connection retries alive for the entire attempt, independently of
    /// the point at which the status starts suggesting troubleshooting.
    enum DiagnosticAction: Equatable {
        case stop
        case wait
        case retryConnection(ConnectionPhase)
        case requestVideo
    }

    static func diagnosticAction(
        elapsed: TimeInterval,
        isConnected: Bool,
        hasHeartbeat: Bool,
        hasAuthError: Bool
    ) -> DiagnosticAction {
        guard !isConnected, elapsed < maxDiagnosticDuration else { return .stop }
        guard !hasAuthError else { return .stop }
        if hasHeartbeat {
            return elapsed > 10 ? .requestVideo : .wait
        }
        guard elapsed > 4 else { return .wait }
        return .retryConnection(elapsed > wakeGraceDuration ? .firewallBlocked : .waking)
    }

    struct CandidateRefreshState {
        private(set) var generation: UInt64 = 0
        private var lastRefreshElapsed: TimeInterval = 0

        mutating func invalidate() {
            generation &+= 1
            lastRefreshElapsed = 0
        }

        mutating func beginRefresh(elapsed: TimeInterval, hasHostResponse: Bool) -> UInt64? {
            guard !hasHostResponse, elapsed >= lastRefreshElapsed + 8,
                  elapsed < ClientSession.maxDiagnosticDuration else { return nil }
            lastRefreshElapsed = elapsed
            return generation
        }

        func acceptsResult(generation: UInt64, elapsed: TimeInterval, hasHostResponse: Bool) -> Bool {
            self.generation == generation && !hasHostResponse
                && elapsed >= 0 && elapsed < ClientSession.maxDiagnosticDuration
        }
    }

    static func mergingConnectionCandidates(existing: [String], refreshed: [String], currentAddress: String?) -> [String] {
        let known = Set(existing)
        let additions = refreshed.filter { !known.contains($0) }
        guard !additions.isEmpty else { return existing }
        var seen = Set<String>()
        return ([currentAddress].compactMap { $0 } + additions + existing).filter { seen.insert($0).inserted }
    }

    /// Echo an authenticated host Path-MTU probe with a tiny 5-byte ack reporting
    /// the unfragmented wire datagram size received by this viewer.
    func handleMTUProbe(_ payload: Data, from endpoint: NWEndpoint) {
        guard case .probe(let probeID, _, let receivedDatagramBytes) = PathMTUProber.decode(payload) else { return }
        let ackPayload = PathMTUProber.encodeAck(probeID: probeID, receivedDatagramBytes: receivedDatagramBytes)
        let packet = LocalCastPacket(
            type: .mtuProbe,
            sequenceNumber: UInt32(probeID),
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: ackPayload
        )
        transport.send(packet: packet, to: endpoint)
    }
}
