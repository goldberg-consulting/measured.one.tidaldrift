import Combine
import Foundation

/// The queue serializes sends. Bind each decision to a unique ID so a delayed
/// click, expiry, or cancellation can never approve a subsequent batch.
@MainActor
final class TidalTransferVerification: ObservableObject {
    struct Request: Identifiable {
        let id = UUID()
        let address: String
        let code: String
    }

    @Published private(set) var request: Request?
    private var pending: CheckedContinuation<Bool, Never>?
    private var expiry: Task<Void, Never>?

    func compare(address: String, code: String) async -> Bool {
        guard pending == nil, !Task.isCancelled else { return false }
        let next = Request(address: address, code: code)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending = continuation
                request = next
                expiry = Task {
                    do { try await Task.sleep(for: .seconds(75)) } catch { return }
                    respond(id: next.id, matches: false)
                }
            }
        } onCancel: {
            Task { @MainActor in self.respond(id: next.id, matches: false) }
        }
    }

    func respond(id: UUID, matches: Bool) {
        guard request?.id == id else { return }
        expiry?.cancel()
        expiry = nil
        request = nil
        let answer = pending
        pending = nil
        answer?.resume(returning: matches)
    }
}
