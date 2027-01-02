import Foundation
import Combine
import Network
import AppKit
import CoreGraphics
import IOKit.pwr_mgt
import OSLog

// LocalCast captures desktops, windows, and apps with ScreenCaptureKit,
// hardware VideoToolbox codecs, and Metal presentation. The separate system
// Screen Sharing connection remains available through ScreenShareConnectionService.

@MainActor
protocol LocalCastServiceDelegate: AnyObject {
    func localCastDidStartHosting()
    func localCastDidStopHosting()
    func localCastDidConnect(to device: DiscoveredDevice)
    func localCastDidDisconnect(from device: DiscoveredDevice, reason: LocalCastDisconnectReason)
    func localCastDidReceiveStats(_ stats: LocalCastStats)
}

enum LocalCastDisconnectReason {
    case userInitiated
    case connectionLost
    case remoteEnded
    case error(String)
}

struct LocalCastStats {
    let latencyMs: Double
    let fps: Int
    var decodedFPS = 0
    var displayedFPS = 0
    let bitrateMbps: Double
    // Verification fields for the live HUD: what is actually being streamed,
    // so settings changes (resolution, codec, region-aware) are observable.
    var resolution: CGSize = .zero
    var codec: String = "—"
    var mode: String = "—"          // "Full-frame", "Region tiles", or "Mixed"
    var droppedPerSec: Int = 0
    var bufferDepth: Int = 0
    var fecRecoveredPerSec: Int = 0
    var decodeFailuresPerSec: Int?
    var presentationSkipsPerSec: Int?
    var decodeP95Ms: Double?
    var displayIntervalP95Ms: Double?
    var refinementCount: Int?
    var decodeOverloads: Int?
}

struct LocalCastConnection: Identifiable {
    let id: UUID
    let device: DiscoveredDevice
    let startTime: Date
    var clientName: String { device.name }
}

/// Bounded exponential backoff schedule for restarting LocalCast hosting after
/// system wake or transient network loss while Wi-Fi, DHCP, and ARP settle.
struct WakeRestartRetryPolicy: Equatable {
    let initialDelay: TimeInterval
    let maxDelay: TimeInterval
    let maxElapsed: TimeInterval
    let maxAttempts: Int

    static let `default` = WakeRestartRetryPolicy(
        initialDelay: 1.0,
        maxDelay: 8.0,
        maxElapsed: 30.0,
        maxAttempts: 8
    )

    /// Returns the delay before the next attempt after a failed attempt
    /// (1-indexed), or `nil` when the retry budget is exhausted.
    func nextDelay(afterAttempt attempt: Int, elapsed: TimeInterval) -> TimeInterval? {
        guard attempt >= 1, attempt < maxAttempts else { return nil }
        let remaining = maxElapsed - elapsed
        guard remaining > 0 else { return nil }
        let exponential = initialDelay * pow(2.0, Double(attempt - 1))
        let capped = min(exponential, maxDelay)
        return min(capped, remaining)
    }
}

@MainActor
class LocalCastService: ObservableObject {
    static let shared = LocalCastService()
    let logger = Logger(subsystem: "com.tidaldrift", category: "LocalCastService")

    @Published var isHosting = false
    @Published private(set) var viewerState: HostSession.ViewerState = .waiting
    var isSharing: Bool { isHosting && viewerState == .streaming }
    var viewerStatus: String {
        switch viewerState {
        case .waiting: return "Ready for a viewer"
        case .connecting: return "Viewer connected. Starting capture…"
        case .streaming: return "Sharing with a viewer"
        case .paused: return "Capture paused"
        }
    }
    @Published private(set) var isStartingHosting = false
    @Published private(set) var isApplyingSettings = false
    @Published var hostingError: String?
    private var pendingSettingsApply: Task<Void, Never>?
    private var settingsApplyGeneration: UInt64 = 0
    private var hostingGeneration: UInt64 = 0
    @Published var activeConnections: [LocalCastConnection] = []
    @Published var currentStats: LocalCastStats?
    
    /// Whether authentication is active for the current hosting session.
    @Published var isAuthEnabled = false

    /// Human-readable name of what this host is currently sharing
    /// ("Entire Desktop" or an app/window name). Drives the menu-bar label.
    @Published var shareTargetName = "Entire Desktop"
    
    /// Live-adjustable streaming quality. Changes are pushed to the active
    /// host session immediately via Combine observation.
    let streamingTuning = StreamingTuning()

    weak var delegate: LocalCastServiceDelegate?
    var configuration: LocalCastConfiguration = .default

    private var hostSession: HostSession?

    var networkDiagnostics: UDPTransport.SendDiagnostics? { hostSession?.networkDiagnostics }
    private var currentHostTarget: HostCaptureTarget = .fullDisplay
    private var tuningSubscription: AnyCancellable?
    private var advertisementProcess: Process?
    private let serviceType = "_tidaldrift-cast._udp"

    /// Watchdog state for the dns-sd advertisement. The registration lives
    /// only as long as the helper process, and the TXT `ip=` (which client
    /// discovery prefers over a hostname resolve) is baked in at launch. The
    /// peer beacon (TidalDriftPeerService) already hardens against both
    /// failure modes; the LocalCast ad previously had neither, so a dead
    /// helper or a DHCP change silently made the host undiscoverable or
    /// advertised a stale address while `isHosting` stayed true.
    private var advertisementMonitor: Timer?
    private var advertisementPipe: Pipe?
    private var advertisedIP: String?
    private var advertisedName: String?
    private var advertisedAuthEnabled = false
    private var advertisementRegistered = false
    private var advertisementLaunchedAt: Date?
    private var advertisementFailedAttempts = 0
    @Published private(set) var isAdvertisementRegistered = false
    static let advertisementRegistrationGrace: TimeInterval = 5
    static let advertisementFailureWarning =
        "Metal hosting is running, but Bonjour advertisement failed to register. Devices can still connect by IP address."

    /// In-flight teardown from `stopHosting`. `startHosting` awaits it so a
    /// quick stop-then-start cannot bind a second listener on port 5904 while
    /// the old one is still closing (two live UDP listeners on one port
    /// mis-deliver datagrams).
    private var stopTask: Task<Void, Never>?
    
    private struct PendingHostingRecovery {
        let target: HostCaptureTarget
        let shareTargetName: String
    }

    private var pendingRecovery: PendingHostingRecovery?
    private var wakeRecoveryTask: Task<Void, Never>?
    private var wakeRecoveryGeneration: UInt64 = 0
    @Published private var autoHostTask: Task<Void, Never>?
    private var autoHostGeneration: UInt64 = 0
    var isAutoHostPending: Bool { autoHostTask != nil }
    var isRecoveringHosting: Bool { pendingRecovery != nil || wakeRecoveryTask != nil || isAutoHostPending }

    /// Strong references to active viewer window controllers so they (and their
    /// input-capture event monitors) survive for the lifetime of the window.
    private var activeViewerControllers: [LocalCastViewerWindowController] = []
    var hasMetalActivity: Bool {
        isHosting || isStartingHosting || isRecoveringHosting
            || !activeViewerControllers.isEmpty || !openingViewers.isEmpty
    }

    func trustChanged() {
        guard hasMetalActivity else { return }
        stopHosting()
        closeViewers()
        hostingError = "Metal stopped because the trusted network changed."
    }

    /// Suspend active hosting while the Mac has no reachable LAN gateway
    /// (typical during lid-close sleep/wake before Wi-Fi finishes DHCP/ARP),
    /// preserving the intent to restore hosting once the trusted route returns.
    func trustSuspendedOffline() {
        guard isHosting || isStartingHosting || pendingRecovery != nil else { return }
        if pendingRecovery == nil {
            pendingRecovery = PendingHostingRecovery(target: currentHostTarget, shareTargetName: shareTargetName)
        }
        guard isHosting || hostSession != nil else { return }
        logger.info("Trusted network temporarily offline — suspending LocalCast hosting until network returns")
        tearDownHostingForRecovery(notifyDelegate: isHosting)
    }

    /// Automatically restore hosting that was suspended for sleep or transient
    /// offline link loss once the trusted route returns.
    func trustedNetworkRestored() {
        guard pendingRecovery != nil, !isHosting else { return }
        logger.info("Trusted network restored — resuming LocalCast hosting")
        Task { await self.restartHostingAfterNetworkLoss() }
    }

    /// Rebind listeners and refresh Bonjour when local interfaces change on the
    /// exact same trusted gateway (for example, Ethernet plugged/unplugged while
    /// Wi-Fi stays on the same trusted LAN).
    func trustedInterfacesChanged() {
        guard isHosting || pendingRecovery != nil else { return }
        logger.info("Trusted LAN interfaces changed — rebinding LocalCast listeners and advertisement")
        Task { await self.restartHostingAfterNetworkLoss() }
    }

    func refreshAdvertisementIfHosting() {
        guard isHosting else { return }
        advertiseLocalCast(port: LocalCastConfiguration.hostPort, authEnabled: advertisedAuthEnabled)
    }

    func closeViewers() {
        openingViewers.values.forEach { $0.cancel() }
        activeViewerControllers.forEach { $0.close() }
    }

    private var openingViewers: [String: Task<LocalCastViewerWindowController, Error>] = [:]

    
    
    private init() {
        // Observe tuning changes and forward to the active host session.
        // Debounce to 50ms so rapid slider drags don't flood the encoder.
        tuningSubscription = streamingTuning.objectWillChange
            .debounce(for: .milliseconds(50), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                // objectWillChange fires *before* the value changes,
                // so dispatch async to read the new values.
                Task { @MainActor in
                    self.streamingTuning.saveToDefaults()
                    self.applyTuningToHostSession()
                }
            }

        observeWake()
    }

    /// Full-wake notifications supplement the watchdog's elapsed-sleep check.
    /// IOKit does not guarantee notifications for network-triggered DarkWake.
    private let powerMonitor = SystemPowerMonitor()
    private var resumeDetector = SystemResumeDetector()

    /// Post-wake keep-awake assertion (kIOPMAssertNetworkClientActive holds
    /// dark wake on AC power). Taken for a bounded window at each wake while
    /// hosting, so the machine survives past the DarkWake linger long enough
    /// for the knocking viewer to connect; the host session then takes its
    /// own session-scoped assertion. Auto-releases via the assertion timeout,
    /// so an unanswered stray wake cannot pin the machine awake.
    private var wakeGraceAssertion = IOPMAssertionID(0)
    private static let wakeGraceSeconds = 180.0

    /// Handle pre-sleep teardown and post-wake recovery. The watchdog handles
    /// resumptions where the full-wake notification is absent, including
    /// network-triggered DarkWake.
    private func observeWake() {
        powerMonitor.onSleep = { [weak self] in
            MainActor.assumeIsolated {
                self?.handleSystemWillSleep()
            }
        }
        powerMonitor.onWake = { [weak self] in
            Task { @MainActor in
                guard let self, self.isHosting || self.pendingRecovery != nil,
                      self.resumeDetector.shouldRecover(notified: true) else { return }
                self.logger.info("⏰ System fully awake — restarting LocalCast hosting and advertisement")
                self.holdWakeGraceAssertion()
                await self.restartHostingAfterNetworkLoss()
            }
        }
        powerMonitor.start()
    }

    private func handleSystemWillSleep() {
        resumeDetector.noteSleep()
        guard isHosting || isStartingHosting || pendingRecovery != nil || wakeRecoveryTask != nil else { return }
        if pendingRecovery == nil {
            pendingRecovery = PendingHostingRecovery(target: currentHostTarget, shareTargetName: shareTargetName)
        }
        cancelAutoHost()
        wakeRecoveryGeneration &+= 1
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil
        releaseWakeGraceAssertion()
        logger.info("🌙 System will sleep — tearing down LocalCast session cleanly before suspension")
        let wasHosting = isHosting
        hostSession?.prepareForSystemSleep()
        tearDownHostingForRecovery(notifyDelegate: wasHosting)
        // Keep the clock-delta watchdog armed across sleep so network-triggered
        // DarkWake (which may omit kIOMessageSystemHasPoweredOn and keep
        // Ethernet up) still detects elapsed suspension and restores hosting.
        startAdvertisementMonitor()
    }

    private func releaseWakeGraceAssertion() {
        if wakeGraceAssertion != 0 {
            IOPMAssertionRelease(wakeGraceAssertion)
            wakeGraceAssertion = 0
        }
    }

    private func holdWakeGraceAssertion() {
        releaseWakeGraceAssertion()
        let properties: [String: Any] = [
            kIOPMAssertionTypeKey: kIOPMAssertNetworkClientActive,
            kIOPMAssertionLevelKey: kIOPMAssertionLevelOn,
            kIOPMAssertionNameKey: "TidalDrift LocalCast awaiting viewer after wake",
            kIOPMAssertionTimeoutKey: Self.wakeGraceSeconds,
            kIOPMAssertionTimeoutActionKey: kIOPMAssertionTimeoutActionRelease
        ]
        var id = IOPMAssertionID(0)
        if IOPMAssertionCreateWithProperties(properties as CFDictionary, &id) == kIOReturnSuccess {
            wakeGraceAssertion = id
        }
    }
    
    /// Push current tuning values to the active host session.
    private func applyTuningToHostSession() {
        guard isHosting, let session = hostSession else { return }
        session.updateStreamingQuality(streamingTuning)
    }

    // MARK: - Host Mode

    func startHostingAtLaunch() {
        guard !isHosting, !isStartingHosting, !isRecoveringHosting else { return }
        hostingError = nil
        let generation = autoHostGeneration
        autoHostTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.autoHostGeneration == generation { self.autoHostTask = nil }
            }
            let failure = await AutoHostRecovery.run(
                hasPassword: { try LocalCastPasswordStore.host.load()?.isEmpty == false },
                refreshTrust: {
                    await TrustedNetworks.shared.refresh()
                    return TrustedNetworks.shared.active != nil
                },
                wait: { try await Task.sleep(for: .seconds(5)) },
                start: { try await self.startHosting(target: .fullDisplay, fromRecovery: true, trustAlreadyRefreshed: true) }
            )
            guard let failure, !Task.isCancelled, self.autoHostGeneration == generation else { return }
            self.hostingError = failure
        }
    }

    private func cancelAutoHost() {
        autoHostGeneration &+= 1
        autoHostTask?.cancel()
        autoHostTask = nil
    }

    func startHosting(display: CGDirectDisplayID? = nil) async throws {
        try await startHosting(target: .fullDisplay)
    }

    /// Per-window hosting: share a single window.
    func startHostingWindow(windowID: CGWindowID, windowTitle: String) async throws {
        try await startHosting(target: .window(windowID, title: windowTitle))
    }

    /// Per-app hosting: share a single app.
    func startHostingApp(processID: pid_t, appName: String) async throws {
        try await startHosting(target: .app(processID, name: appName))
    }

    // MARK: - Host-side share target selection

    /// Apps on this Mac that can be shared (have a visible, titled window).
    /// Requires Screen Recording permission; returns [] if denied.
    func listShareableApps() async -> [RemoteAppInfo] {
        (try? await HostSession.enumerateShareableApps()) ?? []
    }

    /// Share the entire desktop. Starts hosting if not already running, otherwise
    /// retargets the live stream.
    func shareEntireDesktop() async {
        await setShareTarget(.fullDisplay, name: "Entire Desktop")
    }

    /// Share a single app. Starts hosting if not already running, otherwise
    /// retargets the live stream.
    func shareApp(processID: pid_t, appName: String) async {
        await setShareTarget(.app(processID, name: appName), name: appName)
    }

    /// Share a single window.
    func shareWindow(windowID: CGWindowID, windowTitle: String) async {
        await setShareTarget(.window(windowID, title: windowTitle), name: windowTitle)
    }

    private func setShareTarget(_ target: HostCaptureTarget, name: String) async {
        if isHosting, let session = hostSession {
            currentHostTarget = target
            await session.retarget(to: target)
            shareTargetName = name
        } else {
            do {
                try await startHosting(target: target)
                shareTargetName = name
            } catch {
                logger.error("Failed to start hosting for share target: \(error.localizedDescription)")
            }
        }
    }

    private func startHosting(
        target: HostCaptureTarget, fromRecovery: Bool = false, trustAlreadyRefreshed: Bool = false
    ) async throws {
        guard !isHosting, !isStartingHosting else { return }
        if !fromRecovery {
            cancelAutoHost()
            pendingRecovery = nil
            wakeRecoveryGeneration &+= 1
            wakeRecoveryTask?.cancel()
            wakeRecoveryTask = nil
        }
        isStartingHosting = true
        hostingGeneration &+= 1
        let generation = hostingGeneration
        defer { isStartingHosting = false }
        hostingError = nil
        if trustAlreadyRefreshed {
            try TrustedNetworks.shared.requireCurrentTrust()
        } else {
            try await TrustedNetworks.shared.requireTrust()
        }
        guard generation == hostingGeneration else { throw CancellationError() }
        reloadConfigurationFromDefaults()
        if configuration.requireAuthentication, try LocalCastPasswordStore.host.load() == nil {
            let message = "Set a Metal Streaming password in Security settings before starting authenticated hosting."
            hostingError = message
            throw LocalCastError.connectionFailed(message)
        }
        // Let any in-flight stop release port 5904 before rebinding.
        await stopTask?.value
        guard generation == hostingGeneration, !Task.isCancelled else { throw CancellationError() }
        stopTask = nil

        currentHostTarget = target
        let permissions = LocalCastPermissions()

        if !(await permissions.requestScreenCaptureIfNeeded()) {
            logger.info("Screen Recording denied -- waiting for user to grant in System Settings")
            let granted = await permissions.waitForScreenCaptureGrant(maxWait: 30)
            if !granted {
                throw LocalCastError.permissionDenied(.screenCapture)
            }
        }

        guard generation == hostingGeneration, !Task.isCancelled else { throw CancellationError() }
        await permissions.checkPermissions()
        if configuration.requireAuthentication, !permissions.accessibilityGranted {
            logger.warning("Accessibility permission not granted -- input forwarding disabled")
            permissions.requestAccessibilityPermission()
        }
        
        reloadConfigurationFromDefaults()

        guard let hostPassword = try LocalCastPasswordStore.host.load(), !hostPassword.isEmpty else {
            throw LocalCastError.connectionFailed("Set a Metal Streaming password in Security settings.")
        }
        self.isAuthEnabled = true

        // Use saved live tuning if the user has tuned it; otherwise initialize
        // from the quality preset. This keeps restart-to-apply from resetting
        // the slider/overrides back to "auto".
        if !streamingTuning.loadFromDefaults() {
            streamingTuning.syncFrom(configuration)
        }
        
        let session = HostSession(configuration: configuration, password: hostPassword)
        session.onViewerStateChanged = { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.hostSession === session else { return }
                self.updateViewerState(from: session)
            }
        }
        session.onSettingsApplyFailed = { [weak self] message in
            Task { @MainActor in self?.hostingError = message }
        }
        // When the client picks a window/app, keep our restart target in sync so
        // a later resolution/codec restart keeps streaming the same target.
        session.onClientRetarget = { [weak self] newTarget, name in
            Task { @MainActor in
                guard let self else { return }
                self.currentHostTarget = newTarget
                self.shareTargetName = name
            }
        }
        // Rebind when the listener dies underneath the session. System sleep
        // kills the UDP socket; on machines that only reach DarkWake (lid
        // closed, network wake) NSWorkspace.didWakeNotification never fires,
        // so this and the watchdog below are what bring hosting back.
        session.onTransportDied = { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.hostSession === session, self.isHosting else { return }
                self.logger.warning("🔌 LocalCast listener died — rebinding")
                await self.restartHostingAfterNetworkLoss()
            }
        }
        try await session.start(target: target)

        guard generation == hostingGeneration, !Task.isCancelled else {
            await session.stop()
            throw CancellationError()
        }
        guard !session.isListenerDead else {
            await session.stop()
            throw LocalCastError.connectionFailed(
                "LocalCast UDP listener could not stay ready on port \(LocalCastConfiguration.hostPort)."
            )
        }
        session.updateStreamingQuality(streamingTuning)
        advertiseLocalCast(port: LocalCastConfiguration.hostPort, authEnabled: true)

        self.hostSession = session
        self.isHosting = true
        self.viewerState = session.viewerState
        if session.hasActiveClient { updateViewerState(from: session) }
        delegate?.localCastDidStartHosting()
        logger.info("Hosting started")
    }

    private func updateViewerState(from session: HostSession) {
        viewerState = session.viewerState
        // The post-wake hold only bridges the wait for a viewer. Keep it
        // while graphics wake, then rely on the stream's own power assertion.
        if viewerState != .connecting { releaseWakeGraceAssertion() }
    }

    /// Reload every setting that affects a new capture/encoder/transport
    /// session. These values are edited via `@AppStorage` in
    /// LocalCastSettingsView; keeping this in one place prevents "settings say
    /// 1080p/H.264 but the stream is still 4K/HEVC" mismatches.
    private func reloadConfigurationFromDefaults() {
        configuration = LocalCastConfiguration.load(from: .standard)
    }

    /// Coalesce settings edits independently of the settings view's lifetime.
    /// Only capture and the encoder rebuild; viewers retain authentication,
    /// transport, and in-flight clipboard transfers.
    func scheduleStreamingSettingsApply() {
        guard isHosting else { return }
        hostSession?.cancelDimensionUpdate()
        pendingSettingsApply?.cancel()
        settingsApplyGeneration &+= 1
        let applyGeneration = settingsApplyGeneration
        pendingSettingsApply = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 600_000_000) } catch { return }
            guard let self, self.isHosting, let session = self.hostSession,
                  applyGeneration == self.settingsApplyGeneration else { return }
            self.isApplyingSettings = true
            defer {
                if applyGeneration == self.settingsApplyGeneration {
                    self.isApplyingSettings = false
                }
            }
            self.reloadConfigurationFromDefaults()
            await session.updateRuntimeConfiguration(self.configuration)
        }
    }

    func applyLiveResilienceSettingsFromDefaults() {
        scheduleStreamingSettingsApply()
    }

    private func tearDownHostingForRecovery(notifyDelegate: Bool) {
        let oldSession = hostSession
        let previousStop = stopTask
        pendingSettingsApply?.cancel()
        pendingSettingsApply = nil
        settingsApplyGeneration &+= 1
        isApplyingSettings = false
        isHosting = false
        viewerState = .waiting
        isAuthEnabled = false
        stopAdvertisement()
        hostSession = nil
        hostingGeneration &+= 1
        stopTask = Task {
            await previousStop?.value
            await oldSession?.stop()
        }
        if notifyDelegate {
            delegate?.localCastDidStopHosting()
        }
    }

    /// A dead listener or sleep/offline interruption needs a complete restart
    /// with bounded retries while Wi-Fi, DHCP, and ARP settle.
    private func restartHostingAfterNetworkLoss(retryPolicy: WakeRestartRetryPolicy = .default) async {
        guard isHosting || pendingRecovery != nil else { return }
        // A listener-failure callback can beat the watchdog after sleep.
        // Preserve the same bounded grace before resetting its clock baseline.
        if resumeDetector.shouldRecover() { holdWakeGraceAssertion() }

        let recovery = pendingRecovery ?? PendingHostingRecovery(
            target: currentHostTarget,
            shareTargetName: shareTargetName
        )
        pendingRecovery = recovery
        streamingTuning.saveToDefaults()

        wakeRecoveryGeneration &+= 1
        let recoveryGeneration = wakeRecoveryGeneration
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil

        if isHosting || hostSession != nil {
            tearDownHostingForRecovery(notifyDelegate: isHosting)
        }
        await stopTask?.value
        guard recoveryGeneration == wakeRecoveryGeneration, pendingRecovery != nil else { return }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runWakeRestartLoop(
                recovery: recovery,
                generation: recoveryGeneration,
                policy: retryPolicy
            )
        }
        wakeRecoveryTask = task
        await task.value
    }

    private func runWakeRestartLoop(
        recovery: PendingHostingRecovery,
        generation: UInt64,
        policy: WakeRestartRetryPolicy
    ) async {
        let startedAt = ProcessInfo.processInfo.systemUptime
        var attempt = 0

        while !Task.isCancelled, generation == wakeRecoveryGeneration, pendingRecovery != nil {
            attempt += 1
            do {
                try await startHosting(target: recovery.target, fromRecovery: true)
                shareTargetName = recovery.shareTargetName
                pendingRecovery = nil
                hostingError = nil
                if generation == wakeRecoveryGeneration { wakeRecoveryTask = nil }
                return
            } catch is CancellationError {
                if generation == wakeRecoveryGeneration { wakeRecoveryTask = nil }
                return
            } catch {
                guard !Task.isCancelled, generation == wakeRecoveryGeneration, pendingRecovery != nil else {
                    if generation == wakeRecoveryGeneration { wakeRecoveryTask = nil }
                    return
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
                if let delay = policy.nextDelay(afterAttempt: attempt, elapsed: elapsed) {
                    logger.warning("Hosting restart attempt \(attempt) failed (\(error.localizedDescription)); retrying in \(String(format: "%.1f", delay))s")
                    try? await Task.sleep(for: .seconds(delay))
                } else {
                    if generation == wakeRecoveryGeneration { wakeRecoveryTask = nil }
                    guard hostSession == nil else { return }
                    resumeDetector.noteRecoveryFailed()
                    releaseWakeGraceAssertion()
                    hostingError = error.localizedDescription
                    logger.error("Failed to restart hosting after \(attempt) attempts: \(error.localizedDescription)")
                    return
                }
            }
        }
        if generation == wakeRecoveryGeneration { wakeRecoveryTask = nil }
    }

    func restartAfterPasswordChange() async throws {
        let target = currentHostTarget
        let name = shareTargetName
        stopHosting()
        do {
            try await startHosting(target: target)
            shareTargetName = name
        } catch {
            throw LocalCastError.connectionFailed("Password saved. Hosting stopped. " + error.localizedDescription)
        }
    }

    func stopHosting() {
        let hadRecovery = isRecoveringHosting
        cancelAutoHost()
        pendingRecovery = nil
        wakeRecoveryGeneration &+= 1
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil
        hostingGeneration &+= 1
        pendingSettingsApply?.cancel()
        pendingSettingsApply = nil
        settingsApplyGeneration &+= 1
        isApplyingSettings = false
        releaseWakeGraceAssertion()
        if hadRecovery, !isHosting, !isStartingHosting {
            stopAdvertisement()
            return
        }
        guard isHosting || isStartingHosting else { return }
        self.isHosting = false
        self.viewerState = .waiting
        self.isAuthEnabled = false
        self.shareTargetName = "Entire Desktop"
        stopAdvertisement()

        let previousStop = stopTask
        let session = self.hostSession
        self.hostSession = nil
        stopTask = Task {
            await previousStop?.value
            await session?.stop()
        }

        delegate?.localCastDidStopHosting()
        logger.info("Hosting stopped")
    }

    struct AdvertisementSpec {
        let displayName: String
        var serviceType = "_tidaldrift-cast._udp"
        let port: UInt16
        let appVersion: String
        let codec: LocalCastConfiguration.Codec
        let fps: Int
        let ip: String
        let authEnabled: Bool
        var peerId: String?
        var customDisplayName = ""
    }

    nonisolated static func advertisedServiceName(
        customDisplayName: String,
        fallbackName: String = NetworkUtils.sanitizedComputerName
    ) -> String {
        let sanitized = NetworkUtils.sanitizeServiceName(customDisplayName)
        return sanitized.isEmpty ? fallbackName : sanitized
    }

    nonisolated static func advertisementArguments(for spec: AdvertisementSpec, lanInterface: String? = nil) -> [String] {
        var args = (lanInterface.map { ["-i", $0] } ?? []) + [
            "-R", spec.displayName, spec.serviceType, "local.", "\(spec.port)",
            "version=\(spec.appVersion)",
            "codec=\(spec.codec == .hevc ? "hevc" : "h264")",
            "fps=\(spec.fps)",
            "ip=\(spec.ip)",
            "auth=\(spec.authEnabled ? "1" : "0")"
        ]
        if let peerId = spec.peerId, !peerId.isEmpty {
            args.append("peerId=\(peerId)")
        }
        let trimmedCustom = spec.customDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            args.append("tdname=\(trimmedCustom)")
        }
        return args
    }

    nonisolated static func advertisementLineConfirmsRegistration(_ line: String) -> Bool {
        line.localizedCaseInsensitiveContains("registered and active")
    }

    nonisolated static func advertisementLineIndicatesFailure(_ line: String) -> Bool {
        line.localizedCaseInsensitiveContains("DNSServiceRegister failed")
            || line.localizedCaseInsensitiveContains("register failed")
    }

    private func advertiseLocalCast(port: UInt16, authEnabled: Bool, resetFailureCount: Bool = true) {
        let customName = AppState.shared.settings.tidalDriftDisplayName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = Self.advertisedServiceName(customDisplayName: customName)
        stopAdvertisement()
        if resetFailureCount { advertisementFailedAttempts = 0 }

        guard let route = MetalTrust.shared.current else { return }
        let ip = route.source
        // Preserve the existing opt-in tunnel advert. A stale LAN route
        // must never fall back to an all-interface registration.
        if !route.tunnel {
            guard NetworkUtils.lanInterfaces().contains(where: {
                $0.name == route.interface && $0.endpoint.address == ip
            }) else { return }
        }
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let spec = AdvertisementSpec(
            displayName: displayName, serviceType: serviceType, port: port,
            appVersion: appVersion, codec: configuration.codec, fps: configuration.targetFrameRate,
            ip: ip, authEnabled: authEnabled, peerId: TidalDriftPeerService.localPeerId,
            customDisplayName: customName
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dns-sd")
        process.arguments = Self.advertisementArguments(for: spec, lanInterface: route.tunnel ? nil : route.interface)
        let pipe = attachAdvertisementPipe(to: process, displayName: displayName)

        advertisementRegistered = false
        isAdvertisementRegistered = false
        advertisementLaunchedAt = Date()

        do {
            try process.run()
            advertisementProcess = process
            advertisementPipe = pipe
            advertisedIP = ip
            advertisedName = displayName
            advertisedAuthEnabled = authEnabled
            let codecName = configuration.codec == .hevc ? "hevc" : "h264"
            logger.info("LocalCast advertising: \(displayName) on port \(port) [\(codecName), \(self.configuration.targetFrameRate)fps, ip=\(ip)]")
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            advertisementFailedAttempts += 1
            hostingError = Self.advertisementFailureWarning
            logger.error("Failed to start Bonjour advertisement: \(error.localizedDescription)")
        }
        startAdvertisementMonitor()
    }

    private func attachAdvertisementPipe(to process: Process, displayName: String) -> Pipe {
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let lineBuffer = DiscoveryLineBuffer()
        pipe.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            for line in lineBuffer.append(data) {
                if Self.advertisementLineConfirmsRegistration(line) {
                    Task { @MainActor [weak self, weak process] in
                        self?.handleAdvertisementConfirmed(for: process, displayName: displayName)
                    }
                } else if Self.advertisementLineIndicatesFailure(line) {
                    Task { @MainActor [weak self, weak process] in
                        self?.handleAdvertisementOutputError(for: process, line: line)
                    }
                }
            }
        }
        return pipe
    }

    private func handleAdvertisementConfirmed(for process: Process?, displayName: String) {
        guard let process, advertisementProcess === process else { return }
        advertisementRegistered = true
        isAdvertisementRegistered = true
        advertisementFailedAttempts = 0
        if hostingError == Self.advertisementFailureWarning { hostingError = nil }
        logger.info("LocalCast Bonjour registration confirmed for '\(displayName)'")
    }

    private func handleAdvertisementOutputError(for process: Process?, line: String) {
        guard let process, advertisementProcess === process else { return }
        logger.error("LocalCast Bonjour registration error: \(line)")
        hostingError = Self.advertisementFailureWarning
    }

    /// Watchdog: relaunch the advertisement when the helper dies or fails to
    /// confirm registration, and re-register when the local IP or display name changes.
    private func startAdvertisementMonitor() {
        advertisementMonitor?.invalidate()
        resumeDetector.resetBaseline()
        advertisementMonitor = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkAdvertisementHealth()
            }
        }
    }

    private func recordAdvertisementFailureAndRelaunch(_ reason: String) {
        advertisementFailedAttempts += 1
        logger.warning("\(reason) — relaunching (attempt \(self.advertisementFailedAttempts))")
        if advertisementFailedAttempts >= 2 {
            hostingError = Self.advertisementFailureWarning
        }
        advertiseLocalCast(
            port: LocalCastConfiguration.hostPort,
            authEnabled: advertisedAuthEnabled,
            resetFailureCount: false
        )
    }

    private func checkAdvertisementHealth() {
        guard isHosting || pendingRecovery != nil else { return }

        // A network wake can resume this timer without an IOKit full-wake
        // notification, and the old listener may still report "ready" (or was
        // torn down cleanly on pre-sleep). Detect actual system suspension
        // from the clocks before trusting that state.
        if resumeDetector.shouldRecover() {
            logger.info("⏰ Hosting resumed after system sleep — restoring listener and advertisement")
            holdWakeGraceAssertion()
            Task { await self.restartHostingAfterNetworkLoss() }
            return
        }

        guard isHosting else { return }

        // Also repair failures unrelated to sleep. The timer resumes when
        // macOS schedules the process; it does not wake the system itself.
        if hostSession?.isListenerDead == true {
            logger.warning("LocalCast listener died while hosting — rebinding")
            Task { await self.restartHostingAfterNetworkLoss() }
            return
        }

        if let process = advertisementProcess, !process.isRunning {
            recordAdvertisementFailureAndRelaunch("LocalCast advertisement helper died (exit \(process.terminationStatus))")
            return
        }
        if advertisementProcess == nil {
            recordAdvertisementFailureAndRelaunch("LocalCast advertisement missing while hosting")
            return
        }
        if !advertisementRegistered,
           let launched = advertisementLaunchedAt,
           Date().timeIntervalSince(launched) > Self.advertisementRegistrationGrace {
            recordAdvertisementFailureAndRelaunch(
                "LocalCast Bonjour registration unconfirmed after \(Int(Self.advertisementRegistrationGrace))s"
            )
            return
        }
        let expectedName = Self.advertisedServiceName(customDisplayName: AppState.shared.settings.tidalDriftDisplayName)
        if advertisedName != expectedName {
            logger.info("Display name changed (\(self.advertisedName ?? "nil") → \(expectedName)) — re-advertising LocalCast")
            advertiseLocalCast(port: LocalCastConfiguration.hostPort, authEnabled: advertisedAuthEnabled)
            return
        }
        if let current = MetalTrust.shared.current?.source, current != advertisedIP {
            logger.info("Local IP changed (\(self.advertisedIP ?? "nil") → \(current)) — re-advertising LocalCast")
            advertiseLocalCast(port: LocalCastConfiguration.hostPort, authEnabled: advertisedAuthEnabled)
        }
    }

    private func stopAdvertisement() {
        advertisementMonitor?.invalidate()
        advertisementMonitor = nil
        advertisementPipe?.fileHandleForReading.readabilityHandler = nil
        advertisementPipe = nil
        if let process = advertisementProcess, process.isRunning {
            process.terminate()
        }
        advertisementProcess = nil
        advertisedIP = nil
        advertisedName = nil
        advertisementRegistered = false
        isAdvertisementRegistered = false
        advertisementLaunchedAt = nil
    }

    // MARK: - Client Mode

    func connect(to device: DiscoveredDevice) async throws -> LocalCastViewerWindowController {
        try Task.checkCancellation()
        let identity = device.identityKey
        if let existing = activeViewerControllers.first(where: { $0.deviceIdentity == identity && !$0.didCleanup }) {
            if existing.canResumeViewing { return existing }
            existing.close()
        }
        if let pending = openingViewers[identity] { return try await pending.value }
        let pending = Task { try await createViewer(for: device) }
        openingViewers[identity] = pending
        defer { openingViewers.removeValue(forKey: identity) }
        return try await pending.value
    }

    private func createViewer(for device: DiscoveredDevice) async throws -> LocalCastViewerWindowController {
        logger.info("Connecting to \(device.name)")
        try await TrustedNetworks.shared.requireTrust()
        try Task.checkCancellation()
        WakeOnLANService.shared.knock(device: device)
        
        let authentication = LocalCastViewerAuthentication(device: device)
        let resolvedPassword = try await authentication.initialPassword()
        try Task.checkCancellation()

        let session = ClientSession(device: device)
        let controller = LocalCastViewerWindowController(device: device, session: session)
        guard session.renderer != nil else {
            throw LocalCastError.connectionFailed("Metal rendering is unavailable on this Mac.")
        }
        do {
            authentication.attach(to: session, viewer: controller)
            try await session.connect(password: resolvedPassword)
            try Task.checkCancellation()
            guard !controller.didCleanup else { throw CancellationError() }
        } catch {
            session.disconnect()
            controller.close()
            throw error
        }
        
        // Retain the controller so its NSEvent monitors (input capture) stay alive
        // for the lifetime of the window. Without this, ARC deallocates the controller
        // as soon as the caller's local variable goes out of scope, killing all input.
        activeViewerControllers.append(controller)
        controller.onClose = { [weak self] closedController in
            self?.activeViewerControllers.removeAll { $0 === closedController }
        }
        
        return controller
    }

    /// Show remote app controls alongside the picture from the same LocalCast
    /// session. Opening a second capture connection can interrupt the first.
    func openAppControl(for device: DiscoveredDevice) async throws {
        guard device.localCastAuthRequired != false else {
            throw LocalCastError.connectionFailed("App Control requires a password. Enable authentication on the host Mac.")
        }
        if !activeViewerControllers.contains(where: { $0.deviceIdentity == device.identityKey && $0.canResumeViewing }) {
            await WakeOnLANService.shared.prepareForConnection(to: device, service: .localCast)
        }
        try Task.checkCancellation()
        // Another connection may finish while wake preparation is suspended.
        let viewer = try await connect(to: device)
        viewer.showWindow(nil)
        viewer.showAppControlPanel()
    }

    func disconnect(from device: DiscoveredDevice) {
        openingViewers[device.identityKey]?.cancel()
        activeViewerControllers.filter { $0.deviceIdentity == device.identityKey }.forEach { $0.close() }
        activeConnections.removeAll { $0.device.id == device.id }
    }

    // MARK: - Discovery

    func supportsLocalCast(_ device: DiscoveredDevice) -> Bool {
        device.supportsLocalCast
    }

    func localCastEndpoint(for device: DiscoveredDevice) -> NWEndpoint? {
        device.localCastEndpoint
    }
}

enum LocalCastError: LocalizedError {
    case permissionDenied(Permission)
    case connectionFailed(String)
    case clipboardActionFailed(String)
    case encoderInitializationFailed
    case decoderInitializationFailed
    case noDisplayAvailable
    case hostNotReady

    enum Permission {
        case screenCapture
        case accessibility
    }

    var errorDescription: String? {
        switch self {
        case .permissionDenied(.screenCapture):
            return "Screen recording permission required. Open System Settings > Privacy & Security > Screen Recording and enable TidalDrift."
        case .permissionDenied(.accessibility):
            return "Accessibility permission required for input control. Open System Settings > Privacy & Security > Accessibility and enable TidalDrift."
        case .connectionFailed(let reason):
            return "Connection failed: \(reason)"
        case .clipboardActionFailed(let reason):
            return reason
        case .encoderInitializationFailed:
            return "Hardware video encoding is unavailable for this stream. Try H.264 or a lower resolution."
        case .decoderInitializationFailed:
            return "Hardware video decoding is unavailable for this stream. Try H.264 or a lower resolution."
        case .noDisplayAvailable:
            return "The host has no display available to share. Wake or connect a display, then reconnect."
        case .hostNotReady:
            return "Remote Mac is not ready to share"
        }
    }
}
