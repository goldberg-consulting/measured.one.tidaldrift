import AppKit
import Combine

/// Gathers existing LocalCast and trust state for the menu status and the
/// Network Check window. Read-only apart from explicit user actions.
@MainActor
final class NetworkCheckModel: ObservableObject {
    static let shared = NetworkCheckModel()

    @Published private(set) var input = NetworkCheckInput()
    @Published private(set) var statuses: [NetworkCheckStatus] = []
    @Published private(set) var permission: NetworkCheckPermission = .checking
    @Published private(set) var udpError: NetworkCheckUDPError?
    @Published private(set) var peerBeaconActive = false
    @Published private(set) var isRefreshing = false

    private let service = LocalCastService.shared
    private let trust = TrustedNetworks.shared
    private var inspection: NetworkCheckInspection?
    private var unregisteredSince: Date?
    private var inspectionTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var syncQueued = false
    private var cancellables = Set<AnyCancellable>()

    private init() {
        // `isRecoveringHosting` is not published, so read state on the next
        // main-queue turn, after the change that triggered the notification.
        Publishers.MergeMany([
            service.$isHosting.map { _ in () }.eraseToAnyPublisher(),
            service.$isStartingHosting.map { _ in () }.eraseToAnyPublisher(),
            service.$isAdvertisementRegistered.map { _ in () }.eraseToAnyPublisher(),
            service.$hostingError.map { _ in () }.eraseToAnyPublisher(),
            trust.$active.map { _ in () }.eraseToAnyPublisher()
        ])
        .sink { [weak self] in self?.queueSync() }
        .store(in: &cancellables)

        trust.$inventory.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.sync()
                self?.inspect()
            }
            .store(in: &cancellables)
    }

    private func queueSync() {
        guard !syncQueued else { return }
        syncQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.syncQueued = false
                self?.sync()
            }
        }
    }

    func sync() {
        let now = Date()
        if service.isHosting && !service.isAdvertisementRegistered {
            if unregisteredSince == nil {
                unregisteredSince = now
                DispatchQueue.main.asyncAfter(deadline: .now() + NetworkCheckBonjourState.failureThreshold + 0.5) { [weak self] in
                    MainActor.assumeIsolated { self?.sync() }
                }
            }
        } else {
            unregisteredSince = nil
        }
        var next = NetworkCheckInput()
        next.isHosting = service.isHosting
        next.isStartingHosting = service.isStartingHosting
        next.isRecoveringHosting = service.isRecoveringHosting
        next.isAdvertisementRegistered = service.isAdvertisementRegistered
        next.unregisteredDuration = unregisteredSince.map { min(now.timeIntervalSince($0), NetworkCheckBonjourState.failureThreshold) } ?? 0
        next.hostingError = service.hostingError
        next.advertisementFailureWarning = LocalCastService.advertisementFailureWarning
        next.trustedRoute = trust.active
        next.hasDetectedLAN = !trust.inventory.home.isEmpty
        next.waitingNetworkName = NetworkCheckStatus.waitingName(suspended: trust.suspendedRoute, saved: trust.saved)
        next.inspection = inspection
        if next != input {
            input = next
            let evaluated = NetworkCheckStatus.evaluate(next)
            if evaluated != statuses { statuses = evaluated }
        }
    }

    func menuWillOpen() {
        sync()
        inspect()
    }

    func inspect() {
        inspectionTask?.cancel()
        var gateways: [String: String] = [:]
        for link in trust.inventory.home { gateways[link.interface] = link.network.gateway }
        let known = gateways
        inspectionTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { NetworkCheckInspection.read(knownGateways: known) }.value
            guard !Task.isCancelled, let self else { return }
            self.inspection = result
            self.sync()
        }
    }

    // MARK: - Network Check window

    func refreshPanel() async {
        isRefreshing = true
        defer { isRefreshing = false }
        probePermission()
        await trust.refresh()
        guard !Task.isCancelled else { return }
        inspect()
        await inspectionTask?.value
        refreshLiveValues()
    }

    func refreshLiveValues() {
        sync()
        let error = NetworkCheckUDPErrors.shared.last
        if error != udpError { udpError = error }
        let beacon = TidalDriftPeerService.shared.isAdvertising
        if beacon != peerBeaconActive { peerBeaconActive = beacon }
    }

    func probePermission() {
        probeTask?.cancel()
        permission = .checking
        probeTask = Task { [weak self] in
            let result = await NetworkCheckPermissionProbe().run()
            guard !Task.isCancelled else { return }
            self?.permission = result
        }
    }

    func panelClosed() {
        probeTask?.cancel()
        probeTask = nil
    }

    func cancelRecovery() {
        guard service.isRecoveringHosting, !service.isHosting else { return }
        service.stopHosting()
        sync()
    }

    func dismissHostingError() {
        service.hostingError = nil
        sync()
    }

    func report(at date: Date = Date()) -> NetworkCheckReport {
        refreshLiveValues()
        return NetworkCheckReport(
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            date: date, input: input, peerBeaconActive: peerBeaconActive,
            permission: permission, udpError: udpError
        )
    }
}
