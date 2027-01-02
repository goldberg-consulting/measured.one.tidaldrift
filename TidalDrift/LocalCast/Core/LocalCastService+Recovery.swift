import Foundation

/// Launch recovery waits for trust, not for a series of failed host starts.
/// A real startup error ends the request.
@MainActor
enum AutoHostRecovery {
    /// Runs launch recovery and returns the message to show as a hosting error, if any.
    static func run(
        hasPassword: () throws -> Bool,
        refreshTrust: () async -> Bool,
        wait: () async throws -> Void,
        start: () async throws -> Void
    ) async -> String? {
        do {
            try await recover(hasPassword: hasPassword, refreshTrust: refreshTrust, wait: wait, start: start)
            return nil
        } catch is CancellationError {
            // Manual stop/start superseded the launch request.
            return nil
        } catch {
            return Task.isCancelled ? nil : error.localizedDescription
        }
    }

    private static func recover(
        hasPassword: () throws -> Bool,
        refreshTrust: () async -> Bool,
        wait: () async throws -> Void,
        start: () async throws -> Void
    ) async throws {
        // Auto-host is on by default, so a Mac that was never set up for
        // hosting skips it quietly. Keychain read errors still propagate.
        guard try hasPassword() else { return }
        while !Task.isCancelled {
            let trusted = await refreshTrust()
            try Task.checkCancellation()
            if trusted {
                try await start()
                return
            }
            try await wait()
        }
    }
}
