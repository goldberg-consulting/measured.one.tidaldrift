import Foundation

/// Launch recovery waits for trust, not for a series of failed host starts.
/// A real startup error (including a missing password) ends the request.
@MainActor
enum AutoHostRecovery {
    static func run(
        hasPassword: () throws -> Bool,
        refreshTrust: () async -> Bool,
        wait: () async throws -> Void,
        start: () async throws -> Void
    ) async throws {
        guard try hasPassword() else {
            throw LocalCastError.connectionFailed("Set a LocalCast host password in Security settings before starting hosting.")
        }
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
