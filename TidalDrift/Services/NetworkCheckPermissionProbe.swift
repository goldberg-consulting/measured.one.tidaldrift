import Foundation
import Network

enum NetworkCheckPermission: Equatable {
    case checking
    case allowed
    case denied
    case notRequired
    case unknown

    var summary: String {
        switch self {
        case .checking: return "Checking…"
        case .allowed: return "Allowed"
        case .denied: return "Not allowed"
        case .notRequired: return "Not required on this macOS version"
        case .unknown: return "Couldn’t determine"
        }
    }

    var detail: String? {
        switch self {
        case .denied:
            return "Turn on TidalDrift in System Settings → Privacy & Security → Local Network."
        case .unknown:
            return "macOS gave no clear answer. Check System Settings → Privacy & Security → Local Network."
        default:
            return nil
        }
    }
}

/// Collects browser events. A browser reports `.ready` before macOS applies a
/// denial, so `.ready` only counts once the observation window has passed.
struct NetworkCheckProbeState: Equatable {
    enum Phase: Equatable { case starting, ready, denied, waiting, failed }
    var phase: Phase = .starting
    var sawService = false

    /// `kDNSServiceErr_PolicyDenied`, which macOS reports when access is off.
    static let policyDenied: Int32 = -65570

    static func isPolicyDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error { return code == policyDenied }
        return false
    }

    mutating func apply(_ state: NWBrowser.State) {
        switch state {
        case .ready: phase = .ready
        case .waiting(let error): phase = Self.isPolicyDenied(error) ? .denied : .waiting
        case .failed(let error): phase = Self.isPolicyDenied(error) ? .denied : .failed
        default: break
        }
    }

    var isConclusive: Bool { phase == .denied || phase == .failed || (phase == .ready && sawService) }

    var result: NetworkCheckPermission {
        switch phase {
        case .denied: return .denied
        case .ready: return .allowed
        case .starting, .waiting, .failed: return .unknown
        }
    }
}

/// One-shot, browse-only Bonjour probe on physical interfaces. It never
/// advertises and discards the services it sees.
@MainActor
final class NetworkCheckPermissionProbe {
    static let serviceType = "_tidaldrift._tcp"
    static let window: TimeInterval = 2

    private var browser: NWBrowser?
    private var state = NetworkCheckProbeState()
    private var continuation: CheckedContinuation<NetworkCheckPermission, Never>?
    private var timeout: Task<Void, Never>?

    func run() async -> NetworkCheckPermission {
        guard #available(macOS 15, *) else { return .notRequired }
        guard continuation == nil else { return .unknown }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .unknown); return }
                self.continuation = continuation
                start()
            }
        } onCancel: {
            Task { @MainActor in self.finish(.unknown) }
        }
    }

    private func start() {
        let parameters = NWParameters()
        LocalLink.restrict(parameters, routed: false)
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: "local."), using: parameters)
        browser.stateUpdateHandler = { [weak self, weak browser] update in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.state.apply(update)
                self.finishIfConclusive()
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser, !results.isEmpty else { return }
                self.state.sawService = true
                self.finishIfConclusive()
            }
        }
        self.browser = browser
        browser.start(queue: .main)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.window))
            guard !Task.isCancelled, let self else { return }
            self.finish(self.state.result)
        }
    }

    private func finishIfConclusive() {
        if state.isConclusive { finish(state.result) }
    }

    private func finish(_ result: NetworkCheckPermission) {
        timeout?.cancel()
        timeout = nil
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        continuation?.resume(returning: result)
        continuation = nil
    }
}
