import Foundation

/// Why a viewer session stopped trying to reach its host.
enum ViewerDisconnectCause: Equatable {
    case recoveryAbandoned
    case networkUnavailable
    case noResponse

    static func afterRecovery(hasTrustedNetwork: Bool) -> Self {
        hasTrustedNetwork ? .recoveryAbandoned : .networkUnavailable
    }

    /// The initial attempt ends silently at its deadline. Only an unanswered
    /// host counts; a responding host without video keeps Retry Video.
    static func afterDeadline(elapsed: TimeInterval, isConnected: Bool, hasHeartbeat: Bool,
                              hasAuthError: Bool, hasBeenConnected: Bool) -> Self? {
        guard elapsed >= ClientSession.maxDiagnosticDuration, !isConnected, !hasHeartbeat,
              !hasAuthError, !hasBeenConnected else { return nil }
        return .noResponse
    }

    func message(hostName: String) -> String {
        switch self {
        case .recoveryAbandoned:
            return "\(hostName) stopped responding, and TidalDrift couldn’t restore the connection. "
                + "The Mac may be asleep, offline, or no longer hosting."
        case .networkUnavailable:
            return "This Mac lost its trusted network, so the connection to \(hostName) ended. "
                + "Reconnect to that network, then try again."
        case .noResponse:
            return "\(hostName) didn’t respond within \(Int(ClientSession.maxDiagnosticDuration)) seconds. "
                + "Check that it’s awake, LocalCast Host is on, and its firewall allows connections."
        }
    }
}

extension ClientSession {
    /// The cause to show with Reconnect and Close, or nil while the session
    /// is live, still trying, or was closed by the user.
    var reconnectableCause: ViewerDisconnectCause? {
        guard !isConnected, authError == nil, let cause = disconnectCause else { return nil }
        switch (cause, connectionPhase) {
        case (.noResponse, .firewallBlocked):
            return cause
        case (.recoveryAbandoned, .disconnected), (.networkUnavailable, .disconnected):
            return cause
        default:
            return nil
        }
    }
}
