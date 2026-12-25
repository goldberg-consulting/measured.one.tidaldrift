import Foundation
import AppKit
import CoreMedia
import CryptoKit
import IOKit.pwr_mgt
import OSLog
import Network
import ScreenCaptureKit

/// Capture target for hosting.
/// In the TidalCast architecture, full-desktop sharing uses VNC (Tier 1);
/// this enum drives Tier 2 (app/window streaming via ScreenCaptureKit).
enum HostCaptureTarget: Sendable {
    case fullDisplay
    case window(CGWindowID, title: String)
    case app(pid_t, name: String)
}

// Members below use internal (not private) visibility where the packet-handler
// extension in HostSession+ControlHandlers.swift needs them.
class HostSession: ScreenCaptureManagerDelegate, VideoEncoderDelegate, UDPTransportDelegate {
    let logger = Logger(subsystem: "com.tidaldrift", category: "HostSession")

    let captureManager = ScreenCaptureManager()
    let pictureHealth = HostPictureHealth()
    let encoder: VideoEncoder
    let inputInjector = InputInjector()
    let transport: UDPTransport
    var networkDiagnostics: UDPTransport.SendDiagnostics? { transport.sendDiagnostics }

    /// Clipboard sync over the session (see HostSession+Clipboard.swift).
    /// The engine is created and driven on the main actor; the bulk host has
    /// its own queue and locking.
    let clipboardBulkHost = ClipboardBulkHost()
    var clipboardEngine: ClipboardSyncEngine?
    let captureTransitions = CaptureTransitionQueue()
    let settingsRecovery = CaptureSettingsRecovery()
    var onSettingsApplyFailed: ((String) -> Void)?

    /// Software display for lid-closed / headless hosting. Created on demand
    /// by `startFullDisplayCapture` when no physical display is capturable;
    /// torn down when the session stops or the viewer goes idle.
    let virtualDisplay = VirtualDisplayController()
    let allowHeadlessDisplay = UserDefaults.standard.bool(forKey: HeadlessDisplayPolicy.preferenceKey)

    private var storedConfiguration: LocalCastConfiguration
    var configuration: LocalCastConfiguration {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return storedConfiguration }
        set { sessionStateLock.lock(); storedConfiguration = newValue; sessionStateLock.unlock() }
    }
    private var running = false
    var isRunning: Bool {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return running }
        set { sessionStateLock.lock(); running = newValue; sessionStateLock.unlock() }
    }
    private var storedStreamingParameters: StreamingParameters?
    var streamingParameters: StreamingParameters? {
        sessionStateLock.lock()
        defer { sessionStateLock.unlock() }
        return storedStreamingParameters
    }
    private var dimensionUpdateTask: Task<Void, Never>?

    private func storeStreamingParameters(_ parameters: StreamingParameters?) {
        sessionStateLock.lock()
        storedStreamingParameters = parameters
        sessionStateLock.unlock()
    }

    // MARK: - Cross-queue session state
    //
    // The fields below are touched from four different queues: the UDP
    // transport queue (packet handling, client connect), the ScreenCaptureKit
    // capture queue (frame delivery, tiles), the VideoToolbox encoder callback
    // queue (encoded output), and unstructured Tasks (retarget, restart).
    // Unsynchronized they are data races: a torn read of the endpoint or auth
    // state can silently stop video to a live client or keep encoding to a
    // dead one, and concurrent sequence-number increments from the encoder and
    // tile paths corrupt ordering. Every access goes through `sessionStateLock`
    // via the computed properties; compound transitions (set/drop the active
    // client) hold the lock once across the whole mutation.
    private let sessionStateLock = NSLock()

    private var _sequenceNumber: UInt32 = 0
    private var startup = VideoStartup()
    private var viewerFeedback: ViewerMediaFeedback?
    private var _viewerDisplayProfile: ViewerDisplayProfile?
    var viewerDisplayProfile: ViewerDisplayProfile? {
        get { sessionStateLock.withLock { _viewerDisplayProfile } }
        set { sessionStateLock.withLock { _viewerDisplayProfile = newValue } }
    }
    var lastVirtualDisplayAttachUptime: TimeInterval = -.infinity
    private var videoFpsLimit = Int.max
    private var videoSize: (width: Int, height: Int)?
    private var codecFpsCap: Int { sessionStateLock.withLock { videoFpsLimit } }
    private let refiner = SettledPictureRefiner()

    func storeViewerDisplayProfileIfAuthenticated(_ profile: ViewerDisplayProfile) -> Bool {
        sessionStateLock.withLock {
            guard _clientEndpoint != nil, _authState == .authenticated else { return false }
            guard _viewerDisplayProfile != profile else { return false }
            _viewerDisplayProfile = profile
            return true
        }
    }

    private func receiveMediaFeedback(_ feedback: ViewerMediaFeedback) {
        sessionStateLock.withLock {
            guard _clientEndpoint != nil, _authState == .authenticated else { return }
            // Capabilities are stable for the lifetime of an authenticated viewer.
            if viewerFeedback == nil {
                viewerFeedback = feedback
                encoder.useLengthPrefixedVideo = true
                if !feedback.acceptsTiles { _pendingFullRefresh = true }
            }
            if let sequence = feedback.decodedSequence {
                startup.acknowledge(sequence, through: _sequenceNumber)
            }
        }
    }

    var useRegionCapture: Bool {
        sessionStateLock.withLock { storedConfiguration.regionAware && viewerFeedback?.acceptsTiles != false }
    }

    // MARK: - Auth state machine

    enum AuthState {
        case waitingForAuth
        case authenticated
    }

    private var _authState: AuthState = .waitingForAuth
    var authState: AuthState {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return _authState }
        set { sessionStateLock.lock(); _authState = newValue; sessionStateLock.unlock() }
    }

    /// Never rely on the legacy "authenticated" streaming state alone:
    /// view-only hosts also use that state to authorize capture.
    var sessionKey: SymmetricKey? { transport.sessionKey }
    private(set) var hostPassword: String?
    private var pendingPairing: HostPairing?
    var pairing: HostPairing? {
        get { sessionStateLock.withLock { pendingPairing } }
        set { sessionStateLock.withLock { pendingPairing = newValue } }
    }

    var access: HostAccess {
        guard configuration.requireAuthentication else { return .viewOnly }
        return authState == .authenticated && sessionKey != nil ? .authenticated : .pairing
    }

    private var replayWindow = HostReplayWindow()
    private var fallbackRequested = false
    private var fallbackActive = false
    var effectiveCodec: LocalCastConfiguration.Codec {
        sessionStateLock.withLock { fallbackActive ? .h264 : storedConfiguration.codec }
    }

    /// Keep the host preference intact. Rebuild capture as well if the
    /// compatibility codec needs a different size or cadence.
    func requestH264Fallback() {
        guard let key = sessionKey, access == .authenticated else { return }
        let shouldSwitch = sessionStateLock.withLock {
            guard running, _clientEndpoint != nil, storedConfiguration.codec == .hevc, !fallbackRequested else { return false }
            fallbackRequested = true
            return true
        }
        guard shouldSwitch else { return }
        captureTransitions.enqueue { [weak self] in
            guard let self, self.isRunning, self.hasActiveClient, self.sessionKey == key,
                  self.configuration.codec == .hevc, !self.isCapturePaused else { return }
            if let size = self.sessionStateLock.withLock({ self.videoSize }) {
                let (w, h) = VideoStreamPolicy.fit(width: size.width, height: size.height,
                    limit: self.effectiveMaxCaptureDimension, codec: .h264)
                let limit = VideoStreamPolicy.fps(120, codec: .h264, width: w, height: h)
                if w != size.width || h != size.height || limit < 120 {
                    self.stopWindowTracking()
                    await self.captureManager.stopCapture()
                    self.encoder.invalidate()
                    guard self.isRunning, self.sessionKey == key else { return }
                    self.sessionStateLock.withLock { self.fallbackActive = true }
                    self.withCaptureState { self.captureActive = false }
                    self.transport.resetMediaPacing()
                    self.beginCaptureForClient()
                    return
                }
                self.sessionStateLock.withLock { self.videoFpsLimit = limit }
            }
            guard self.encoder.switchToH264() else {
                if let peer = self.clientEndpoint, self.sessionKey == key {
                    self.sendStreamError("H.264 fallback unavailable. Try a lower resolution.", to: peer)
                }
                return
            }
            self.didSwitchToH264(for: key)
        }
    }

    private func didSwitchToH264(for key: SymmetricKey) {
        sessionStateLock.lock()
        guard running, _clientEndpoint != nil, sessionKey == key else {
            sessionStateLock.unlock()
            return
        }
        fallbackActive = true
        _pendingFullRefresh = true
        sessionStateLock.unlock()
        transport.resetMediaPacing()
        forceInitialKeyframes()
        logger.info("Switched this viewer to H.264 after a decode stall")
    }

    // MARK: - Rate limiter

    private var inputRateLimiter: InputRateLimiter?

    /// Auth brute-force throttle state (see HostSession+ControlHandlers.swift).
    /// Touched on the transport queue and the auth resend timers.
    var authFailureCount = 0
    var authCooldownUntil = Date.distantPast
    let authThrottleLock = NSLock()
    static let authMaxFailures = 5
    static let authCooldownSeconds: TimeInterval = 30
    /// Each authRequest costs the host a PBKDF2 derivation on the transport
    /// queue, so cap how many it will answer per second. A legitimate client
    /// sends at most two per second during its retransmit chain.
    let authRequestLimiter = InputRateLimiter(maxPerSecond: 4)

    /// Current capture target. Written from the transport queue (client stream
    /// requests) and Tasks (host retarget); read on the capture rebuild paths.
    private var _captureTarget: HostCaptureTarget = .fullDisplay
    var captureTarget: HostCaptureTarget {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return _captureTarget }
        set { sessionStateLock.lock(); _captureTarget = newValue; sessionStateLock.unlock() }
    }

    /// Invoked when the client picks a new window/app to stream so the owning
    /// service can keep its restart target in sync. Without this, a later
    /// settings restart (resolution/codec) reverts to the host-side default
    /// instead of the client-chosen target. This class is not main-actor
    /// isolated, so the service hops to the main actor inside the closure.
    var onClientRetarget: ((HostCaptureTarget, String) -> Void)?

    /// Invoked when the UDP listener dies underneath the session (system
    /// sleep tears the socket down; interface changes can too). The owning
    /// service should rebuild the session; a dead listener cannot be
    /// restarted in place. Fires on the transport queue.
    var onTransportDied: (() -> Void)?

    // A listening host can be idle. Only report a live share once this
    // host has submitted an encoded picture for this viewer.
    enum ViewerState { case waiting, connecting, streaming, paused }
    var onViewerStateChanged: (() -> Void)?
    var viewerState: ViewerState {
        guard isRunning, hasActiveClient else { return .waiting }
        if isCapturePaused { return .paused }
        return sessionStateLock.withLock { _hasSentFirstVideoPacket ? .streaming : .connecting }
    }

    /// Whether the UDP listener has terminally died. The hosting watchdog
    /// polls this to catch listeners killed across a sleep/DarkWake cycle
    /// whose failure callback was missed.
    var isListenerDead: Bool { transport.isListenerDead }

    /// PID of the application being streamed (for window resize via Accessibility)
    var targetPID: pid_t?

    /// Allow-lists from the last app enumeration. Written by the app-list
    /// Task, read by stream/focus/isolate handlers on the transport queue and
    /// other Tasks, so they ride the session-state lock.
    private var _allowedAppPIDs: Set<pid_t> = []
    private var _allowedWindowIDs: Set<CGWindowID> = []
    var allowedAppPIDs: Set<pid_t> {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return _allowedAppPIDs }
        set { sessionStateLock.lock(); _allowedAppPIDs = newValue; sessionStateLock.unlock() }
    }
    var allowedWindowIDs: Set<CGWindowID> {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return _allowedWindowIDs }
        set { sessionStateLock.lock(); _allowedWindowIDs = newValue; sessionStateLock.unlock() }
    }

    // Store both the endpoint and the connection for proper bidirectional
    // communication. Readable by same-module extensions (clipboard sync routes
    // control packets to the active client); mutation stays in this file.
    private var _clientEndpoint: NWEndpoint?
    private(set) var clientEndpoint: NWEndpoint? {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return _clientEndpoint }
        set { sessionStateLock.lock(); _clientEndpoint = newValue; sessionStateLock.unlock() }
    }
    private var _clientConnection: NWConnection?
    private(set) var clientConnection: NWConnection? {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return _clientConnection }
        set { sessionStateLock.lock(); _clientConnection = newValue; sessionStateLock.unlock() }
    }

    /// Last time we received any packet from the client. Used to drop the
    /// client endpoint if heartbeats stop arriving, so the encoder can idle
    /// when nobody is actually watching anymore. UDP doesn't notify us of
    /// disconnect, so without this we keep encoding forever after the
    /// viewer window closes.
    private var _lastClientPacketAt: Date?
    private var lastClientPacketAt: Date? {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return _lastClientPacketAt }
        set { sessionStateLock.lock(); _lastClientPacketAt = newValue; sessionStateLock.unlock() }
    }
    // The viewer sends a heartbeat every second, including on a static screen.
    static let clientIdleTimeout: TimeInterval = 6
    private var pendingCaptureStops = 0   // sessionStateLock

    /// True once we have actually transmitted at least one encoded video
    /// packet to the current client. Used to log the first send so it's
    /// trivial to confirm in a log capture whether the host pipeline
    /// reached the network.
    private var _hasSentFirstVideoPacket = false
    /// ScreenCaptureKit only runs while a viewer is connected. Hosting
    /// without a client used to capture at full frame rate and burn CPU
    /// even though the encoder guard discarded every frame.
    var captureActive = false {
        didSet {
            captureGeneration &+= 1
            pictureHealth.reset()
        }
    }
    // Guarded by captureStateLock. Even if a replacement is also active, a
    // failure reported by the previous capture cannot release its claim.
    private var captureGeneration: UInt64 = 0
    private let captureStateLock = NSLock()

    private var captureFailurePolicy = CaptureFailurePolicy() // guarded by captureStateLock
    private var captureViewerEpoch: UInt64 = 0 // guarded by captureStateLock
    var isCapturePaused: Bool { withCaptureState { captureFailurePolicy.isPaused } }

    /// Last time a frame was handed to the encoder. Only touched on the
    /// capture queue. Drives the idle media heartbeat (one frame per second on
    /// a static screen).
    private var lastEncodedFrameAt = Date.distantPast
    private static let idleHeartbeatInterval: TimeInterval = 1.0

    // MARK: - Sleep prevention while streaming
    //
    // Without an activity assertion the host can idle-sleep mid-stream (the
    // viewer sees a freeze, then "host can't be reached"), and a clamshell
    // host drops the session the moment the display sleeps. Held only while
    // capture is active for a connected viewer, never while merely hosting.
    var streamActivity: NSObjectProtocol?
    let streamActivityLock = NSLock()

    /// IOPM assertion holding the machine out of the post-network-wake
    /// re-sleep while a viewer session is active. The ProcessInfo activity
    /// above only blocks *idle* sleep, which has no standing during a
    /// DarkWake linger; kIOPMAssertNetworkClientActive is the public
    /// assertion documented to keep the system up in dark or full wake (on
    /// AC power) while serving network clients. Guarded by streamActivityLock.
    var networkClientAssertion: IOPMAssertionID = 0

    // MARK: - Remote user activity (graphics access)
    //
    // A sleeping host woken by the client's TCP-5900 knock comes up in
    // DarkWake: the network stack and this process run, but there is no
    // display and the system may schedule itself back to sleep within seconds.
    // NetworkClientActive requests CPU/network availability; Apple's API
    // directs clients needing the framebuffer/GPU to declare remote user
    // activity as well. This is a request, not a guarantee of full wake:
    // clamshell and system power policy can still keep the display asleep.
    // Implementations live in HostSession+Power.swift.
    var userActivityAssertionID: IOPMAssertionID = 0
    var lastUserActivityDeclaration = Date.distantPast
    var lastUserActivityAttempt = Date.distantPast
    let userActivityLock = NSLock()
    static let userActivityMinInterval: TimeInterval = 30
    static let userActivityRetryInterval: TimeInterval = 1

    // MARK: - Display reconfiguration
    //
    // Apple Screen Sharing (and display sleep/wake, resolution changes, monitor
    // plug/unplug) changes the display mode under a live SCStream. SCStream
    // sometimes dies (handled reactively in didFailWithError), but it can also
    // keep delivering frames scaled for the *old* mode: the viewer freezes or
    // shows a stretched image, and normalized input coordinates map through a
    // stale aspect ratio so the cursor lands off-target. Observing the screen
    // parameter change lets the host proactively rebuild capture at the new
    // resolution and refresh the input bounds instead of waiting for a failure
    // that may never come.
    private var displayChangeObserver: NSObjectProtocol?
    private var displayChangeRestartWorkItem: DispatchWorkItem?
    private let displayChangeQueue = DispatchQueue(label: "com.tidaldrift.localcast.displaychange")
    private static let displayChangeDebounce: TimeInterval = 1.0

    private func observeDisplayChanges() {
        displayChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleDisplayChangeRestart()
        }
    }

    /// Debounced: Screen Sharing connect/disconnect fires several parameter
    /// changes in quick succession (mode switch, color profile, safe-area), so
    /// coalesce them into a single capture rebuild once the display settles.
    private func scheduleDisplayChangeRestart() {
        displayChangeQueue.async { [weak self] in
            guard let self else { return }
            self.displayChangeRestartWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isRunning else { return }
                guard self.hasActiveClient else { return }
                // Attaching our own viewer-matched virtual display fires
                // didChangeScreenParametersNotification; skip the redundant rebuild.
                if ProcessInfo.processInfo.systemUptime - self.lastVirtualDisplayAttachUptime < 2.5 {
                    return
                }
                if self.withCaptureState({ self.captureActive }) {
                    self.logger.info("🖥️ Display parameters changed — rebuilding capture at the new mode")
                    Task { [weak self] in
                        guard let self else { return }
                        await self.retarget(to: self.captureTarget)
                    }
                } else if self.authState == .authenticated {
                    // A display just appeared while a viewer was waiting with
                    // no capture (lid-closed host that reached full wake, or
                    // an external/virtual display coming online). Start
                    // capture now instead of waiting for the client's next
                    // stall nudge.
                    self.logger.info("🖥️ Display appeared with a waiting viewer — starting capture")
                    self.beginCaptureForClient()
                    self.encoder.forceKeyFrame()
                }
            }
            self.displayChangeRestartWorkItem = work
            self.displayChangeQueue.asyncAfter(deadline: .now() + Self.displayChangeDebounce, execute: work)
        }
    }

    // MARK: - Streamed window geometry
    //
    // Window and app capture freeze the target's on-screen rect into
    // `captureBounds` when the stream is created, and the SCStream keeps the
    // pixel dimensions it was configured with. Neither follows the window, so
    // moving it (drag, Stage Manager, Mission Control) left every remote click
    // landing where the window used to be, and resizing it (including the
    // resize the viewer itself requests) left ScreenCaptureKit fitting new
    // content into the old frame, so the picture arrived letterboxed inside
    // the video and input mapped through the wrong aspect. Polling the
    // window's Quartz bounds catches both, plus the window disappearing
    // (an app going full screen replaces its window). Implementations live in
    // HostSession+WindowTracking.swift.
    var windowTrackTimer: DispatchSourceTimer?
    var trackedWindowBounds: CGRect?
    var trackedWindowMisses = 0
    var windowResizeRebuildWorkItem: DispatchWorkItem?
    let windowTrackQueue = DispatchQueue(label: "com.tidaldrift.localcast.windowtrack")
    static let windowTrackInterval: TimeInterval = 0.5
    static let windowResizeDebounce: TimeInterval = 0.4
    /// Ignore sub-pixel jitter in reported window geometry.
    static let windowMoveEpsilon: CGFloat = 1.0

    // MARK: - Thermal throttling
    //
    // Sustained high-resolution encode + packetize + send is the dominant heat
    // source on the host. When macOS reports thermal pressure, step the frame
    // rate and bitrate down so the machine cools instead of spiraling; restore
    // automatically when pressure clears. Gated by configuration.thermalThrottle.
    // `thermalFpsCap`/`thermalBitrateScale`/`lastRequestedFps` are confined to
    // adaptiveQueue, the same queue every other encoder-parameter mutation uses.
    private var thermalObserver: NSObjectProtocol?
    private var thermalFpsCap = Int.max          // adaptiveQueue
    private var thermalBitrateScale = 1.0        // adaptiveQueue
    private var lastRequestedFps: Int            // adaptiveQueue

    private func observeThermalState() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.refreshThermalPolicy()
        }
    }

    /// Re-evaluate the thermal caps from the current system state (or lift them
    /// entirely when throttling is disabled) and push the result to the encoder
    /// and capture. Safe to call from any thread. `force` re-applies the current
    /// caps even when unchanged; a capture restart resets the stream to the
    /// configured fps, so the cap must be pushed again.
    func refreshThermalPolicy(force: Bool = false) {
        let state = ProcessInfo.processInfo.thermalState
        let policy = StreamingThermalPolicy(state: state, enabled: configuration.thermalThrottle)
        let cap = policy.frameRateCap
        let scale = policy.bitrateScale

        adaptiveQueue.async { [weak self] in
            guard let self else { return }
            let changed = cap != self.thermalFpsCap || scale != self.thermalBitrateScale
            guard changed || (force && scale < 1.0) else { return }
            self.thermalFpsCap = cap
            self.thermalBitrateScale = scale
            if changed {
                if scale < 1.0 {
                    self.logger.warning("🌡️ Thermal pressure (\(String(describing: state))): capping fps at \(cap), bitrate x\(String(format: "%.2f", scale))")
                } else {
                    self.logger.info("🌡️ Thermal pressure cleared: restoring configured fps/bitrate")
                }
            }
            guard self.withCaptureState({ self.captureActive }) else { return }
            self.applyAdaptiveBitrate()
            let fps = min(self.lastRequestedFps, cap, self.codecFpsCap)
            self.encoder.updateLiveParameters(fps: fps)
            self.captureManager.enqueueFrameRate(fps)
        }
    }

    /// Rebuild capture when needed while preserving the authenticated transport
    /// and clipboard channel. Security changes take effect on the next host start.
    func updateRuntimeConfiguration(_ newConfig: LocalCastConfiguration) async {
        let previous = configuration
        let rebuild = previous.codec != newConfig.codec
            || previous.maxDimensionOverride != newConfig.maxDimensionOverride
            || previous.qualityPreset != newConfig.qualityPreset
            || previous.regionAware != newConfig.regionAware
            || previous.matchViewerDisplay != newConfig.matchViewerDisplay
        if rebuild, isCaptureActive {
            settingsRecovery.remember(configuration: previous, parameters: streamingParameters)
        }
        var updated = newConfig
        updated.requireAuthentication = previous.requireAuthentication
        updated.inputRateLimit = previous.inputRateLimit
        // Pacing is a session-level choice so switching it never reorders queued frames.
        updated.networkTuning = previous.networkTuning
        if previous.codec != newConfig.codec {
            sessionStateLock.withLock { fallbackActive = false; fallbackRequested = false }
        }
        configuration = updated
        if previous.transportProfile != newConfig.transportProfile {
            applyConfiguredTransportProfile()
        } else {
            profileLock.lock()
            let autoFastLAN = _fastLANActive && updated.transportProfile == .auto
            profileLock.unlock()
            transport.fecEnabled = updated.forwardErrorCorrection && !autoFastLAN
        }
        if previous.thermalThrottle != newConfig.thermalThrottle {
            refreshThermalPolicy()
        }
        captureManager.captureCursor = newConfig.captureCursor
        if rebuild {
            await retarget(to: captureTarget)
        } else {
            await captureManager.updateCursorCapture(newConfig.captureCursor)
        }
    }

    // MARK: - Transport profile (Fast LAN vs Resilient)
    //
    // The configured profile (auto/resilient/fastLAN) is resolved into a single
    // `_fastLANActive` decision that gates pacing, the reassembly window, the
    // keyframe rate cap, the bitrate target, and (explicit fastLAN only) jumbo
    // payloads. Auto starts resilient and promotes once client telemetry shows a
    // low-RTT, loss-free link, with hysteresis so the choice does not flap.
    // `_fastLANActive` and the auto tick counters are mutated both on the
    // transport queue (telemetry ticks) and on the main thread (manual profile
    // switches via SwiftUI onChange), so all of them, and the apply that pushes
    // the jumbo payload size / bitrate / window to the transport and encoder,
    // are serialized under `profileLock`. This keeps a manual switch racing a
    // telemetry tick from leaving the payload size and bitrate mismatched.
    private var _fastLANActive = false     // guarded by profileLock
    private var autoGoodTicks = 0          // guarded by profileLock
    private var autoBadTicks = 0           // guarded by profileLock
    private let profileLock = NSLock()
    private static let autoFastRTTms = 1.5
    private static let autoRevertRTTms = 3.0
    private static let autoGoodTicksNeeded = 3
    private static let autoBadTicksNeeded = 2

    /// Effective encoder bitrate target for the active profile.
    var effectiveBitrateMbps: Int {
        profileLock.lock(); defer { profileLock.unlock() }
        return streamingParameters?.bitrateMbps
            ?? (_fastLANActive ? configuration.fastLANBitrateMbps : configuration.bitrateMbps)
    }

    /// Push the current `_fastLANActive` decision to the transport and encoder.
    /// Must be called with `profileLock` held. Jumbo is restricted to explicit
    /// Fast LAN: an auto-selected fast link keeps the 1400-byte payload because
    /// the path MTU has not been confirmed. The keyframe ceiling is read from
    /// the transport after the payload size is set so it reflects the active
    /// jumbo state.
    private func applyTransportProfileLocked() {
        let active = _fastLANActive
        let jumbo = active && configuration.transportProfile == .fastLAN
        transport.setFastLAN(active, jumbo: jumbo)
        // Auto-selected Fast LAN has proven a clean, sub-1.5ms wired link, so
        // bypass FEC overhead there while keeping it active on Wi-Fi/Resilient.
        let autoFastLAN = active && configuration.transportProfile == .auto
        transport.fecEnabled = configuration.forwardErrorCorrection && !autoFastLAN
        let ceiling = active ? transport.keyframeByteCeiling() : nil
        encoder.setFastLAN(keyframeCeilingBytes: ceiling)
        if withCaptureState({ captureActive }) {
            adaptiveQueue.async { [weak self] in self?.applyAdaptiveBitrate() }
        }
    }

    /// Resolve the configured profile into the initial `_fastLANActive` decision.
    /// Explicit modes apply immediately; auto starts on the resilient baseline
    /// and is promoted later by telemetry.
    private func applyConfiguredTransportProfile() {
        profileLock.lock()
        defer { profileLock.unlock() }
        autoGoodTicks = 0
        autoBadTicks = 0
        switch configuration.transportProfile {
        case .fastLAN: _fastLANActive = true
        case .resilient, .auto: _fastLANActive = false
        }
        applyTransportProfileLocked()
    }

    /// Auto controller: promote to Fast LAN after a run of clean, low-RTT ticks
    /// and revert on sustained loss or rising RTT. Called from the per-second
    /// telemetry path; all profile state is serialized under `profileLock`.
    private func updateAutoTransportProfile(_ telemetry: LocalCastClientTelemetry) {
        profileLock.lock()
        defer { profileLock.unlock() }
        guard configuration.transportProfile == .auto else { return }
        let rtt = telemetry.latencyMs
        if _fastLANActive {
            if telemetry.droppedPerSec > 0 || rtt >= Self.autoRevertRTTms {
                autoBadTicks += 1
                autoGoodTicks = 0
                if autoBadTicks >= Self.autoBadTicksNeeded {
                    autoBadTicks = 0
                    _fastLANActive = false
                    applyTransportProfileLocked()
                    logger.info("🌐 Transport auto: reverted to Resilient (rtt=\(String(format: "%.2f", rtt))ms, dropped=\(telemetry.droppedPerSec))")
                }
            } else {
                autoBadTicks = 0
            }
        } else {
            let clean = telemetry.droppedPerSec == 0 && rtt > 0 && rtt < Self.autoFastRTTms
            if clean {
                autoGoodTicks += 1
                autoBadTicks = 0
                if autoGoodTicks >= Self.autoGoodTicksNeeded {
                    autoGoodTicks = 0
                    _fastLANActive = true
                    applyTransportProfileLocked()
                    logger.info("🚀 Transport auto: selected Fast LAN (rtt=\(String(format: "%.2f", rtt))ms, dropped=0)")
                }
            } else {
                autoGoodTicks = 0
            }
        }
    }

    // MARK: - Adaptive bitrate

    // Keep all bitrate decisions, including the startup grace period, on the
    // same queue as live tuning and thermal throttling.
    private let adaptiveQueue = DispatchQueue(label: "com.tidaldrift.localcast.adaptive")
    private var bitratePolicy = StreamingBitratePolicy()
    private var adaptiveScale: Double { bitratePolicy.scale }

    // MARK: - Transport capacity reduction (deterministic, runs even when adaptiveQuality is off)
    //
    // When the transport reports a droppable frame that exceeds the receiver's
    // fragment cap, the host steps encode load down until keyframes fit: first
    // the bitrate (a couple of multiplicative cuts via the adaptive machinery),
    // then the capture resolution (5K -> 3840 -> 2560 -> 1920 -> 1280). This is a
    // correctness path: without it a 4K ultra keyframe over a non-jumbo link is
    // dropped at reassembly and the client shows "no video". It therefore
    // engages regardless of configuration.adaptiveQuality. It only steps down
    // and never auto-restores resolution, so it cannot flap. `capacityBitrateCuts`
    // is mutated on adaptiveQueue; `_capacityDimensionCap` and
    // `_capacityRestartInFlight` are guarded by capacityLock because they are
    // also touched off adaptiveQueue (the capture-setup path and the restart Task
    // respectively).
    private var capacityBitrateCuts = 0          // adaptiveQueue
    private var _capacityRestartInFlight = false // guarded by capacityLock
    private var _capacityDimensionCap = 0        // 0 = no host-imposed cap; guarded by capacityLock
    private let capacityLock = NSLock()
    private var capacityDimensionCap: Int {
        get { capacityLock.lock(); defer { capacityLock.unlock() }; return _capacityDimensionCap }
        set { capacityLock.lock(); _capacityDimensionCap = newValue; capacityLock.unlock() }
    }
    private var capacityRestartInFlight: Bool {
        get { capacityLock.lock(); defer { capacityLock.unlock() }; return _capacityRestartInFlight }
        set { capacityLock.lock(); _capacityRestartInFlight = newValue; capacityLock.unlock() }
    }
    private static let capacityMaxBitrateCuts = 2

    private func noteClientTelemetry(_ telemetry: LocalCastClientTelemetry) {
        updateAutoTransportProfile(telemetry)
        transport.notePacingTelemetry(droppedPerSec: telemetry.droppedPerSec)
        let now = ProcessInfo.processInfo.systemUptime
        adaptiveQueue.async { [weak self] in
            guard let self else { return }
            let previous = self.adaptiveScale
            self.bitratePolicy.observe(droppedFrames: telemetry.droppedPerSec, at: now,
                                       enabled: self.configuration.adaptiveQuality)
            guard previous != self.adaptiveScale else { return }
            self.applyAdaptiveBitrate()
            self.logger.info("Adaptive bitrate: dropped=\(telemetry.droppedPerSec), recovered=\(telemetry.fecRecoveredPerSec), scale=\(String(format: "%.2f", self.adaptiveScale))")
        }
    }

    // MARK: - Region-aware streaming (experimental)
    //
    // When enabled, frames with a small changed area are sent as lossless tiles
    // (only the dirty bounding box) instead of full-frame video; large-change
    // frames fall back to the video encoder. A periodic/on-request full frame
    // heals any lost tile. Hysteresis avoids flapping between modes.
    private enum FrameMode { case tile, video }
    private var frameMode: FrameMode = .video
    private var lowCoverageStreak = 0
    private var lastFullRefresh = Date.distantPast
    /// Set from the transport queue (keyframe request, new viewer) and
    /// consumed on the capture queue, so it rides the session-state lock.
    private var _pendingFullRefresh = false
    private var pendingFullRefresh: Bool {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return _pendingFullRefresh }
        set { sessionStateLock.lock(); _pendingFullRefresh = newValue; sessionStateLock.unlock() }
    }
    // Region-aware should be for tiny/static UI changes (typing, caret, small
    // controls). During window drags the dirty rects are the old and new window
    // positions; if we tile those, any lost/stale tile looks like tearing around
    // the moving window. Fall back to video much earlier for motion-like frames.
    private static let regionTileMaxCoverage = 0.06   // stay/enter TILE at or below
    private static let regionVideoCoverage = 0.12     // switch to VIDEO above (hysteresis)
    private static let regionMotionRectCoverage = 0.025
    private static let regionLowStreakNeeded = 3
    private static let regionFullRefreshInterval: TimeInterval = 4.0

    /// Run `body` while holding the capture-state lock. Synchronous generic so
    /// it is callable from async contexts (stop, stream-request handling)
    /// without the "NSLock used from async context" warning; the lock is never
    /// held across a suspension point.
    @discardableResult
    func withCaptureState<T>(_ body: () -> T) -> T {
        captureStateLock.lock()
        defer { captureStateLock.unlock() }
        return body()
    }

    /// Whether ScreenCaptureKit is currently delivering frames for a viewer.
    var isCaptureActive: Bool { withCaptureState { captureActive } }

    /// True when the client is on the same machine (127.0.0.1 or local IP).
    /// On loopback, input injection is skipped because CGEvent.post() moves the
    /// real cursor, which yanks it out of the viewer window creating a feedback loop.
    private var _isLoopbackConnection = false
    var isLoopbackConnection: Bool {
        get { sessionStateLock.lock(); defer { sessionStateLock.unlock() }; return _isLoopbackConnection }
        set { sessionStateLock.lock(); _isLoopbackConnection = newValue; sessionStateLock.unlock() }
    }

    deinit {
        if let observer = displayChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = thermalObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        clientIdleTimer?.cancel()
        windowTrackTimer?.cancel()
        windowResizeRebuildWorkItem?.cancel()
        transport.stopListening()
        encoder.invalidate()
        inputInjector.restoreApps()
    }

    init(configuration: LocalCastConfiguration, password: String? = nil, encoder: VideoEncoder = VideoEncoder()) {
        self.encoder = encoder
        self.transport = UDPTransport(plaintextMode: configuration.requireAuthentication ? .protectedHost : .viewOnlyHost)
        self.storedConfiguration = configuration
        self.lastRequestedFps = configuration.targetFrameRate
        captureManager.delegate = self
        captureManager.captureCursor = configuration.captureCursor
        captureManager.regionAwareCapture = configuration.regionAware
        encoder.delegate = self
        transport.delegate = self
        transport.onListenerFailed = { [weak self] in
            guard let self, self.isRunning else { return }
            self.onTransportDied?()
        }

        // Configure auth
        if configuration.requireAuthentication {
            self.hostPassword = password.flatMap { $0.isEmpty ? nil : $0 }
            self.authState = .waitingForAuth
            logger.info("🔐 Auth enabled — waiting for client")
        } else {
            // Capture only. HostAccess refuses all remote controls.
            self.authState = .authenticated
            logger.info("🔓 Password disabled — view-only casting")
        }

        // Configure rate limiter
        if configuration.inputRateLimit > 0 {
            inputRateLimiter = InputRateLimiter(maxPerSecond: configuration.inputRateLimit)
            logger.info("⏱️ Input rate limit: \(configuration.inputRateLimit) events/sec")
        }

        // Seed the transport/encoder with the configured profile so explicit
        // Fast LAN is in effect before the first frame; auto stays on the
        // resilient baseline until telemetry promotes it.
        applyConfiguredTransportProfile()

        observeDisplayChanges()
        observeThermalState()
    }

    /// Start hosting with full display capture (default)
    func start() async throws {
        try await start(target: .fullDisplay)
    }

    /// Start hosting with a specific capture target (window or app)
    func start(target: HostCaptureTarget) async throws {
        guard !isRunning else {
            logger.info("Host session already running, skipping start")
            return
        }

        if configuration.requireAuthentication && hostPassword == nil {
            throw LocalCastError.connectionFailed("Set a host password before enabling authenticated hosting.")
        }
        self.captureTarget = target
        logger.info("Starting host session with target: \(String(describing: target))")
        transport.configureNetworkTuning(configuration.networkTuning ?? NetworkTuning())
        transport.fecEnabled = configuration.forwardErrorCorrection

        // Check and log accessibility permission status (but don't prompt repeatedly)
        if inputInjector.hasAccessibilityPermission {
            logger.info("✅ Accessibility permission granted - input forwarding will work")
        } else {
            logger.warning("⚠️ Accessibility permission NOT granted - input forwarding will NOT work!")
            logger.info("💡 Go to System Settings > Privacy & Security > Accessibility and enable TidalDrift")
            // Only log the warning - don't automatically open System Settings to avoid permission loops
            // User can manually grant permission via System Settings
        }

        // Start UDP transport first
        do {
            try transport.startListening(port: LocalCastConfiguration.hostPort)
            logger.info("✅ UDP transport listening on port \(LocalCastConfiguration.hostPort)")
        } catch {
            logger.error("❌ Failed to start UDP transport: \(error.localizedDescription)")
            throw error
        }

        isRunning = true
        startClientIdleTimer()
        logger.info("✅ Host session listening on port \(LocalCastConfiguration.hostPort) (capture deferred until client connects)")
    }

    // MARK: - Client idle timer

    /// Serialize expiry with incoming heartbeats and authentication. A stuck
    /// encoder, sleeping display or failed capture must not stall this check.
    private var clientIdleTimer: DispatchSourceTimer?

    private func startClientIdleTimer() {
        clientIdleTimer?.cancel()
        let timer = transport.makeReceiveTimer()
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            if !self.dropClientIfIdle() { self.checkPictureRefresh() }
        }
        timer.resume()
        clientIdleTimer = timer
    }

    /// Start ScreenCaptureKit once a client is connected and authenticated.
    func beginCaptureForClient() {
        // Claim the capture slot synchronously. ScreenCaptureKit setup happens
        // in the async task below, so without claiming up front a burst of
        // client packets (heartbeat + keyframe request arriving together) would
        // each pass this guard and start a second SCStream on top of the first.
        let claim = withCaptureState { () -> UInt64? in
            guard !captureActive, captureFailurePolicy.canStart(),
                  sessionStateLock.withLock({ running && _clientEndpoint != nil && _authState == .authenticated })
            else { return nil }
            captureActive = true
            return captureGeneration
        }
        guard let claim else { return }
        captureTransitions.enqueue { [weak self] in
            guard let self, self.isRunning, self.hasActiveClient, self.authState == .authenticated,
                  self.withCaptureState({
                      guard self.captureGeneration == claim, !self.captureFailurePolicy.isPaused else { return false }
                      self.beginStreamActivity()
                      return true
                  }) else { return }
            do {
                // Region-aware tiles need tightly-packed BGRA; the default video
                // path captures NV12. Choose the capture format from the current
                // mode before the stream is created.
                self.captureManager.regionAwareCapture = self.useRegionCapture
                switch self.captureTarget {
                case .fullDisplay:
                    try await self.startFullDisplayCapture()
                case .window(let windowID, let title):
                    self.logger.info("🪟 Starting window capture: '\(title)' (ID: \(windowID))")
                    try await self.startWindowCapture(windowID: windowID)
                case .app(let processID, let name):
                    self.logger.info("📱 Starting app capture: '\(name)' (PID: \(processID))")
                    try await self.startAppCapture(processID: processID)
                }
                guard self.confirmCaptureStart(claim) else { return }
                self.updateInputBounds()
                self.startWindowTracking()
                // A fresh capture/encoder starts at the configured fps/bitrate;
                // re-impose any active thermal caps on the new session.
                self.settingsRecovery.captureStarted()
                self.restoreStreamingParameters()
                self.refreshThermalPolicy(force: true)
                self.logger.info("✅ Capture started for connected client")
            } catch {
                self.logger.error("❌ Failed to start capture for client: \(error.localizedDescription)")
                guard await self.finishFailedStart(error, claim: claim) else { return }
                if self.restorePreviousCaptureSettings(after: error) {
                    self.beginCaptureForClient()
                    return
                }
                if let endpoint = self.clientEndpoint {
                    self.sendStreamError(error.localizedDescription, to: endpoint)
                }
                self.recoverFromCaptureStartFailure(error)
            }
        }
    }

    /// An SCStream start can finish after the viewer closed the window.
    /// Its queued teardown owns the stream and must be the last operation
    /// for that viewer, even if a replacement viewer already authenticated.
    func confirmCaptureStart(_ generation: UInt64) -> Bool {
        withCaptureState {
            guard captureActive, captureGeneration == generation, !captureFailurePolicy.isPaused else { return false }
            captureFailurePolicy.displayBecameAvailable()
            pictureHealth.started()
            return true
        }
    }

    /// A viewer's explicit app/window request replaces an existing capture.
    /// Reserve the new stream before ScreenCaptureKit can report a failure.
    func claimCaptureReplacement() -> (hadCapture: Bool, generation: UInt64)? {
        withCaptureState {
            guard captureFailurePolicy.canStart() else { return nil }
            let previous = captureActive
            captureActive = true
            return (previous, captureGeneration)
        }
    }

    /// Both heartbeat-driven starts and explicit stream requests charge the
    /// same viewer's budget. Hold the slot through cleanup.
    func finishFailedStart(_ error: Error, claim: UInt64) async -> Bool {
        guard let paused = withCaptureState({ () -> Bool? in
            guard captureGeneration == claim else { return nil }
            captureFailurePolicy.record(error)
            return captureFailurePolicy.isPaused
        }) else { return false }
        let failure = error as NSError
        if failure.domain == SCStreamError.errorDomain {
            logger.error("ScreenCaptureKit start failed (code \(failure.code, privacy: .public))")
        }
        stopWindowTracking()
        await captureManager.stopCapture()
        encoder.invalidate()
        guard withCaptureState({
            guard captureGeneration == claim else { return false }
            captureActive = false
            return true
        }) else { return false }
        if paused {
            reportCapturePaused()
            return false
        }
        endStreamActivity()
        return true
    }

    /// Stop ScreenCaptureKit when the viewer goes idle but keep UDP listening.
    private func suspendCaptureForIdleClient() {
        withCaptureState {
            captureActive = false
            captureViewerEpoch &+= 1
            captureFailurePolicy = CaptureFailurePolicy()
        }
        // Capture failures clear captureActive before the viewer leaves, but
        // can leave power assertions or a partially prepared display behind.
        // Those resources belong to the viewer and must always be released.
        endStreamActivity()
        releaseUserActivityAssertion()
        stopWindowTracking()
        cancelDimensionUpdate()
        transport.resetMediaPacing()

        // Put the stop in the FIFO *before* reopening authentication. Checking
        // hasActiveClient later could skip the stop on a rapid reconnect.
        captureTransitions.enqueue { [weak self] in
            guard let self else { return }
            self.stopWindowTracking()
            await self.captureManager.stopCapture()
            self.encoder.invalidate()
            self.inputInjector.captureBounds = nil
            self.targetPID = nil
            self.virtualDisplay.destroy()
            self.sessionStateLock.withLock { self.pendingCaptureStops -= 1 }
            self.logger.info("Stopped viewer capture. Host listener remains available.")
        }
    }

    // MARK: - Live Quality Tuning

    /// Apply live streaming quality changes from a `StreamingTuning` snapshot.
    /// Updates the encoder in-place (no session recreation) and adjusts the
    /// capture frame rate via `SCStream.updateConfiguration()`.
    func updateStreamingQuality(_ tuning: StreamingTuning) {
        guard isRunning else {
            logger.info("updateStreamingQuality: session not running, skipping")
            return
        }

        let oldDimension = effectiveMaxCaptureDimension
        let parameters = StreamingParameters(tuning)
        if oldDimension != parameters.captureDimension(configuration: configuration), isCaptureActive {
            settingsRecovery.remember(configuration: configuration, parameters: streamingParameters)
        }
        storeStreamingParameters(parameters)
        let fps = parameters.fps
        let bitrate = parameters.bitrateMbps
        let quality = parameters.quality
        let kfi = parameters.keyframeInterval
        if oldDimension != effectiveMaxCaptureDimension {
            scheduleDimensionUpdate()
        }

        // Apply encoder property changes on the same serial queue the adaptive
        // controller uses, never on the caller's (often main) thread. A
        // VTSessionSetProperty can block for the duration of an in-flight
        // encode; doing that on the main thread froze the UI, and doing it
        // concurrently from several threads wedged the encoder service.
        adaptiveQueue.async { [weak self] in
            guard let self else { return }

            self.lastRequestedFps = fps
            let cappedFps = min(fps, self.thermalFpsCap, self.codecFpsCap)
            let cappedBitrate = max(Int(Double(bitrate) * self.adaptiveScale * self.thermalBitrateScale), 5)

            self.encoder.updateLiveParameters(
                bitrateMbps: cappedBitrate,
                fps: cappedFps,
                quality: quality,
                keyframeIntervalSeconds: kfi
            )

            guard self.withCaptureState({ self.captureActive }) else { return }

            self.captureManager.enqueueFrameRate(cappedFps)
        }
    }

    private func restorePreviousCaptureSettings(after error: Error) -> Bool {
        guard let previous = settingsRecovery.takeFallback() else { return false }
        var restored = configuration
        restored.codec = previous.configuration.codec
        restored.maxDimensionOverride = previous.configuration.maxDimensionOverride
        restored.qualityPreset = previous.configuration.qualityPreset
        restored.regionAware = previous.configuration.regionAware
        sessionStateLock.withLock {
            storedConfiguration = restored
            fallbackActive = false
            fallbackRequested = false
        }
        storeStreamingParameters(previous.parameters)
        let message = "Could not apply streaming settings. Restoring the previous working settings: \(error.localizedDescription)"
        onSettingsApplyFailed?(message)
        if let endpoint = clientEndpoint { sendStreamError(message, to: endpoint) }
        return true
    }

    /// Reapply the last requested values after any encoder or display rebuild.
    func restoreStreamingParameters() {
        guard let parameters = streamingParameters else { return }
        adaptiveQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.lastRequestedFps = parameters.fps
            let cappedFps = min(parameters.fps, self.thermalFpsCap, self.codecFpsCap)
            self.encoder.updateLiveParameters(
                fps: cappedFps,
                quality: parameters.quality,
                keyframeIntervalSeconds: parameters.keyframeInterval
            )
            self.applyAdaptiveBitrate()
            self.captureManager.enqueueFrameRate(cappedFps)
        }
    }

    private func cancelDimensionUpdate() {
        sessionStateLock.lock()
        dimensionUpdateTask?.cancel()
        dimensionUpdateTask = nil
        sessionStateLock.unlock()
    }

    private func scheduleDimensionUpdate() {
        sessionStateLock.lock()
        dimensionUpdateTask?.cancel()
        dimensionUpdateTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 600_000_000) } catch { return }
            guard let self, self.isRunning else { return }
            await self.retarget(to: self.captureTarget)
        }
        sessionStateLock.unlock()
    }

    func stop() async {
        guard isRunning else { return }
        isRunning = false
        cancelDimensionUpdate()

        clientIdleTimer?.cancel()
        clientIdleTimer = nil
        withCaptureState { captureActive = false }
        endStreamActivity()
        stopWindowTracking()
        releaseUserActivityAssertion()
        resetAdaptiveBitrate()

        await captureTransitions.run { [weak self] in
            await self?.captureManager.stopCapture()
            self?.virtualDisplay.destroy()
        }
        encoder.invalidate()
        transport.stopListening()
        resetAuthForNewClient()

        // Clear input bounds
        inputInjector.captureBounds = nil

        clearActiveClient()
        isRunning = false
        logger.info("Host session stopped")
    }

    // MARK: - ScreenCaptureManagerDelegate

    func prepareVideo(width: Int, height: Int, frameRate: Int) throws -> (width: Int, height: Int, fps: Int) {
        // A previous stream may have finished a callback while it was
        // being detached. Only this new encoder can satisfy startup.
        pictureHealth.reset()
        let preferred = effectiveCodec
        let tuning = streamingParameters
        let thermal = StreamingThermalPolicy(state: ProcessInfo.processInfo.thermalState,
                                             enabled: configuration.thermalThrottle)
        let requested = min(tuning?.fps ?? frameRate, thermal.frameRateCap)
        let bitrate = max(5, Int(Double(effectiveBitrateMbps) * thermal.bitrateScale))
        let quality = tuning?.quality ?? configuration.encoderQuality
        for codec in preferred == .hevc ? [preferred, .h264] : [preferred] {
            let (w, h) = VideoStreamPolicy.fit(width: width, height: height,
                limit: effectiveMaxCaptureDimension, codec: codec)
            let fpsLimit = VideoStreamPolicy.fps(120, codec: codec, width: w, height: h)
            let fps = min(requested, fpsLimit)
            guard encoder.setup(width: w, height: h, codec: codec, bitrateMbps: bitrate,
                                fps: fps, quality: quality, allowDimensionFallback: false) else { continue }
            sessionStateLock.withLock {
                videoSize = (w, h)
                videoFpsLimit = fpsLimit
                if codec != preferred { fallbackActive = true }
            }
            forceInitialKeyframes()
            return (w, h, fps)
        }
        throw LocalCastError.encoderInitializationFailed
    }

    func screenCaptureManager(_ manager: ScreenCaptureManager, stream: SCStream, didOutput sampleBuffer: CMSampleBuffer) {
        guard sessionStateLock.withLock({
            running && _clientEndpoint != nil && _authState == .authenticated && pendingCaptureStops == 0
        }), manager.isCurrentOutputStream(stream) else { return }
        let status = manager.lastFrameStatus
        pictureHealth.sample(status: status, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                             hasSurface: CMSampleBufferGetImageBuffer(sampleBuffer) != nil)
        if let status, status != .complete && status != .idle { return }

        let regions = useRegionCapture
        if regions, let change = manager.lastFrameChange,
           handleRegionAware(sampleBuffer, change: change) {
            return
        }

        // An idle callback can have no surface. In that case the pong
        // confirms the unchanged picture without inventing a new frame.
        if let change = manager.lastFrameChange, change.isIdle,
           !encoder.hasPendingForceKeyFrame,
           Date().timeIntervalSince(lastEncodedFrameAt) < Self.idleHeartbeatInterval {
            return
        }

        guard let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if regions, configuration.refineEdges != false,
           sessionStateLock.withLock({ viewerFeedback?.acceptsTiles == true }),
           CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA {
            let budget = min(PictureRefinement.maximumBytes, effectiveBitrateMbps * 1_000)
            refiner.stage(image, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                          budget: budget) { [weak self, weak stream] sequence, data in
                guard let self, let stream, self.captureManager.isCurrentOutputStream(stream) else { return }
                self.sendRefinement(sequence: sequence, payload: data)
            }
        } else {
            refiner.cancel()
        }
        lastEncodedFrameAt = Date()
        encoder.encode(sampleBuffer) { message in
            self.recoverCapture(after: LocalCastError.connectionFailed(message), from: stream)
        }
    }

    // MARK: - Region-aware streaming

    /// Decide TILE vs VIDEO for this frame. Returns true if the frame was handled
    /// here (tiles sent, or an idle no-op); false to fall through to video encode.
    private func handleRegionAware(_ sampleBuffer: CMSampleBuffer, change: ScreenCaptureManager.FrameChangeInfo) -> Bool {
        let now = Date()

        // Periodic / requested full refresh forces a VIDEO keyframe to heal any
        // lost tiles and to seed the client canvas at session start.
        if pendingFullRefresh || encoder.hasPendingForceKeyFrame
            || now.timeIntervalSince(lastFullRefresh) >= Self.regionFullRefreshInterval {
            // Idle callbacks without a surface cannot satisfy a sync request.
            guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return true }
            pendingFullRefresh = false
            lastFullRefresh = now
            frameMode = .video
            lowCoverageStreak = 0
            encoder.forceKeyFrame()
            return false
        }

        // Nothing changed: send nothing.
        if change.isIdle || change.coverage <= 0 { return true }
        refiner.cancel()

        // Large change -> VIDEO (entering from TILE forces a keyframe).
        if change.dirtyRects.isEmpty || change.coverage >= Self.regionVideoCoverage || isLikelyMotion(change) {
            if frameMode == .tile {
                encoder.forceKeyFrame()
                lastFullRefresh = now
            }
            frameMode = .video
            lowCoverageStreak = 0
            return false
        }

        // Small change. Require a streak of low-coverage frames before committing
        // to TILE so brief lulls during motion don't cause mode flapping.
        lowCoverageStreak = change.coverage <= Self.regionTileMaxCoverage ? lowCoverageStreak + 1 : 0
        if frameMode == .video {
            guard lowCoverageStreak >= Self.regionLowStreakNeeded else { return false }
            // Video callbacks run asynchronously. Finish the last motion
            // picture before allocating the first dependent tile sequence.
            guard encoder.flushPendingFrames(), !encoder.hasPendingForceKeyFrame else {
                encoder.forceKeyFrame()
                return false
            }
            frameMode = .tile
        }

        if sendDirtyTiles(sampleBuffer, rects: change.dirtyRects) { return true }
        frameMode = .video
        lowCoverageStreak = 0
        encoder.forceKeyFrame()
        return false
    }

    /// Multiple dirty rects with non-trivial coverage usually means motion
    /// (e.g. a window drag: old rect + new rect). Use the video path for this so
    /// the moving object is temporally coherent rather than patched by independent
    /// tiles that can go stale or arrive unevenly.
    private func isLikelyMotion(_ change: ScreenCaptureManager.FrameChangeInfo) -> Bool {
        change.dirtyRects.count > 1 && change.coverage >= Self.regionMotionRectCoverage
    }

    /// Crop the dirty bounding box and send it as a lossless tile. Returns true
    /// if handled; false to fall back to video (e.g. the union got too large).
    private func sendDirtyTiles(_ sampleBuffer: CMSampleBuffer, rects: [CGRect]) -> Bool {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return false }
        // Tiles are cropped as tightly-packed 32BGRA. If the capture format does
        // not match (a stale frame from before a mode switch), fall through to the
        // video encoder rather than reinterpreting NV12 bytes as BGRA.
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return false }
        let pw = CVPixelBufferGetWidth(pixelBuffer)
        let ph = CVPixelBufferGetHeight(pixelBuffer)
        guard pw > 0, ph > 0 else { return false }

        let union = rects.reduce(CGRect.null) { $0.union($1) }
            .integral
            .intersection(CGRect(x: 0, y: 0, width: pw, height: ph))
        guard !union.isNull, union.width >= 1, union.height >= 1 else { return true }

        // If the bounding box covers most of the frame, video is more efficient.
        if Double(union.width * union.height) / Double(pw * ph) >= Self.regionVideoCoverage {
            frameMode = .video
            encoder.forceKeyFrame()
            lastFullRefresh = Date()
            return false
        }

        let x = Int(union.minX), y = Int(union.minY)
        let w = Int(union.width), h = Int(union.height)
        guard let bgra = cropBGRA(pixelBuffer, x: x, y: y, w: w, h: h),
              let payload = TileCodec.encode(x: x, y: y, width: w, height: h, bgra: bgra) else {
            return false
        }

        enqueueMedia(.tileUpdate, payload: payload)
        return true
    }

    /// Copy a tightly packed BGRA sub-rectangle out of a 32BGRA pixel buffer.
    private func cropBGRA(_ pixelBuffer: CVPixelBuffer, x: Int, y: Int, w: Int, h: Int) -> Data? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let pw = CVPixelBufferGetWidth(pixelBuffer)
        let ph = CVPixelBufferGetHeight(pixelBuffer)
        guard x >= 0, y >= 0, w > 0, h > 0, x + w <= pw, y + h <= ph else { return nil }

        var out = Data(count: w * h * 4)
        out.withUnsafeMutableBytes { dst in
            guard let dstBase = dst.baseAddress else { return }
            for row in 0..<h {
                let src = base.advanced(by: (y + row) * bytesPerRow + x * 4)
                let dstRow = dstBase.advanced(by: row * w * 4)
                memcpy(dstRow, src, w * 4)
            }
        }
        return out
    }

    private func sendRefinement(sequence: UInt32, payload: Data) {
        sessionStateLock.withLock {
            guard running, _authState == .authenticated, pendingCaptureStops == 0, viewerFeedback?.acceptsTiles == true,
                  storedConfiguration.regionAware, storedConfiguration.refineEdges != false,
                  _sequenceNumber == sequence, let endpoint = _clientEndpoint else { return }
            let packet = LocalCastPacket(type: .refinement, sequenceNumber: sequence,
                                         timestamp: Date().timeIntervalSince1970, payload: payload)
            transport.send(packet: packet, to: endpoint)
        }
    }

    /// Bind sequence, destination and transport key to one viewer. Once
    /// teardown starts, no old capture callback can target the next viewer.
    private func enqueueMedia(_ type: LocalCastPacket.PacketType, payload: Data,
                              keyFrame: Bool = false, pts: CMTime? = nil) {
        let first = sessionStateLock.withLock { () -> Bool in
            guard running, _authState == .authenticated, pendingCaptureStops == 0,
                  let endpoint = _clientEndpoint else { return false }
            _sequenceNumber &+= 1
            pictureHealth.submitted(_sequenceNumber, keyFrame: keyFrame, pts: pts)
            let packet = LocalCastPacket(type: type, sequenceNumber: _sequenceNumber,
                                         timestamp: Date().timeIntervalSince1970, payload: payload)
            if let pts { refiner.encoded(pts: pts, sequence: _sequenceNumber) }
            if let connection = _clientConnection {
                transport.send(packet: packet, on: connection, isKeyFrame: keyFrame)
            } else {
                transport.send(packet: packet, to: endpoint, isKeyFrame: keyFrame)
            }
            guard type == .videoFrame, !_hasSentFirstVideoPacket else { return false }
            _hasSentFirstVideoPacket = true
            return true
        }
        if first {
            logger.info("First video packet sent to viewer")
            onViewerStateChanged?()
        }
    }

    func screenCaptureManager(_ manager: ScreenCaptureManager, stream: SCStream, didFailWithError error: Error) {
        recoverCapture(after: error, from: stream, alreadyStopped: true)
    }

    /// Keep the failed capture's slot claimed until teardown has finished. A
    /// heartbeat can otherwise start a replacement while this callback waits
    /// to run, and the delayed stop then shuts down the working stream.
    @discardableResult
    func recoverCapture(after error: Error, from stream: SCStream, alreadyStopped: Bool = false,
                        unansweredRefresh: UInt64? = nil) -> Task<Void, Never>? {
        guard isRunning, hasActiveClient else { return nil }
        let stopRequested = CaptureFailurePolicy.isStopRequest(error)
        guard let claim = withCaptureState({ () -> (generation: UInt64, viewer: UInt64)? in
            // While the old stop is queued its SCStream can still be current,
            // even though the next viewer has already claimed capture.
            guard captureActive, !captureFailurePolicy.isPaused,
                  sessionStateLock.withLock({ pendingCaptureStops == 0 }) else { return nil }
            if stopRequested {
                // Observe a live stream's stop immediately, before a queued
                // display change can replace it. A retired stream has no say.
                guard captureManager.isCurrentOutputStream(stream) else { return nil }
                captureFailurePolicy.record(error)
            }
            return (captureGeneration, captureViewerEpoch)
        }) else { return nil }
        return captureTransitions.enqueue { [weak self] in
            guard let self, self.isRunning, self.hasActiveClient,
                  self.withCaptureState({ self.captureViewerEpoch == claim.viewer
                      && (stopRequested || (!self.captureFailurePolicy.isPaused && self.captureGeneration == claim.generation)) })
                  else { return }
            let current = self.captureManager.isCurrentOutputStream(stream)
            guard stopRequested || current else { return }
            if let token = unansweredRefresh, !self.pictureHealth.stillOverdue(token) { return }
            let failure = error as NSError
            if unansweredRefresh != nil {
                self.logger.warning("Restarting capture for unanswered refresh. \(self.pictureHealth.reason(), privacy: .public)")
            } else if failure.domain == SCStreamError.errorDomain {
                self.logger.error("ScreenCaptureKit stopped capture (code \(failure.code, privacy: .public))")
            } else {
                self.logger.error("Capture failed: \(error.localizedDescription)")
            }
            let silent = unansweredRefresh != nil && self.pictureHealth.silentAfterPicture
            guard let paused = self.withCaptureState({ () -> Bool? in
                guard self.captureViewerEpoch == claim.viewer,
                      stopRequested || self.captureGeneration == claim.generation else { return nil }
                if !silent { self.captureFailurePolicy.record(error) }
                return self.captureFailurePolicy.isPaused
            }) else { return }
            if !paused && !silent { _ = self.restorePreviousCaptureSettings(after: error) }
            self.stopWindowTracking()
            if unansweredRefresh != nil { self.inputInjector.releaseHeldInput() }
            if alreadyStopped, current {
                await self.captureManager.acknowledgeStop(of: stream)
            } else {
                await self.captureManager.stopCapture()
            }
            if unansweredRefresh != nil {
                self.encoder.invalidate()
                self.transport.resetMediaPacing()
            }
            if !paused && !silent { try? await Task.sleep(nanoseconds: 800_000_000) }
            let released = self.withCaptureState {
                guard self.captureViewerEpoch == claim.viewer,
                      stopRequested || self.captureGeneration == claim.generation else { return false }
                self.captureActive = false
                return true
            }
            guard released, self.isRunning, self.hasActiveClient else { return }
            if paused {
                self.reportCapturePaused()
                return
            }
            self.beginCaptureForClient()
            self.encoder.forceKeyFrame()
        }
    }

    /// Called on the capture transition queue once for a paused viewer.
    private func reportCapturePaused() {
        encoder.invalidate()
        stopWindowTracking()
        endStreamActivity()
        releaseUserActivityAssertion()
        inputInjector.releaseHeldInput()
        inputInjector.restoreApps()
        stopClipboardSync()
        onViewerStateChanged?()
        if let endpoint = clientEndpoint {
            sendStreamError(StreamResponse.pausedMessage, to: endpoint)
        }
    }

    // MARK: - VideoEncoderDelegate

    func videoEncoder(_ encoder: VideoEncoder, didOutput packet: Data, isKeyFrame: Bool, timestamp: CMTime) {
        if isCaptureActive { settingsRecovery.encodedFrame() }
        enqueueMedia(.videoFrame, payload: packet, keyFrame: isKeyFrame, pts: timestamp)
    }

    // MARK: - UDPTransportDelegate

    /// A bounded sender queue omitted media. Refresh video and tiles after the
    /// accepted frames finish, without labelling a local queue limit as network loss.
    func udpTransportNeedsMediaRefresh(_ transport: UDPTransport) {
        pictureHealth.request()
        pendingFullRefresh = true
        encoder.forceKeyFrame()
    }

    /// Reduce encode load when a frame exceeds the receiver fragment cap.
    func udpTransportFrameExceededCapacity(_ transport: UDPTransport, fragments: Int, limit: Int) {
        handleTransportOverCapacity(fragments: fragments, limit: limit)
    }

    /// Make `endpoint` the single active viewer (newest-wins takeover). An older
    /// viewer stops receiving video once a new one connects or authenticates, so
    /// a fresh connection always works even if a previous session is still
    /// holding the slot. Resets per-client send state so the new viewer is
    /// treated as fresh (and gets a keyframe burst from the caller).
    func setActiveClient(endpoint: NWEndpoint, connection: NWConnection?) {
        let loopback = Self.isLocalEndpoint(endpoint)

        // One lock hold for the whole transition so a concurrent reader (the
        // capture or encoder queue) never observes a half-installed client.
        sessionStateLock.lock()
        let isNewClient = _clientEndpoint.map { String(describing: $0) != String(describing: endpoint) } ?? true
        _clientEndpoint = endpoint
        _clientConnection = connection
        _isLoopbackConnection = loopback
        _lastClientPacketAt = Date()
        if isNewClient {
            _hasSentFirstVideoPacket = false
            // Region-aware: force a full refresh so the new viewer's canvas is
            // seeded before any tiles arrive.
            _pendingFullRefresh = true
        }
        sessionStateLock.unlock()

        transport.pacingBypassed = loopback
        if isNewClient {
            onViewerStateChanged?()
            transport.resetMediaPacing()
            resetAdaptiveBitrate(graceUntil: ProcessInfo.processInfo.systemUptime + 4)
            // Region-aware state (frameMode, lowCoverageStreak, lastFullRefresh)
            // is owned by the capture thread; _pendingFullRefresh (set above
            // under the lock) makes handleRegionAware reset it to VIDEO on the
            // next frame, so it is not touched from this queue.
            logger.info("👤 Active viewer → \(String(describing: endpoint)) (loopback: \(loopback))")
        }
    }

    /// True when a viewer endpoint or connection is installed.
    var hasActiveClient: Bool {
        sessionStateLock.lock()
        defer { sessionStateLock.unlock() }
        return _clientEndpoint != nil || _clientConnection != nil
    }

    /// Peer identity follows the session key across address changes. Clear
    /// replay history, permissions and codec overrides only on actual teardown.
    private func forgetViewerLocked() {
        _clientEndpoint = nil
        _clientConnection = nil
        _lastClientPacketAt = nil
        _hasSentFirstVideoPacket = false
        _allowedAppPIDs = []
        _allowedWindowIDs = []
        pendingPairing = nil
        replayWindow = HostReplayWindow()
        fallbackActive = false
        fallbackRequested = false
        viewerFeedback = nil
        _viewerDisplayProfile = nil
        encoder.useLengthPrefixedVideo = false
        startup.reset()
        videoSize = nil
        videoFpsLimit = Int.max
        refiner.cancel()
        if storedConfiguration.requireAuthentication { _authState = .waitingForAuth }
    }

    /// Atomically clear the active client and its per-client send state.
    private func clearActiveClient() {
        sessionStateLock.lock()
        forgetViewerLocked()
        sessionStateLock.unlock()
        releaseViewerResources()
    }

    private func releaseViewerResources() {
        // UDP offers no delivery guarantee, so a key or button release can be
        // lost with the client already gone. Clear the latch here or the host
        // keyboard stays stuck for whoever is sitting in front of it.
        inputInjector.releaseHeldInput()
        // A viewer that isolated an app and then left would otherwise leave
        // every other host app hidden until the whole session stopped.
        inputInjector.restoreApps()

        stopClipboardSync()
    }

    /// Runs on the same receive queue as a graceful disconnect. Only a
    /// validated packet refreshes the deadline, never an outgoing video frame.
    @discardableResult
    func dropClientIfIdle(at now: Date = Date()) -> Bool {
        endViewer(ifIdleAt: now)
    }

    @discardableResult
    private func endViewer(ifIdleAt now: Date? = nil) -> Bool {
        guard sessionStateLock.withLock({
            guard _clientEndpoint != nil || _clientConnection != nil else { return false }
            if let now {
                guard let last = _lastClientPacketAt, now.timeIntervalSince(last) >= Self.clientIdleTimeout else { return false }
            }
            pendingCaptureStops += 1
            forgetViewerLocked()
            return true
        }) else { return false }
        if now != nil { logger.info("Viewer heartbeats expired. Releasing capture.") }
        releaseViewerResources()
        suspendCaptureForIdleClient()
        resetAuthForNewClient()
        onViewerStateChanged?()
        return true
    }

    // MARK: - Adaptive bitrate control

    /// Must be called on `adaptiveQueue`.
    private func applyAdaptiveBitrate() {
        let target = effectiveBitrateMbps
        let scaled = Int(Double(target) * adaptiveScale)
        // Thermal pressure caps the result after loss adaptation so a hot host
        // cools even on a clean link; floor at 5 Mbps so the stream stays usable.
        let thermal = max(Int(Double(scaled) * thermalBitrateScale), 5)
        encoder.updateLiveParameters(bitrateMbps: thermal)
    }

    private func resetAdaptiveBitrate(graceUntil: TimeInterval = 0) {
        adaptiveQueue.async { [weak self] in
            guard let self else { return }
            self.bitratePolicy = StreamingBitratePolicy(graceUntil: graceUntil)
            // Re-arm the full capacity ladder. This runs only on a genuinely new
            // client (the isNewClient path) or on stop, never mid-session for the
            // same client, so clearing the resolution cap here lets a fresh client
            // on a capable/jumbo link re-probe at full resolution without
            // penalizing it for a prior client's weak link. The ladder re-engages
            // only if this client's link still cannot carry it. It stays
            // non-flapping within a single client session because nothing resets
            // these mid-stream. This is capture-only state; no keys are touched.
            self.capacityBitrateCuts = 0
            self.capacityDimensionCap = 0
        }
    }

    // MARK: - Transport capacity reduction

    /// Handle the transport's "frame exceeded fragment cap" signal. Steps encode
    /// load down (bitrate first, then resolution) on adaptiveQueue so it
    /// serializes with the adaptive controller. Engages regardless of
    /// configuration.adaptiveQuality: an undeliverable keyframe is a correctness
    /// failure, not a quality preference.
    private func handleTransportOverCapacity(fragments: Int, limit: Int) {
        adaptiveQueue.async { [weak self] in
            guard let self, self.isRunning else { return }

            // Step 1: a couple of multiplicative bitrate cuts first (cheap, no
            // capture restart). Reuse the adaptive scale + applyAdaptiveBitrate
            // so the existing rate-control path drives the encoder, and lower the
            // recovery ceiling so a later clean-link recovery cannot undo the cut
            // and oscillate. Force a fresh keyframe so recovery does not wait for
            // the next scheduled IDR.
            if self.capacityBitrateCuts < Self.capacityMaxBitrateCuts {
                self.capacityBitrateCuts += 1
                self.bitratePolicy.cutForCapacity()
                self.applyAdaptiveBitrate()
                self.pictureHealth.request()
                self.encoder.forceKeyFrame()
                self.logger.warning("📉 Transport over capacity (\(fragments) frags > \(limit)): cut bitrate, scale=\(String(format: "%.2f", self.adaptiveScale)) [cut \(self.capacityBitrateCuts)/\(Self.capacityMaxBitrateCuts)]")
                return
            }

            // Step 2: bitrate cuts exhausted and keyframes still don't fit.
            // Reduce the capture/encode resolution, which deterministically
            // shrinks the keyframe. Step the ladder once; never restore.
            self.reduceCaptureResolutionForCapacity()
        }
    }

    /// Capture longest-edge cap currently in effect: the configured preset value
    /// further reduced by any transport-capacity cap imposed when keyframes were
    /// too large to deliver. Read on the capture-setup path.
    var effectiveMaxCaptureDimension: Int {
        let configured = streamingParameters?.captureDimension(configuration: configuration)
            ?? configuration.maxCaptureDimension
        let cap = capacityDimensionCap
        return VideoStreamPolicy.dimension(cap > 0 ? min(configured, cap) : configured, codec: effectiveCodec)
    }

    /// Step the capture resolution down one rung of the capacity ladder and
    /// restart capture with the same target. Must be called on adaptiveQueue.
    private func reduceCaptureResolutionForCapacity() {
        if capacityRestartInFlight { return }

        let current = effectiveMaxCaptureDimension
        guard let next = StreamingBitratePolicy.nextDimension(below: current) else {
            logger.warning("⚠️ Transport over capacity but capture is already at the minimum ladder dimension (\(current)); leaving as-is")
            return
        }

        capacityDimensionCap = next
        capacityRestartInFlight = true
        // A fresh, smaller resolution gets a fresh bitrate budget: re-allow
        // bitrate cuts so, if it still does not fit, step 1 runs again before
        // dropping resolution further. The ceiling stays where the prior cuts
        // left it, so the link does not bounce back to full bitrate.
        capacityBitrateCuts = 0
        logger.warning("📐 Transport over capacity: reducing capture dimension \(current) -> \(next) to shrink keyframes")

        Task { [weak self] in
            guard let self else { return }
            await self.retarget(to: self.captureTarget)
            self.capacityRestartInFlight = false
        }
    }

    /// A new UDP socket is not proof of identity or a request to share.
    /// Pairing claims a protected slot. For view-only sessions wait for a
    /// valid heartbeat or refresh request before starting capture.
    private func admitViewOnly(_ packet: LocalCastPacket, from endpoint: NWEndpoint) -> Bool {
        if let active = clientEndpoint {
            if active == endpoint { return true }
            if isCapturePaused || lastClientPacketAt.map({ Date().timeIntervalSince($0) < Self.keylessTakeoverGrace }) == true {
                if packet.type == .heartbeat { sendPong(for: packet, to: endpoint) }
                return false
            }
        }
        guard packet.type == .heartbeat || packet.type == .keyframeRequest else { return false }
        setActiveClient(endpoint: endpoint, connection: nil)
        if isCaptureActive { forceInitialKeyframes() }
        return true
    }

    /// Reply to a client heartbeat. The pong echoes the ping's sequence number
    /// and timestamp so the client measures RTT from its own clock (host
    /// processing included, clock skew excluded), and carries one flags byte:
    /// bit 0 set means Fast LAN is active, so the client can widen its own
    /// reassembly window to match. Older clients ignore both.
    private func sendPong(for ping: LocalCastPacket, to endpoint: NWEndpoint) {
        profileLock.lock()
        var flags: UInt8 = _fastLANActive ? Self.pongFlagFastLAN : 0
        profileLock.unlock()
        let active = clientEndpoint == endpoint
        let paused = isCapturePaused
        if paused, active { flags |= Self.pongFlagCapturePaused }
        let idle = active && !paused && access == .authenticated ? pictureHealth.idleSequence() : nil
        let capabilities = access.capabilities(accessibility: inputInjector.hasAccessibilityPermission)
        let pong = LocalCastPacket(
            type: .heartbeat,
            sequenceNumber: ping.sequenceNumber,
            timestamp: ping.timestamp,
            // Second byte advertises input permission and eager-drop support.
            // Old viewers only read byte zero and remain compatible.
            payload: IdlePicture.pong(flags: flags, capabilities: capabilities, idleSequence: idle)
        )
        transport.send(packet: pong, to: endpoint)
    }

    static let pongFlagFastLAN: UInt8 = 0x01
    static let pongFlagCapturePaused: UInt8 = 0x02

    /// How recently the keyless viewer must have sent anything for a new
    /// source to be refused the active slot. Clients heartbeat every second,
    /// so three missed beats means the old socket is gone.
    static let keylessTakeoverGrace: TimeInterval = 3

    /// Legacy viewers still receive bounded retries. An upgraded viewer
    /// acknowledges successful decode and cancels the remaining burst.
    func forceInitialKeyframes() {
        refiner.cancel()
        let token = sessionStateLock.withLock { () -> UInt64 in
            _pendingFullRefresh = true
            return startup.start(after: _sequenceNumber)
        }
        encoder.forceKeyFrame()
        for delay in [0.3, 0.8, 1.5, 3.0] {
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.sessionStateLock.withLock {
                    guard self.running, self._authState == .authenticated, self._clientEndpoint != nil,
                          self.startup.shouldRetry(token) else { return }
                    self.encoder.forceKeyFrame()
                }
            }
        }
    }

    private var receivedInputCount: UInt64 = 0

    // swiftlint:disable cyclomatic_complexity function_body_length
    func udpTransport(_ transport: UDPTransport, didReceivePacket packet: LocalCastPacket, wasAuthenticated: Bool, from endpoint: NWEndpoint) {
        guard isRunning, transport === self.transport else { return }
        let mode = access
        guard mode.allows(packet.type, authenticated: wasAuthenticated) else { return }
        // Pongs carry flags and clipboard announcements from this host use a
        // reserved sequence. Neither is a valid request in the other direction.
        if packet.type == .heartbeat && !packet.payload.isEmpty { return }
        if packet.type == .clipboardUpdate && packet.sequenceNumber == .max { return }

        switch mode {
        case .pairing:
            switch packet.type {
            case .authRequest: handleAuthRequest(payload: packet.payload, from: endpoint)
            case .authComplete: handleAuthComplete(payload: packet.payload, from: endpoint)
            case .heartbeat: sendPong(for: packet, to: endpoint)
            default: break
            }
            return
        case .viewOnly:
            guard admitViewOnly(packet, from: endpoint) else { return }
            lastClientPacketAt = Date()
        case .authenticated:
            // Reject duplicates before they can redirect video, extend the
            // idle timer, acquire power assertions, or act on the remote Mac.
            guard sessionStateLock.withLock({
                guard _authState == .authenticated, _clientEndpoint != nil,
                      replayWindow.admit(packet) else { return false }
                _lastClientPacketAt = Date()
                return true
            }) else { return }
            if packet.type != .disconnect, clientEndpoint != endpoint {
                setActiveClient(endpoint: endpoint, connection: nil)
                forceInitialKeyframes()
            }
            if packet.type != .disconnect { declareRemoteUserActivity() }
        }
        if isCapturePaused, packet.type != .disconnect {
            if packet.type == .heartbeat { sendPong(for: packet, to: endpoint) }
            return
        }

        if authState == .authenticated, hasActiveClient, packet.type != .disconnect {
            // beginCaptureForClient is idempotent (it re-checks and claims the
            // slot under the lock), so just call it; no need to pre-check here.
            beginCaptureForClient()
        }

        switch packet.type {
        case .inputEvent:
            receivedInputCount += 1

            let input = InputInjector.RemoteInput.deserialize(packet.payload)
            if let limiter = inputRateLimiter, !limiter.shouldAllow(input) {
                if receivedInputCount % 100 == 0 {
                    lcDebug("[INPUT-DIAG] ⚠️ RATE LIMITED: dropped input #\(receivedInputCount)")
                }
                return
            }

            if let input {
                // Log clicks/keys always, moves periodically
                let isSignificant: Bool
                switch input {
                case .mouseDown, .mouseUp, .keyDown, .keyUp:
                    isSignificant = true
                default:
                    isSignificant = receivedInputCount <= 5 || receivedInputCount % 200 == 0
                }

                if isSignificant {
                    lcDebug("[INPUT-DIAG] 📥 RECEIVED input #\(receivedInputCount) from \(endpoint)")
                    lcDebug("[INPUT-DIAG]    isLoopback=\(isLoopbackConnection), hasAccessibility=\(inputInjector.hasAccessibilityPermission)")
                }

                if isLoopbackConnection {
                    if isSignificant {
                        lcDebug("[INPUT-DIAG] ⛔ BLOCKED: loopback connection — injection skipped to prevent cursor feedback")
                    }
                } else {
                    if isSignificant {
                        lcDebug("[INPUT-DIAG] ✅ INJECTING input #\(receivedInputCount)")
                    }
                    inputInjector.inject(input)
                }
            } else {
                lcDebug("[INPUT-DIAG] ❌ DESERIALIZE FAILED: input #\(receivedInputCount), payload: \(packet.payload.count) bytes, first byte: \(packet.payload.first ?? 0)")
            }

        case .heartbeat:
            sendPong(for: packet, to: endpoint)

        case .keyframeRequest:
            // A decoder reset, renderer retry or missing fragment needs an IDR.
            // Count losses once, through authenticated telemetry only.
            logger.info("🔑 LocalCast: Received keyframe request from client")
            pictureHealth.request()
            encoder.forceKeyFrame()
            pendingFullRefresh = true  // region-aware: send a full frame to heal

        case .appListRequest:
            // Client wants to know what apps are available to stream
            lcDebug("📋 HostSession: Received app list request from client")
            guard let key = sessionKey else { return }
            Task {
                guard self.sessionKey == key, self.isRunning else { return }
                await handleAppListRequest(replyTo: endpoint)
            }

        case .streamAppRequest:
            // Client wants to stream a specific app/window
            lcDebug("🎬 HostSession: Received stream request from client")
            guard let key = sessionKey else { return }
            Task {
                guard self.sessionKey == key, self.isRunning else { return }
                await handleStreamRequest(payload: packet.payload, replyTo: endpoint)
            }

        case .windowResize:
            handleWindowResize(payload: packet.payload)

        case .focusAppRequest:
            handleFocusAppRequest(payload: packet.payload)

        case .isolateAppRequest:
            handleIsolateAppRequest(payload: packet.payload)

        case .restoreAppsRequest:
            handleRestoreAppsRequest()

        case .requestH264:
            guard packet.payload.isEmpty else { return }
            requestH264Fallback()

        case .qualityUpdate:
            handleQualityUpdate(payload: packet.payload)

        case .clipboardUpdate:
            guard let key = sessionKey, packet.payload.count <= LocalCastConfiguration.clipboardInlinePacketCap,
                  let payload = try? JSONDecoder().decode(ClipboardUpdatePayload.self, from: packet.payload) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning, self.sessionKey == key, self.hasActiveClient else { return }
                self.clipboardEngine?.handleRemoteUpdate(payload)
            }

        case .mediaFeedback:
            if let feedback = ViewerMediaFeedback(payload: packet.payload) { receiveMediaFeedback(feedback) }

        case .displayProfile:
            guard packet.payload.count <= 1024,
                  let profile = try? JSONDecoder().decode(ViewerDisplayProfile.self, from: packet.payload) else { return }
            receiveDisplayProfile(profile)

        case .stats:
            if let telemetry = try? JSONDecoder().decode(LocalCastClientTelemetry.self, from: packet.payload) {
                noteClientTelemetry(telemetry)
            }

        case .disconnect:
            // Graceful client departure. The wasAuthenticated gate above means a
            // keyed session cannot be torn down by a forged plaintext packet.
            // Re-arming immediately lets the next client authenticate without
            // waiting out the idle timeout.
            logger.info("👋 Client sent disconnect, releasing endpoint")
            endViewer()

        default:
            lcDebug("❓ HostSession: Received unknown packet type: \(packet.type)")
        }
    }
    // swiftlint:enable cyclomatic_complexity function_body_length

    // MARK: - Host-initiated retarget (menu-bar share picker)

    /// Switch the live capture to a new target chosen on the host side, without
    /// tearing down the UDP transport. If no client is connected yet, the target
    /// is stored and applied when the next client connects (capture is deferred).
    func retarget(to target: HostCaptureTarget) async {
        guard isRunning else {
            captureTarget = target
            return
        }

        await captureTransitions.run { [weak self] in
            guard let self, self.isRunning, !self.isCapturePaused else { return }
            let hadCapture = self.withCaptureState { () -> Bool in
                let had = self.captureActive
                self.captureActive = false
                return had
            }
            if hadCapture {
                self.stopWindowTracking()
                await self.captureManager.stopCapture()
                self.encoder.invalidate()
            }

            self.captureTarget = target
            self.logger.info("🎯 Host retargeted capture to: \(String(describing: target))")
        }

        // Start the new capture now only if a client is actually connected and
        // authenticated; otherwise beginCaptureForClient runs on next connect
        // (it enqueues its own transition, so ordering after the stop holds).
        if hasActiveClient, authState == .authenticated {
            beginCaptureForClient()
        }
    }

    // Auth handshake and remote-control packet handlers (window resize,
    // focus/isolate, quality updates) live in HostSession+ControlHandlers.swift.
}
