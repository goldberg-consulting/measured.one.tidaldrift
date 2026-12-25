import Foundation
import AppKit
import Network
import CryptoKit
import OSLog
import Combine
import CoreMedia
import CoreVideo

protocol ClientSessionDelegate: AnyObject {
    func clientSession(_ session: ClientSession, didDisconnectWithReason reason: String)
    func clientSession(_ session: ClientSession, didUpdateResolution size: CGSize)
    /// Per-app streaming callbacks.
    func clientSession(_ session: ClientSession, didReceiveAppList apps: [RemoteAppInfo])
    func clientSession(_ session: ClientSession, didReceiveStreamResponse response: StreamResponse)
}

// Default implementations for optional delegate methods
extension ClientSessionDelegate {
    func clientSession(_ session: ClientSession, didReceiveAppList apps: [RemoteAppInfo]) {}
    func clientSession(_ session: ClientSession, didReceiveStreamResponse response: StreamResponse) {}
}

class ClientSession: ObservableObject {
    @Published var remoteAccessibilityGranted: Bool?
    @Published var remoteSupportsDrops = false
    @Published var remoteSupportsPaste = false
    @Published var remoteSupportsTargetedDrops = false
    @Published var dropStatus: String?
    private let logger = Logger(subsystem: "com.tidaldrift", category: "ClientSession")

    let transport: UDPTransport
    private let decoder = VideoDecoder()

    /// Serial queue for decode and tile application. The transport delegate
    /// fires on the single UDP receive queue; a synchronous decode of a large
    /// keyframe there stalls datagram intake long enough for the next frames'
    /// fragments to back up and get reaped as incomplete (counted as drops).
    /// Serial so frame and tile ordering is preserved.
    private let decodeQueue = DispatchQueue(label: "com.tidaldrift.localcast.decode", qos: .userInteractive)

    private let mediaInput = ViewerMediaInput()
    private lazy var mediaReorder = MediaReorderBuffer(queue: decodeQueue) { [weak self] packet, gapBefore in
        self?.decodeMedia(packet, gapBefore: gapBefore)
    }
    // Synchronous VideoToolbox submission keeps this epoch stable until
    // the output callback has handed off the current frame.
    private var decodingEpoch: UInt64 = 0
    private let deliveryLock = NSLock()
    private let rendererLock = NSLock()
    private var currentRenderer: MetalRenderer?
    var renderer: MetalRenderer? {
        get { rendererLock.lock(); defer { rendererLock.unlock() }; return currentRenderer }
        set {
            rendererLock.lock()
            let previous = currentRenderer
            currentRenderer = newValue
            rendererLock.unlock()
            previous?.onFramePresented = nil
            previous?.onRenderError = nil
            newValue?.onFramePresented = { [weak self] in self?.picturePresented() }
            newValue?.onRenderError = { [weak self] message in self?.renderFailed(message) }
        }
    }
    private var pictureWatchdog = PictureWatchdog() // guarded by mediaClockLock
    private var receivedCodec = "—"
    private var decodedCount = 0
    private var presentedCount = 0
    private var lastDecoderRefresh = Date.distantPast
    private var canvas = ViewerCanvas() // decode queue
    private var decodingSequence: UInt32 = 0 // stable during synchronous decode
    private var lastDecodedSequence: UInt32? // mediaClockLock
    private var timings = ViewerTimings()
    private var refinementCount = 0
    private var decodeOverloads = 0
    @Published private(set) var pictureIssue: String?
    @Published private(set) var canRetryPicture = false
    @Published private(set) var authenticated = false
    var canControl: Bool { authenticated && isConnected && remoteAccessibilityGranted != false }
    var onAuthenticationFailed: (() -> Void)?
    var onAuthenticated: (() -> Void)?
    /// Supplies the viewer's current backing-pixel screen geometry and decode
    /// capabilities to send after authentication and on display moves.
    var displayProfileProvider: (() -> ViewerDisplayProfile?)?
    private var rejectedHostNonces: [Data] = []
    private let pairingQueue = DispatchQueue(label: "com.tidaldrift.localcast.pairing", qos: .userInitiated)

    weak var delegate: ClientSessionDelegate?

    private var latestResolution: CGSize?
    private var remoteResolution: CGSize? {
        get { mediaClockLock.lock(); defer { mediaClockLock.unlock() }; return latestResolution }
        set { mediaClockLock.lock(); latestResolution = newValue; mediaClockLock.unlock() }
    }

    @Published var stats: LocalCastStats?
    @Published var isConnected = false
    @Published var connectionStatus: String = "Connecting..."
    @Published var connectionPhase: ConnectionPhase = .connecting
    @Published private(set) var capturePauseMessage: String?

    /// When true, mouse/keyboard events in the viewer are forwarded to the host
    /// and consumed locally. When false, the viewer is view-only.
    @Published var inputCaptureEnabled: Bool = false

    /// Set by the viewer's SwiftUI layer when an overlay panel (quality controls)
    /// is open. Event monitors pass through events to SwiftUI instead of
    /// forwarding them to the remote host.
    @Published var isOverlayActive: Bool = false

    /// Human-readable name of the current streaming target. Always "Full Display"
    /// in the full-desktop-only path; retained so the viewer can keep a single
    /// title surface if per-app streaming returns.
    @Published var streamingTargetName: String = "Full Display"

    /// Currently isolated remote app PID (nil when all host apps are visible).
    @Published var isolatedAppPID: Int32?

    let device: DiscoveredDevice
    private var hostEndpoint: NWEndpoint?
    // Retain only for the user's explicit close. No automatic sends use it.
    private var pausedHostEndpoint: NWEndpoint?
    private var connectionCandidates: [String] = []
    private var connectionCandidateIndex = 0
    private var candidateRefreshTask: Task<Void, Never>?
    private var candidateRefreshState = CandidateRefreshState()
    private var heartbeatTimer: Timer?
    private var lastHeartbeatSent: Date?
    private var lastRTTms: Double = 0
    private var frameCount: Int = 0
    private var tileUpdateCount: Int = 0
    private var receivedMediaBytes: Int = 0
    private var lostFrameCount: Int = 0
    private var lastStatsUpdate: Date = Date()
    private var connectionStartTime: Date?
    private var diagnosticTimer: Timer?
    private var heartbeatsSent: Int = 0
    private var heartbeatsReceived: Int = 0

    /// Two-stage desync watchdog. Once video is live the diagnostic timer
    /// self-invalidates, so a host that goes away (crash, restart, network
    /// loss) would otherwise leave the viewer frozen with no recovery. The
    /// watchdog rides the existing 1s heartbeat tick (see sendHeartbeat) and
    /// only arms after the stream has been live at least once (hasBeenConnected).
    ///
    /// It fires only on TOTAL silence: both heartbeat pongs and media must be
    /// stale. A static or low-motion screen sends no new frames for long
    /// stretches but keeps answering heartbeats, so it is never treated as a
    /// stall. Stage 1 (non-destructive): surfaces "Reconnecting..." and nudges
    /// a keyframe while keeping the session key, so an ordinary blip recovers
    /// with no outage. Stage 2 (destructive): only a longer total silence on a
    /// keyed session clears the key and re-drives the auth handshake, for the
    /// true host-restart case.
    private var hasBeenConnected = false
    private var reauthInProgress = false
    private var lastReauthAttempt: Date = .distantPast
    private var reauthCycles = 0
    private var recoveryAbandoned = false

    /// Liveness clock for the watchdog. Written on the UDP receive and decode
    /// queues, read by the watchdog on the heartbeat timer thread, so both are
    /// guarded by mediaClockLock: the destructive stage-2 decision depends on
    /// these timestamps and must never see a torn or stale read.
    private let mediaClockLock = NSLock()
    private var lastHeartbeatResponse: Date?
    private var lastMediaReceivedAt: Date?

    /// No pong AND no media (video/tiles) for this long surfaces the
    /// non-destructive stage 1. Heartbeats tick every 1s, so this is a small
    /// margin over a single dropped datagram.
    private static let stage1StallThreshold: TimeInterval = 3.0

    /// Continued silence past this escalates to the destructive stage-2 re-auth
    /// (keyed sessions only).
    private static let stage2StallThreshold: TimeInterval = 6.0

    private var pictureRefresh = ViewerPictureRefresh() // guarded by mediaClockLock

    /// Floor between authRequest re-drives so a persistent stall cannot storm
    /// the host.
    private static let reauthMinInterval: TimeInterval = 3.0

    /// Give up (surface .disconnected) after this many re-auth cycles rather
    /// than looping "Reconnecting..." forever against a dead host.
    private static let maxReauthCycles = 10

    // App list surface for the viewer's app picker. The auth-handshake race
    // that previously produced misleading "firewall blocked / auth required"
    // state is gated by the timeout heuristics below.
    @Published var remoteApps: [RemoteAppInfo] = []
    @Published var isLoadingApps = false
    @Published var appListLoadFailed: Bool = false
    @Published var appListAuthRequiredHint: Bool = false
    @Published var appListResponseReceived: Bool = false
    private var appListTimeoutWorkItem: DispatchWorkItem?
    private var pendingAppListRequest = false

    // MARK: - Auth

    /// Password for authentication. Nil = no auth required.
    private var password: String?

    /// Our 32-byte nonce used during the auth handshake.
    private var clientNonce: Data?

    /// True once the host's authChallenge for the current nonce arrived; stops
    /// the authRequest retransmit chain.
    private var authChallengeReceived = false
    private var proofSentAt: Date?

    /// True once authSuccess has been processed for the current handshake, so
    /// the host's duplicate authSuccess resends do not restart the post-auth
    /// flow.
    private var postAuthFlowStarted = false

    /// Whether we're currently waiting for auth to complete.
    @Published var isAuthenticating = false

    /// Auth error message, if any.
    @Published var authError: String?

    // MARK: - Clipboard sync

    @MainActor
    func receiveDrop(from pasteboard: NSPasteboard, at point: ClipboardDropPoint? = nil) -> Bool {
        let hasFiles = pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        if hasFiles && (!remoteSupportsTargetedDrops || point == nil) {
            dropStatus = "Update both Macs to drop files at their remote destination."
            return false
        }
        guard canControl, remoteSupportsDrops,
              clipboardEngine?.receiveDrop(from: pasteboard, at: point) == true else {
            let alert = NSAlert()
            alert.messageText = "LocalCast could not accept this drop"
            alert.informativeText = "Both Macs need a version supporting LocalCast drops. Connect with a password and enable clipboard sync on both Macs. Drop regular files, text or images within the clipboard transfer limit; folders are not supported."
            alert.runModal()
            return false
        }
        if !hasFiles { dropStatus = "Clipboard content offered — press Paste after it reaches the host." }
        return true
    }

    /// The viewer consumes Cmd-V and asks the host to paste only after the
    /// content arrives. Sending an independent key event races clipboard sync.
    @MainActor
    func sendPaste(modifiers: UInt64) {
        guard canControl, inputCaptureEnabled else { return }
        guard Self.clipboardTransportReady(
            requiresAuthentication: !(password?.isEmpty ?? true),
            hasSessionKey: transport.sessionKey != nil,
            isAuthenticating: isAuthenticating, isRecovering: reauthInProgress
        ) else {
            dropStatus = "Paste is unavailable while LocalCast reconnects."
            return
        }
        guard let board = NSPasteboard.general as NSPasteboard? else {
            dropStatus = "The Mac clipboard is unavailable."
            return
        }
        if Self.shouldPasteExistingRemoteClipboard(
            remoteCopyChangeCount: remoteCopyChangeCount,
            currentChangeCount: board.changeCount,
            clipboardFromPeer: clipboardEngine?.isCurrentClipboardFromPeer == true
        ) {
            // Cmd-C/X was forwarded to the host, but its copy may not have
            // reached our polling clipboard channel yet. Preserve that copy.
            sendInput(.keyDown(keyCode: 9, modifiers: modifiers))
            sendInput(.keyUp(keyCode: 9, modifiers: modifiers))
            return
        }
        remoteCopyChangeCount = nil
        guard remoteSupportsPaste else {
            dropStatus = "Update the host to support synchronized Paste in LocalCast."
            return
        }
        guard remoteAccessibilityGranted != false else {
            dropStatus = "Enable Accessibility for TidalDrift on the host to paste."
            return
        }
        guard clipboardEngine?.sendPaste(modifiers: modifiers) == true else {
            dropStatus = "Paste was not sent. Enable Clipboard Sync and copy supported text, an image, or regular files; files and large copies require a password."
            return
        }
    }

    static func shouldPasteExistingRemoteClipboard(remoteCopyChangeCount: Int?, currentChangeCount: Int,
                                                   clipboardFromPeer: Bool) -> Bool {
        (remoteCopyChangeCount != nil && remoteCopyChangeCount == currentChangeCount) || clipboardFromPeer
    }

    /// Password sessions never downgrade clipboard packets to plaintext while
    /// recovery replaces their key. View-only connections have no clipboard.
    static func clipboardTransportReady(requiresAuthentication: Bool, hasSessionKey: Bool,
                                        isAuthenticating: Bool, isRecovering: Bool) -> Bool {
        requiresAuthentication && hasSessionKey && !isAuthenticating && !isRecovering
    }

    @MainActor
    func handleClipboardActionResult(_ result: ClipboardActionResult) {
        clipboardEngine?.handleActionResult(result)
    }

    @MainActor
    func noteRemoteCopy() {
        guard isConnected, Self.clipboardTransportReady(
            requiresAuthentication: !(password?.isEmpty ?? true),
            hasSessionKey: transport.sessionKey != nil,
            isAuthenticating: isAuthenticating, isRecovering: reauthInProgress
        ) else { return }
        remoteCopyChangeCount = (NSPasteboard.general as NSPasteboard?)?.changeCount
    }

    /// Created and driven on the main actor once the session is post-auth.
    private var clipboardEngine: ClipboardSyncEngine?
    private var remoteCopyChangeCount: Int?
    private let clipboardBulk = ClipboardBulkClient()
    /// The host resolves this address for the UDP session; the bulk channel
    /// connects to the same address on the clipboard port.
    private var resolvedHostAddress: String?
    /// Outbound bulk content awaiting the host's clipboardFetchRequest.
    /// Written on the main actor, read on the transport queue.
    private let clipboardOutboundLock = NSLock()
    private var clipboardOutbound: ClipboardSyncEngine.OutboundBulk?
    /// Dedup for the triple-sent fetch request. Time-windowed, not a permanent
    /// set: file tokens are multi-use (a promise can be pasted again after a
    /// failed or repeated paste), so only copies arriving close together may
    /// collapse.
    private var recentFetchTokens: [(token: Data, at: Date)] = []

    private let eligibleAddresses: ([String]) -> [String]

    init(device: DiscoveredDevice, transport: UDPTransport = UDPTransport(),
         eligibleAddresses: @escaping ([String]) -> [String] = LocalLink.candidates) {
        self.eligibleAddresses = eligibleAddresses
        self.device = device
        self.transport = transport
        transport.delegate = self
        decoder.delegate = self
        decoder.onError = { [weak self] message in
            if let self, self.collectNetworkDetails {
                self.mediaClockLock.lock()
                self.decodeFailures += 1
                self.mediaClockLock.unlock()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.logger.debug("Video recovery: \(message)")
                guard self.hostEndpoint != nil, !self.isAuthenticating, !self.canRetryPicture,
                      Date().timeIntervalSince(self.lastDecoderRefresh) >= 1 else { return }
                self.lastDecoderRefresh = Date()
                self.pictureIssue = "Refreshing the picture…"
                self.requestKeyFrame()
            }
        }
    }

    @MainActor
    func connect(password: String? = nil) async throws {
        candidateRefreshTask?.cancel()
        candidateRefreshTask = nil
        candidateRefreshState.invalidate()
        let generation = candidateRefreshState.generation
        renderer?.setPaused(false, reason: .disconnected)
        self.password = password
        connectionStartTime = Date()

        logger.info("Connecting to LocalCast host '\(self.device.name)'...")
        connectionPhase = .resolving
        connectionStatus = "Resolving \(device.name)..."

        // UDP readiness does not prove reachability. Try candidates through the
        // actual stream handshake, without requiring Screen Sharing to be on.
        let initialCandidates = await ConnectionResolver.shared.connectionCandidates(for: device)
        try Task.checkCancellation()
        guard candidateRefreshState.generation == generation else { throw CancellationError() }
        connectionCandidates = eligibleAddresses(initialCandidates)
        if !initialCandidates.isEmpty && connectionCandidates.isEmpty {
            throw LocalCastError.connectionFailed("No eligible Metal address. Check Wi-Fi or Ethernet and the network scope in Security settings.")
        }
        guard let resolvedAddress = connectionCandidates.first else {
            throw ConnectionResolver.ResolutionError.invalidDevice
        }
        connectionCandidateIndex = 0

        connectionPhase = .connecting
        connectionStatus = "Connecting to \(device.name)..."

        // Store the host endpoint with resolved address (port from config so it can be changed if blocked)
        let port = NWEndpoint.Port(rawValue: LocalCastConfiguration.hostPort)!
        hostEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(resolvedAddress), port: port)
        resolvedHostAddress = resolvedAddress
        logger.info("LocalCast: Host endpoint set to \(resolvedAddress):\(LocalCastConfiguration.hostPort)")

        // NOTE: We do NOT start a listener on the client side.
        // Video frames arrive on the OUTGOING connection we create when sending
        // heartbeats. Starting an unnecessary listener could trigger macOS firewall
        // prompts on the client machine and adds complexity.

        if let password = password, !password.isEmpty {
            // Auth required — start the handshake instead of heartbeat
            isAuthenticating = true
            connectionPhase = .authenticating
            connectionStatus = "Authenticating..."
            sendAuthRequest()
        } else {
            // Keyless viewing can receive pictures, never control the host.
            mediaInput.reset(.viewOnly, endpoint: hostEndpoint)
            startPostAuthFlow()
        }

        // Start diagnostic timer to detect connection issues
        DispatchQueue.main.async { [weak self] in
            guard let self, self.candidateRefreshState.generation == generation else { return }
            self.startDiagnosticTimer()
        }
    }

    /// Begin the normal post-auth flow: heartbeat + keyframe requests.
    ///
    /// With the auth gate properly enforced on the host side, three staggered
    /// keyframe requests ([0, 0.5, 1.5]s) are enough to survive the usual
    /// couple of dropped UDP fragments on a LAN. The previous schedule of
    /// six requests over five seconds was actively harmful on slow links —
    /// large keyframes (300KB+) fragment into ~250 UDP packets, and bursting
    /// the host with "give me another keyframe" every 500ms can saturate
    /// the uplink right when the first keyframe is in flight.
    private func startPostAuthFlow() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.hostEndpoint != nil else { return }
            self.startHeartbeat()
            if self.authenticated { self.startClipboardSync() }
        }

        for delay in [0.0, 0.5, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, !self.isConnected else { return }
                self.requestKeyFrame()
            }
        }
    }

    @MainActor
    private func startDiagnosticTimer() {
        diagnosticTimer?.invalidate()
        diagnosticTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard let startTime = self.connectionStartTime else { return }
            let elapsed = Date().timeIntervalSince(startTime)
            if elapsed >= 2, elapsed < Self.maxDiagnosticDuration {
                self.tryNextNetworkAddress()
                self.refreshNetworkCandidatesIfNeeded(elapsed: elapsed)
            }

            switch Self.diagnosticAction(
                elapsed: elapsed,
                isConnected: self.isConnected,
                hasHeartbeat: self.heartbeatsReceived > 0,
                hasAuthError: self.authError != nil
            ) {
            case .stop:
                self.diagnosticTimer?.invalidate()
                self.diagnosticTimer = nil
                self.candidateRefreshTask?.cancel()
                self.candidateRefreshTask = nil
                self.candidateRefreshState.invalidate()
            case .wait:
                break
            case .retryConnection(let phase):
                self.connectionPhase = phase
                self.connectionStatus = phase.rawValue
                self.logger.info("No heartbeat responses after \(Int(elapsed))s; retrying wake and authentication")
                // A sleeping host can outlast the status grace period. Keep
                // sending wake requests and the same auth nonce until the
                // full connection deadline so its resumed listener can reply.
                WakeOnLANService.shared.knock(device: self.device)
                self.retryAuthHandshakeIfStalled()
            case .requestVideo:
                guard self.pictureIssue == nil, self.renderer?.isPresentationPaused != true else { return }
                self.connectionPhase = .videoTimeout
                self.connectionStatus = ConnectionPhase.videoTimeout.rawValue
                self.logger.warning("Heartbeats OK but no video after \(Int(elapsed))s")
                self.requestKeyFrame()
            }
        }
    }

    /// Move only while the handshake has had no answer. Never abandon an
    /// authenticated session or misinterpret a password failure as a route failure.
    private func tryNextNetworkAddress() {
        guard connectionCandidates.count > 1, isAwaitingInitialHostResponse else { return }
        connectionCandidateIndex = (connectionCandidateIndex + 1) % connectionCandidates.count
        let address = connectionCandidates[connectionCandidateIndex]
        transport.stopListening()
        hostEndpoint = .hostPort(host: .init(address), port: .init(rawValue: LocalCastConfiguration.hostPort)!)
        resolvedHostAddress = address
        if !isAuthenticating { resetMediaPipeline(access: .viewOnly) }
        if isAuthenticating {
            sendAuthRequest()
        } else {
            requestKeyFrame()
        }
    }

    private var isAwaitingInitialHostResponse: Bool {
        heartbeatsReceived == 0 && !authChallengeReceived && transport.sessionKey == nil
            && !isConnected && authError == nil
    }

    /// A sleeping Mac may renew DHCP after the first half-second DNS lookup.
    /// Refresh within the existing handshake deadline, then try newly learned
    /// addresses before cycling through the stale adapters again.
    private func refreshNetworkCandidatesIfNeeded(elapsed: TimeInterval) {
        guard candidateRefreshTask == nil,
              let generation = candidateRefreshState.beginRefresh(
                elapsed: elapsed, hasHostResponse: !isAwaitingInitialHostResponse
              ) else { return }
        let target = device
        candidateRefreshTask = Task { @MainActor [weak self] in
            let refreshed = await ConnectionResolver.shared.connectionCandidates(for: target, timeout: 0.5)
            guard let self, self.candidateRefreshState.generation == generation else { return }
            self.candidateRefreshTask = nil
            guard !Task.isCancelled, let start = self.connectionStartTime,
                  self.candidateRefreshState.acceptsResult(
                    generation: generation,
                    elapsed: Date().timeIntervalSince(start),
                    hasHostResponse: !self.isAwaitingInitialHostResponse
                  ) else { return }
            let candidates = Self.mergingConnectionCandidates(
                existing: self.connectionCandidates, refreshed: self.eligibleAddresses(refreshed),
                currentAddress: self.resolvedHostAddress
            )
            guard candidates != self.connectionCandidates else { return }
            self.connectionCandidates = candidates
            self.connectionCandidateIndex = 0
            self.tryNextNetworkAddress()
        }
    }

    // MARK: - Auth Handshake (Client Side)

    /// Step 1: generate clientNonce and send authRequest, with retransmits.
    /// authRequest is a single UDP datagram; without retries one lost packet
    /// left the client stuck in "Authenticating..." until the diagnostic timer
    /// misdiagnosed it as a firewall problem. The same nonce is reused across
    /// retries so a late first challenge still matches the stored nonce.
    private func sendAuthRequest() {
        guard let endpoint = hostEndpoint else { return }

        let nonce = SessionCrypto.generateNonce()
        self.clientNonce = nonce
        authChallengeReceived = false
        proofSentAt = nil
        postAuthFlowStarted = false
        transmitAuthRequest(nonce: nonce, to: endpoint, attempt: 1)
    }

    private func transmitAuthRequest(nonce: Data, to endpoint: NWEndpoint, attempt: Int) {
        let version = SessionCrypto.PairingVersion.current
        let packet = LocalCastPacket(
            type: .authRequest,
            sequenceNumber: 0,
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: SessionCrypto.authRequestPayload(nonce: nonce, version: version)
        )
        transport.send(packet: packet, to: endpoint)
        logger.info("🔐 Sent authRequest (attempt \(attempt), pairing v\(version.rawValue))")

        guard attempt < 4 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self,
                  self.isAuthenticating,
                  !self.authChallengeReceived,
                  self.clientNonce == nonce else { return }
            self.transmitAuthRequest(nonce: nonce, to: endpoint, attempt: attempt + 1)
        }
    }

    /// Restart the authRequest retransmit chain for a handshake that has had no
    /// answer, reusing the existing nonce so a late challenge still matches.
    /// Driven by the diagnostic timer while the host is presumed to be waking;
    /// each call sends a fresh 4-shot chain and the chain self-terminates the
    /// moment a challenge arrives.
    private func retryAuthHandshakeIfStalled() {
        guard isAuthenticating else { return }
        if let proofSentAt, transport.sessionKey != nil {
            // An encrypted pong proves the host installed our key even if
            // every authSuccess was lost. Retire the pending key on timeout.
            if Date().timeIntervalSince(proofSentAt) < 12 {
                sendHeartbeat()
            } else {
                transport.sessionKey = nil
                sendAuthRequest()
            }
            return
        }
        guard !authChallengeReceived,
              let nonce = clientNonce,
              let endpoint = hostEndpoint else { return }
        transmitAuthRequest(nonce: nonce, to: endpoint, attempt: 1)
    }

    @MainActor
    func retryAuthentication(password: String) {
        guard hostEndpoint != nil, authError != nil, !password.isEmpty else { return }
        self.password = password
        authError = nil
        isAuthenticating = true
        connectionPhase = .authenticating
        connectionStatus = connectionPhase.rawValue
        connectionStartTime = Date()
        clearRecoveryState()
        sendAuthRequest()
        startDiagnosticTimer()
    }

    private func authenticationFailed(_ message: String) {
        guard hostEndpoint != nil, authError == nil, !authenticated else { return }
        heartbeatTimer?.invalidate()
        diagnosticTimer?.invalidate()
        stopClipboardSync()
        resetMediaPipeline(access: .stopped)
        transport.sessionKey = nil
        isConnected = false
        isAuthenticating = false
        clientNonce = nil
        authError = message
        connectionPhase = .authFailed
        connectionStatus = message
        onAuthenticationFailed?()
    }

    /// Accept a single v2 challenge per attempt. Password stretching is never
    /// performed on the main thread or the UDP receive queue.
    private func handleAuthChallenge(payload: Data) {
        guard isAuthenticating, !authChallengeReceived, payload.count == 32 + 1 + 12 + 32 + 16,
              let password, let nonce = clientNonce, let endpoint = hostEndpoint else { return }
        let hostNonce = Data(payload.prefix(32))
        guard !rejectedHostNonces.contains(hostNonce) else { return }
        authChallengeReceived = true
        pairingQueue.async { [weak self] in
            let key = SessionCrypto.derivePairingKey(password: password, clientNonce: nonce,
                                                    hostNonce: hostNonce, version: .current)
            let result = SessionCrypto.decrypt(Data(payload.dropFirst(32)), using: key)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isAuthenticating, self.clientNonce == nonce,
                      self.hostEndpoint == endpoint, !self.postAuthFlowStarted else { return }
                guard let result, result.count == 32 else {
                    self.rejectedHostNonces = Array((self.rejectedHostNonces + [hostNonce]).suffix(8))
                    self.authenticationFailed("The host password was rejected. Try again.")
                    return
                }
                self.completeChallenge(sessionKeyData: result)
            }
        }
    }

    private func completeChallenge(sessionKeyData: Data) {
        let sessionKey = SessionCrypto.importKey(sessionKeyData)

        // Send proof: encrypt "AUTH-OK" with the session key
        guard let proof = SessionCrypto.encrypt(Data("AUTH-OK".utf8), using: sessionKey) else {
            logger.error("🔐 Failed to create auth proof")
            return
        }

        guard let endpoint = hostEndpoint else { return }
        let packet = LocalCastPacket(
            type: .authComplete,
            sequenceNumber: 0,
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: proof
        )
        transport.sessionKey = sessionKey
        proofSentAt = Date()
        transport.send(packet: packet, to: endpoint, forcePlaintext: true)
        logger.info("🔐 Sent authComplete proof")

        // UDP gives no delivery guarantee and there is no auth retransmit layer.
        // If the single authComplete datagram is lost the handshake deadlocks:
        // the host never installs the key, so it drops every encrypted packet
        // we send and we drop its plaintext replies. Retransmit the proof in
        // plaintext a few times; a host that already received it has the key
        // installed and silently drops the duplicates.
        retryAuthComplete(packet: packet, to: endpoint, attempt: 1)
    }

    /// Retransmit authComplete until authSuccess arrives, up to 3 attempts.
    private func retryAuthComplete(packet: LocalCastPacket, to endpoint: NWEndpoint, attempt: Int) {
        guard attempt <= 3, let nonce = clientNonce else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.isAuthenticating, self.clientNonce == nonce, self.hostEndpoint == endpoint else { return }
            self.transport.send(packet: packet, to: endpoint, forcePlaintext: true)
            self.logger.info("🔐 Retransmitted authComplete (attempt \(attempt + 1))")
            self.retryAuthComplete(packet: packet, to: endpoint, attempt: attempt + 1)
        }
    }

    /// Step 3: handle authSuccess from host — encryption is already active; finish the flow.
    private func handleAuthSuccess() {
        guard transport.sessionKey != nil else {
            logger.warning("🔐 authSuccess received but no session key installed")
            return
        }

        // The host resends authSuccess a couple of times (it is a single UDP
        // datagram); only the first one should drive the post-auth flow.
        guard isAuthenticating, !postAuthFlowStarted, hostEndpoint != nil else { return }
        postAuthFlowStarted = true
        authenticated = true
        proofSentAt = nil
        recordHeartbeatResponse(Date())
        if !hasBeenConnected { inputCaptureEnabled = true }
        mediaInput.reset(.authenticated, endpoint: hostEndpoint)
        isAuthenticating = false
        authError = nil
        clientNonce = nil
        clearRecoveryState()
        connectionPhase = .waitingForVideo
        connectionStatus = connectionPhase.rawValue
        sendMediaFeedback()
        sendCurrentDisplayProfile()
        onAuthenticated?()

        // Start the normal post-auth flow
        startPostAuthFlow()

        if pendingAppListRequest {
            pendingAppListRequest = false
            requestAppList()
        }
    }

    deinit {
        heartbeatTimer?.invalidate()
        diagnosticTimer?.invalidate()
        candidateRefreshTask?.cancel()
        transport.stopListening()
        decoder.invalidate()
    }

    func disconnect() {
        candidateRefreshTask?.cancel()
        candidateRefreshTask = nil
        candidateRefreshState.invalidate()
        connectionStartTime = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        diagnosticTimer?.invalidate()
        diagnosticTimer = nil
        // Tearing down: no recovery cycle should be left pending.
        clearRecoveryState()

        stopClipboardSync()
        isolatedAppPID = nil

        // Tell the host we are leaving so it can re-arm auth immediately
        // instead of waiting out the idle timeout. Encrypted under the
        // session key when one is active, so it cannot be forged.
        if let endpoint = hostEndpoint ?? pausedHostEndpoint {
            let bye = LocalCastPacket(
                type: .disconnect,
                sequenceNumber: 0,
                timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
                payload: Data()
            )
            transport.send(packet: bye, to: endpoint)
        }

        transport.stopListening()
        pausedHostEndpoint = nil
        hostEndpoint = nil
        transport.sessionKey = nil
        authenticated = false
        isAuthenticating = false
        inputCaptureEnabled = false
        clientNonce = nil
        password = nil
        onAuthenticated = nil
        onAuthenticationFailed = nil
        displayProfileProvider = nil
        resetMediaPipeline(access: .stopped)
        // Stop the display link; without this the viewer kept a 60-120 Hz draw
        // loop alive presenting the frozen last frame after disconnect.
        renderer?.setPaused(true, reason: .disconnected)
        isConnected = false
        connectionPhase = .disconnected
        connectionStatus = "Disconnected"
        logger.info("Disconnected from LocalCast host")
    }

    private var inputSendCount = 0

    func sendInput(_ input: InputInjector.RemoteInput) {
        guard let endpoint = hostEndpoint else {
            lcDebug("[INPUT-DIAG] ❌ SEND BLOCKED: no host endpoint set!")
            return
        }

        guard canControl else { return }
        inputSendCount += 1

        let payload = input.serialize()
        let packet = LocalCastPacket(
            type: .inputEvent,
            sequenceNumber: UInt32(inputSendCount),
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: payload
        )

        // Reliability: clicks and keystrokes must not be lost on a lossy UDP
        // link (a dropped click is very noticeable). Send these a few times; the
        // host dedups by sequence number so they fire exactly once. Moves, drags,
        // and scrolls are idempotent and high-rate, so a single send is fine
        // (the next event corrects any loss); tripling scroll tripled packet
        // load during scrolling on the same link the video is fighting for.
        let copies: Int
        switch input {
        case .mouseDown, .mouseUp, .keyDown, .keyUp:
            copies = 3
        default:
            copies = 1
        }
        for _ in 0..<copies {
            transport.send(packet: packet, to: endpoint)
        }
    }

    /// Ask the host to resize the streamed window to match the viewer dimensions.
    func sendWindowResize(width: Double, height: Double) {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint else { return }

        var data = Data()
        var w = width.bitPattern.bigEndian
        var h = height.bitPattern.bigEndian
        withUnsafeBytes(of: &w) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &h) { data.append(contentsOf: $0) }

        let packet = LocalCastPacket(
            type: .windowResize,
            sequenceNumber: 0,
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: data
        )
        transport.send(packet: packet, to: endpoint)
        logger.info("📐 Sent window resize request: \(width)x\(height)")
    }

    func requestKeyFrame() {
        guard let endpoint = hostEndpoint else { return }
        let packet = LocalCastPacket(
            type: .keyframeRequest,
            sequenceNumber: 0,
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: Data()
        )
        transport.send(packet: packet, to: endpoint)
        logger.info("Requested keyframe from host")
    }

    /// Loss-triggered recovery. When reassembly abandons an incomplete frame,
    /// ask the host for a keyframe so the picture heals in ~1 RTT instead of
    /// waiting for the scheduled IDR. Rate-limited so a burst of losses can't
    /// storm the host (which would worsen the congestion that caused them).
    private let lossRecoveryEnabled = UserDefaults.standard.object(forKey: "localCastLossRecovery") as? Bool ?? true
    private var lastLossKeyframeRequest = Date.distantPast
    private static let lossKeyframeMinInterval: TimeInterval = 0.3

    func udpTransportDidLoseFrames(_ transport: UDPTransport) {
        noteLostFrame()
        DispatchQueue.main.async { [weak self] in self?.repairLoss() }
    }

    private func repairLoss() {
        guard lossRecoveryEnabled, hostEndpoint != nil, !isAuthenticating, !canRetryPicture else { return }
        let now = Date()
        guard now.timeIntervalSince(lastLossKeyframeRequest) >= Self.lossKeyframeMinInterval else { return }
        lastLossKeyframeRequest = now
        requestKeyFrame()
    }

    // MARK: - Remote App Streaming

    private static let appListTimeoutSeconds: TimeInterval = 8

    /// Request the list of available apps/windows from the host so the viewer
    /// can offer them in its app picker.
    func requestAppList() {
        guard let endpoint = hostEndpoint else {
            lcDebug("❌ ClientSession: Cannot request app list - no host endpoint")
            return
        }
        if isAuthenticating {
            pendingAppListRequest = true
            return
        }

        guard authenticated, transport.sessionKey != nil else {
            appListAuthRequiredHint = true
            appListLoadFailed = true
            isLoadingApps = false
            return
        }
        appListTimeoutWorkItem?.cancel()
        appListLoadFailed = false
        appListAuthRequiredHint = false

        lcDebug("📋 ClientSession: Requesting app list from host...")

        DispatchQueue.main.async { [weak self] in
            self?.isLoadingApps = true
        }

        let packet = LocalCastPacket(
            type: .appListRequest,
            sequenceNumber: 0,
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: Data()
        )
        transport.send(packet: packet, to: endpoint)

        let work = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.isLoadingApps {
                    self.isLoadingApps = false
                    let hasPassword = !(self.password?.isEmpty ?? true)
                    let localCastAdvertised = self.device.supportsLocalCast
                    let likelyAuthRequired =
                        (self.device.localCastAuthRequired == true) ||
                        (localCastAdvertised && !hasPassword && self.heartbeatsReceived == 0)
                    self.appListAuthRequiredHint = likelyAuthRequired
                    self.appListLoadFailed = !likelyAuthRequired
                    if likelyAuthRequired {
                        self.logger.warning("App list request timed out — host likely requires LocalCast password")
                    } else {
                        self.logger.warning("App list request timed out — host may not have LocalCast on or port \(LocalCastConfiguration.hostPort) may be blocked")
                    }
                }
            }
        }
        appListTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.appListTimeoutSeconds, execute: work)
    }

    /// Request to stream a specific window. Dormant.
    func requestStreamWindow(windowID: UInt32, windowTitle: String) {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint else { return }
        lcDebug("🎬 ClientSession: Requesting window stream: '\(windowTitle)' (ID: \(windowID))")
        streamingTargetName = windowTitle
        let request = StreamRequest(type: .window, processID: nil, windowID: windowID, appName: windowTitle)
        sendStreamRequest(request, to: endpoint)
    }

    /// Request to stream a specific app. Dormant.
    func requestStreamApp(processID: Int32, appName: String) {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint else { return }
        lcDebug("🎬 ClientSession: Requesting app stream: '\(appName)' (PID: \(processID))")
        streamingTargetName = appName
        let request = StreamRequest(type: .app, processID: processID, windowID: nil, appName: appName)
        sendStreamRequest(request, to: endpoint)
    }

    /// Request to stream the full display explicitly. Redundant on the
    /// full-desktop-only path (host already captures full display by default),
    /// kept for symmetry with per-app request methods.
    func requestStreamFullDisplay() {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint else { return }
        lcDebug("🎬 ClientSession: Requesting full display stream")
        streamingTargetName = "Full Display"
        let request = StreamRequest(type: .fullDisplay, processID: nil, windowID: nil, appName: "Full Display")
        sendStreamRequest(request, to: endpoint)
    }

    /// Ask the host to bring a specific app to the foreground. Dormant.
    func requestFocusApp(processID: pid_t, appName: String) {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint else { return }
        struct FocusRequest: Encodable {
            let processID: pid_t
            let appName: String?
        }
        do {
            let payload = try JSONEncoder().encode(FocusRequest(processID: processID, appName: appName))
            let packet = LocalCastPacket(
                type: .focusAppRequest,
                sequenceNumber: 0,
                timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
                payload: payload
            )
            transport.send(packet: packet, to: endpoint)
        } catch {
            lcDebug("❌ ClientSession: Failed to encode focus request: \(error)")
        }
    }

    /// Ask the host to hide all apps except one.
    func requestIsolateApp(processID: pid_t, appName: String) {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint else { return }
        struct IsolateRequest: Encodable {
            let processID: pid_t
            let appName: String?
        }
        do {
            let payload = try JSONEncoder().encode(IsolateRequest(processID: processID, appName: appName))
            let packet = LocalCastPacket(
                type: .isolateAppRequest,
                sequenceNumber: 0,
                timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
                payload: payload
            )
            transport.send(packet: packet, to: endpoint)
            isolatedAppPID = processID
        } catch {
            lcDebug("❌ ClientSession: Failed to encode isolate request: \(error)")
        }
    }

    /// Ask the host to unhide apps hidden by a previous isolate request.
    func requestRestoreApps() {
        isolatedAppPID = nil
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint else { return }
        let packet = LocalCastPacket(
            type: .restoreAppsRequest,
            sequenceNumber: 0,
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: Data()
        )
        transport.send(packet: packet, to: endpoint)
    }

    private func sendStreamRequest(_ request: StreamRequest, to endpoint: NWEndpoint) {
        do {
            let payload = try JSONEncoder().encode(request)
            let packet = LocalCastPacket(
                type: .streamAppRequest,
                sequenceNumber: 0,
                timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
                payload: payload
            )
            transport.send(packet: packet, to: endpoint)
        } catch {
            lcDebug("❌ ClientSession: Failed to encode stream request: \(error)")
        }
    }

    /// Send streaming quality tuning to the host so it can adjust encoder/capture.
    func sendQualityUpdate(_ tuning: StreamingTuning) {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint else { return }
        do {
            let payload = try JSONEncoder().encode(tuning.toPayload())
            let packet = LocalCastPacket(
                type: .qualityUpdate,
                sequenceNumber: 0,
                timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
                payload: payload
            )
            transport.send(packet: packet, to: endpoint)
        } catch {
            lcDebug("❌ ClientSession: Failed to encode quality update: \(error)")
        }
    }


    // MARK: - Clipboard sync

    @MainActor
    private func startClipboardSync() {
        guard authenticated, transport.sessionKey != nil, !isAuthenticating, !reauthInProgress else { return }
        // A loopback session (viewing this same Mac) would have both roles
        // watching one pasteboard.
        if let host = resolvedHostAddress,
           host == "127.0.0.1" || host == "::1" || host == NetworkUtils.getLocalIPAddress() {
            return
        }

        guard let engine = clipboardEngine ?? ClipboardSyncEngine() else { return }
        clipboardEngine = engine
        engine.actionStatusChanged = { [weak self] message in
            self?.dropStatus = message
        }

        engine.sendUpdate = { [weak self] payload in
            self?.sendClipboardUpdate(payload)
        }
        engine.publishOutbound = { [weak self] outbound in
            guard let self else { return }
            self.clipboardOutboundLock.lock()
            self.clipboardOutbound = outbound
            self.clipboardOutboundLock.unlock()
        }
        engine.cancelOutbound = { [weak self] in
            guard let self else { return }
            self.clipboardOutboundLock.lock()
            self.clipboardOutbound = nil
            self.clipboardOutboundLock.unlock()
            self.clipboardBulk.cancelActive()
        }
        engine.fetchEager = { [weak self] offer, kind, completion in
            guard let self, let host = self.resolvedHostAddress else {
                completion(.failure(ClipboardBulkError.cancelled))
                return
            }
            let key = self.transport.sessionKey.map(SessionCrypto.deriveClipboardKey)
            Task {
                do {
                    let received = try await self.clipboardBulk.fetch(
                        offer: offer, expectedKind: kind, host: host, key: key, cacheDir: nil
                    )
                    completion(.success(received))
                } catch {
                    completion(.failure(error))
                }
            }
        }
        engine.fetchFilesForPaste = { [weak self] offer, completion in
            guard let self, let host = self.resolvedHostAddress else {
                completion(.failure(ClipboardBulkError.cancelled))
                return
            }
            let key = self.transport.sessionKey.map(SessionCrypto.deriveClipboardKey)
            Task {
                do {
                    let received = try await self.clipboardBulk.fetch(
                        offer: offer, expectedKind: .files, host: host, key: key,
                        cacheDir: Self.clipboardCacheDirectory()
                    )
                    guard case .files(let urls) = received else {
                        completion(.failure(ClipboardBulkError.manifestMismatch))
                        return
                    }
                    completion(.success(urls))
                } catch {
                    completion(.failure(error))
                }
            }
        }
        engine.isBulkSyncAllowed = { [weak self] in
            self?.transport.sessionKey != nil
        }
        engine.start()
    }

    private func stopClipboardSync() {
        // Recovery clears the transport key immediately after this call. An
        // asynchronous stop leaves the retry task able to send in that gap.
        if Thread.isMainThread {
            MainActor.assumeIsolated { stopClipboardSyncOnMain() }
        } else {
            DispatchQueue.main.sync { self.stopClipboardSyncOnMain() }
        }
    }

    @MainActor
    private func stopClipboardSyncOnMain() {
        clipboardEngine?.stop()
        remoteCopyChangeCount = nil
        clipboardBulk.cancelActive()
        clipboardOutboundLock.lock()
        clipboardOutbound = nil
        recentFetchTokens.removeAll()
        clipboardOutboundLock.unlock()
    }

    @MainActor
    private func sendClipboardUpdate(_ payload: ClipboardUpdatePayload) {
        guard clipboardEngine?.isRunning == true,
              Self.clipboardTransportReady(
                requiresAuthentication: !(password?.isEmpty ?? true),
                hasSessionKey: transport.sessionKey != nil,
                isAuthenticating: isAuthenticating, isRecovering: reauthInProgress
              ),
              let endpoint = hostEndpoint,
              let encoded = try? JSONEncoder().encode(payload) else { return }
        let packet = LocalCastPacket(
            type: .clipboardUpdate,
            sequenceNumber: 0,
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: encoded
        )
        transport.send(packet: packet, to: endpoint)
    }

    /// The host asked for our offered content (its user pasted, or it is
    /// eagerly resolving an image/text offer). Triple-sent, so dedup by token.
    private func handleClipboardFetchRequest(token: Data) {
        guard ClipboardSyncPreferences.isEnabledSnapshot() else { return }

        let now = Date()
        clipboardOutboundLock.lock()
        recentFetchTokens.removeAll { now.timeIntervalSince($0.at) > 2.0 }
        if recentFetchTokens.contains(where: { $0.token == token }) {
            clipboardOutboundLock.unlock()
            return
        }
        recentFetchTokens.append((token, now))
        let outbound = clipboardOutbound
        clipboardOutboundLock.unlock()

        guard let outbound, SessionCrypto.constantTimeEquals(outbound.token, token),
              let host = resolvedHostAddress else { return }
        let key = transport.sessionKey.map(SessionCrypto.deriveClipboardKey)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clipboardBulk.push(
                    content: outbound.content, manifest: outbound.manifest,
                    token: token, host: host, key: key
                )
            } catch {
                lcDebug("📋 ClientSession: clipboard push failed: \(error.localizedDescription)")
            }
        }
    }

    private static func clipboardCacheDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("TidalDriftClipboard", isDirectory: true)
    }

    @MainActor
    private func startHeartbeat() {
        guard hostEndpoint != nil else { return }
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.sendHeartbeat()
        }
        // Dragging the window or tracking an open menu must not look like a lost viewer.
        if let heartbeatTimer { RunLoop.main.add(heartbeatTimer, forMode: .common) }
        // Send first heartbeat immediately
        sendHeartbeat()
    }

    private func recordHeartbeatResponse(_ date: Date) {
        mediaClockLock.lock()
        lastHeartbeatResponse = date
        mediaClockLock.unlock()
    }

    // MARK: - Stats window
    //
    // The counters below are incremented on the decode queue (frames, tiles,
    // bytes) and the transport queue (losses), and read+reset by the 1s stats
    // tick on the main runloop. They share `mediaClockLock` with the liveness
    // timestamps so every stats window is a consistent snapshot; the dropped
    // count feeds the host's pacing and transport-profile controllers, so a
    // torn read could flap the Fast LAN decision.

    /// Count a decoded-video payload; returns the running frame count for logging.
    private func noteVideoFrame(bytes: Int) -> Int {
        mediaClockLock.lock()
        defer { mediaClockLock.unlock() }
        frameCount += 1
        receivedMediaBytes += bytes
        lastMediaReceivedAt = Date()
        pictureWatchdog.received(at: ProcessInfo.processInfo.systemUptime)
        return frameCount
    }

    private func noteTileUpdate(bytes: Int) {
        mediaClockLock.lock()
        tileUpdateCount += 1
        receivedMediaBytes += bytes
        lastMediaReceivedAt = Date()
        pictureWatchdog.received(at: ProcessInfo.processInfo.systemUptime)
        mediaClockLock.unlock()
    }

    private let collectNetworkDetails = UserDefaults.standard.bool(forKey: "localCastNetworkDiagnostics")
    private var decodeFailures = 0 // guarded by mediaClockLock

    private func noteLostFrame() {
        mediaClockLock.lock()
        lostFrameCount += 1
        mediaClockLock.unlock()
    }

    /// Snapshot and reset the current stats window atomically.
    private struct StatsWindow {
        let frames: Int
        let tiles: Int
        let bytes: Int
        let lost: Int
        let decodeErrors: Int
        let decoded: Int
        let presented: Int
        let codec: String
        let timings: (decode: Double?, display: Double?)
        let refinements: Int
        let overloads: Int
    }

    private func takeStatsWindow() -> StatsWindow {
        mediaClockLock.lock()
        defer { mediaClockLock.unlock() }
        let window = StatsWindow(frames: frameCount, tiles: tileUpdateCount, bytes: receivedMediaBytes,
                                 lost: lostFrameCount, decodeErrors: decodeFailures,
                                 decoded: decodedCount, presented: presentedCount, codec: receivedCodec,
                                 timings: timings.take(), refinements: refinementCount, overloads: decodeOverloads)
        refinementCount = 0
        decodeOverloads = 0
        decodedCount = 0
        presentedCount = 0
        decodeFailures = 0
        frameCount = 0
        tileUpdateCount = 0
        receivedMediaBytes = 0
        lostFrameCount = 0
        return window
    }

    /// Snapshot both liveness timestamps under the lock so the watchdog decides
    /// on a consistent pair.
    private func mediaClockSnapshot() -> (pong: Date?, media: Date?) {
        mediaClockLock.lock()
        defer { mediaClockLock.unlock() }
        return (lastHeartbeatResponse, lastMediaReceivedAt)
    }

    /// Driven by the 1s heartbeat tick (runs on the main runloop, matching the
    /// file's existing timer concurrency style). Arms only after the stream has
    /// gone live at least once; the diagnostic timer owns the pre-connect window.
    private func checkHeartbeatWatchdog() {
        guard hasBeenConnected, !recoveryAbandoned, capturePauseMessage == nil else { return }

        let now = Date()

        // A destructive re-auth, once started, is driven to completion: keep
        // re-sending authRequest until authSuccess actually lands. A resumed
        // plaintext pong from a restarted host still in .waitingForAuth must NOT
        // stop this, because that host sends no video until the handshake
        // finishes. Only handleAuthSuccess clears reauthInProgress.
        if reauthInProgress {
            if let proofSentAt, now.timeIntervalSince(proofSentAt) < 3 { return }
            driveReauth(now: now)
            return
        }

        let (lastPong, lastMedia) = mediaClockSnapshot()
        let pongAge = lastPong.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        let mediaAge = lastMedia.map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude

        if pongAge < Self.stage1StallThreshold, renderer?.isPresentationPaused != true {
            let action = mediaClockLock.withLock {
                pictureRefresh.check(at: now, mediaAge: mediaAge, live: isConnected)
            }
            if action != .wait {
                logger.warning("Media stalled with live pongs. Requesting a fresh picture.")
                if action == .timeout {
                    isConnected = false
                    connectionPhase = .videoTimeout
                    connectionStatus = connectionPhase.rawValue
                    pictureIssue = connectionStatus
                }
                requestKeyFrame()
            }
        }

        // Fire only on total silence: both pongs and media stale. A static or
        // low-motion screen produces no new frames for long stretches, but pongs
        // keep arriving every second, so it is never mistaken for a stall.
        // Pong-only loss while video still paints (and the reverse) also stays
        // quiet, since the fresher of the two keeps silence low.
        let silence = min(pongAge, mediaAge)
        guard silence >= Self.stage1StallThreshold else { return }

        // Stage 1: non-destructive. Surface the reconnecting state and ask for a
        // fresh keyframe, but keep the key so a transient blip heals with no
        // outage.
        enterReconnectingState()
        requestKeyFrame()

        // Stage 2: escalate to destructive re-auth only after longer total
        // silence, and only for keyed sessions. Requiring pong silence too means
        // a live, still-keyed host is never hit with a plaintext re-auth it would
        // reject. No-auth sessions stay in stage 1.
        let usingAuth = !(password?.isEmpty ?? true)
        guard usingAuth, silence >= Self.stage2StallThreshold else { return }
        reauthInProgress = true
        driveReauth(now: now)
    }

    /// Surface "Reconnecting..." and drop isConnected so the normal connect
    /// handlers re-engage. Writes are guarded so we only publish on transition.
    private func enterReconnectingState() {
        if connectionPhase != .reconnecting {
            connectionPhase = .reconnecting
            connectionStatus = ConnectionPhase.reconnecting.rawValue
            logger.warning("⚠️ Stream stalled, entering reconnecting state")
        }
        if isConnected || pictureIssue != nil {
            isConnected = false
            resetMediaPipeline(access: authenticated ? .authenticated : .viewOnly)
        }
    }

    /// Re-send authRequest at most once per reauthMinInterval. Clears the stale
    /// key first so the restarted host's plaintext authChallenge is accepted,
    /// then reuses the existing handshake (no crypto duplicated). Bounded by
    /// maxReauthCycles so a dead host eventually surfaces as disconnected.
    private func driveReauth(now: Date) {
        guard now.timeIntervalSince(lastReauthAttempt) >= Self.reauthMinInterval else { return }
        lastReauthAttempt = now
        reauthCycles += 1
        // End this clipboard epoch before removing its key. Retried actions
        // must not leak plaintext or run again against the restarted host.
        stopClipboardSync()

        if reauthCycles > Self.maxReauthCycles {
            recoveryAbandoned = true
            reauthInProgress = false
            isConnected = false
            connectionPhase = .disconnected
            connectionStatus = ConnectionPhase.disconnected.rawValue
            logger.error("🔐 Recovery failed after \(Self.maxReauthCycles) re-auth cycles, giving up")
            heartbeatTimer?.invalidate()
            heartbeatTimer = nil
            diagnosticTimer?.invalidate()
            diagnosticTimer = nil
            delegate?.clientSession(self, didDisconnectWithReason: "Lost connection to host")
            return
        }

        authenticated = false
        resetMediaPipeline(access: .stopped)
        transport.sessionKey = nil
        isAuthenticating = true
        sendAuthRequest()
        logger.info("🔐 Re-driving auth handshake after stall (cycle \(self.reauthCycles))")
    }

    /// Clear all recovery state once the stream is healthy again. Main only.
    private func clearRecoveryState() {
        reauthInProgress = false
        reauthCycles = 0
        recoveryAbandoned = false
        lastReauthAttempt = .distantPast
    }

    private func sendHeartbeat() {
        guard let endpoint = hostEndpoint else { return }
        heartbeatsSent += 1
        lastHeartbeatSent = Date()
        let heartbeat = LocalCastPacket(
            type: .heartbeat,
            sequenceNumber: UInt32(heartbeatsSent),
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: Data()
        )
        transport.send(packet: heartbeat, to: endpoint)
        publishStatsIfDue()
        checkHeartbeatWatchdog()
        checkPicture()
    }

    /// Aggregate the last window's counters into the published stats. Driven by
    /// the 1s heartbeat tick so it updates even when only tiles (not full
    /// frames) are arriving.
    private func publishStatsIfDue() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastStatsUpdate)
        guard elapsed >= 1.0 else { return }
        lastStatsUpdate = now

        let window = takeStatsWindow()
        let updates = window.frames + window.tiles
        let mbps = Double(window.bytes) * 8 / elapsed / 1_000_000
        let mode: String
        if updates == 0 {
            mode = "—"
        } else if window.tiles > 0 && window.frames > 0 {
            mode = "Mixed"
        } else if window.tiles > 0 {
            mode = "Region tiles"
        } else {
            mode = "Full-frame"
        }
        let recovered = transport.takeFECRecovered()
        let bufferDepth = renderer?.currentBufferDepth ?? 0
        var stats = LocalCastStats(
            latencyMs: lastRTTms,
            fps: Int((Double(updates) / elapsed).rounded()),
            decodedFPS: Int((Double(window.decoded) / elapsed).rounded()),
            displayedFPS: Int((Double(window.presented) / elapsed).rounded()),
            bitrateMbps: mbps,
            resolution: remoteResolution ?? .zero,
            codec: window.codec,
            mode: mode,
            droppedPerSec: window.lost,
            bufferDepth: bufferDepth,
            fecRecoveredPerSec: recovered,
            decodeFailuresPerSec: collectNetworkDetails ? window.decodeErrors : nil,
            presentationSkipsPerSec: collectNetworkDetails ? renderer?.takePresentationSkips() : nil
        )

        if collectNetworkDetails {
            stats.decodeP95Ms = window.timings.decode
            stats.displayIntervalP95Ms = window.timings.display
            stats.refinementCount = window.refinements
            stats.decodeOverloads = window.overloads
        }
        sendTelemetry(stats)
        sendMediaFeedback()

        DispatchQueue.main.async { [weak self] in self?.stats = stats }
    }

    private func sendMediaFeedback() {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint else { return }
        let decoded = mediaClockLock.withLock { lastDecodedSequence }
        let feedback = ViewerMediaFeedback(acceptsTiles: true, decodedSequence: decoded)
        transport.send(packet: .init(type: .mediaFeedback, sequenceNumber: UInt32(truncatingIfNeeded: heartbeatsSent),
                                     timestamp: Date().timeIntervalSince1970, payload: feedback.payload), to: endpoint)
    }

    func sendCurrentDisplayProfile() {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint,
              let profile = displayProfileProvider?()?.sanitized,
              let payload = try? JSONEncoder().encode(profile) else { return }
        let packet = LocalCastPacket(
            type: .displayProfile,
            sequenceNumber: 0,
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: payload
        )
        transport.send(packet: packet, to: endpoint)
    }

    private func sendTelemetry(_ stats: LocalCastStats) {
        guard authenticated, transport.sessionKey != nil, let endpoint = hostEndpoint,
              let payload = try? JSONEncoder().encode(LocalCastClientTelemetry(
                droppedPerSec: stats.droppedPerSec,
                fecRecoveredPerSec: stats.fecRecoveredPerSec,
                latencyMs: stats.latencyMs,
                bufferDepth: stats.bufferDepth,
                bitrateMbps: stats.bitrateMbps
              )) else { return }

        let packet = LocalCastPacket(
            type: .stats,
            sequenceNumber: UInt32(heartbeatsSent),
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: payload
        )
        transport.send(packet: packet, to: endpoint)
    }

    // MARK: - Picture delivery and recovery

    /// Retire old decoder work before starting a new stream. Never wait on
    /// VideoToolbox from main. Only the short output handoff shares this lock.
    private func resetMediaPipeline(access: ViewerMediaInput.Access) {
        mediaInput.reset()
        deliveryLock.lock()
        renderer?.resetPresentation()
        remoteResolution = nil
        deliveryLock.unlock()
        mediaClockLock.lock()
        pictureWatchdog = PictureWatchdog()
        pictureRefresh = ViewerPictureRefresh()
        receivedCodec = "—"
        lastDecodedSequence = nil
        timings = ViewerTimings()
        refinementCount = 0
        decodeOverloads = 0
        decodedCount = 0
        presentedCount = 0
        decodeFailures = 0
        frameCount = 0
        tileUpdateCount = 0
        receivedMediaBytes = 0
        lostFrameCount = 0
        mediaClockLock.unlock()
        pictureIssue = nil
        canRetryPicture = false
        decodeQueue.async { [weak self] in
            self?.mediaReorder.reset()
            self?.canvas = ViewerCanvas()
            self?.decoder.invalidate()
        }
        if access != .stopped { mediaInput.reset(access, endpoint: hostEndpoint) }
    }

    private func decodeMedia(_ packet: LocalCastPacket, gapBefore: Bool) {
        guard mediaInput.isCurrent(decodingEpoch) else { return }
        canvas.changed()
        if gapBefore {
            decoder.awaitRandomAccess()
            if packet.type != .videoFrame || !VideoAccessUnit.startsPictureSequence(packet.payload) {
                DispatchQueue.main.async { [weak self] in self?.repairLoss() }
            }
        }
        switch packet.type {
        case .videoFrame:
            _ = noteVideoFrame(bytes: packet.payload.count)
            decodingSequence = packet.sequenceNumber
            let start = collectNetworkDetails ? ProcessInfo.processInfo.systemUptime : 0
            decoder.decode(packet.payload)
            guard mediaInput.isCurrent(decodingEpoch) else { return }
            if canvas.decodedSequence == packet.sequenceNumber {
                if collectNetworkDetails {
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    mediaClockLock.withLock { timings.decoded(in: elapsed) }
                }
                if VideoAccessUnit.startsPictureSequence(packet.payload) {
                    DispatchQueue.main.async { [weak self] in self?.sendMediaFeedback() }
                }
            }
            let codec = decoder.codecName
            mediaClockLock.lock()
            receivedCodec = codec
            mediaClockLock.unlock()
        case .tileUpdate:
            guard !decoder.waitingForKeyframe, let size = remoteResolution,
                  let tile = TileCodec.decode(packet.payload, canvas: (width: Int(size.width), height: Int(size.height))) else {
                DispatchQueue.main.async { [weak self] in self?.repairLoss() }
                return
            }
            deliveryLock.lock()
            defer { deliveryLock.unlock() }
            guard mediaInput.isCurrent(decodingEpoch) else { return }
            noteTileUpdate(bytes: packet.payload.count)
            mediaClockLock.lock()
            pictureWatchdog.producedPicture()
            mediaClockLock.unlock()
            renderer?.applyTile(x: tile.x, y: tile.y, width: tile.width, height: tile.height, bgra: tile.bgra,
                                sequence: packet.sequenceNumber)
        default: break
        }
    }

    /// No reorder entry or keyframe request for a lost, late or corrupt
    /// enhancement. The underlying video picture is independently usable.
    private func refinePicture(_ packet: LocalCastPacket) {
        guard !decoder.waitingForKeyframe,
              canvas.canAcceptRefinement(for: packet.sequenceNumber),
              let size = remoteResolution,
              let decoded = PictureRefinement.decodeWave(packet.payload,
                    canvas: (Int(size.width), Int(size.height))),
              canvas.acceptRefinement(for: packet.sequenceNumber, wave: decoded.wave) else { return }
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        guard mediaInput.isCurrent(decodingEpoch), renderer?.applyRefinement(decoded.tiles) == true else { return }
        mediaClockLock.withLock {
            receivedMediaBytes += packet.payload.count
            refinementCount += decoded.tiles.count
        }
    }

    private func picturePresented() {
        guard hostEndpoint != nil, !isAuthenticating, authError == nil, !recoveryAbandoned else { return }
        mediaClockLock.lock()
        presentedCount += 1
        if collectNetworkDetails, let time = renderer?.lastPresentationTime { timings.displayed(at: time) }
        pictureRefresh.displayedSequence = renderer?.displayedSequence
        pictureWatchdog.presented()
        mediaClockLock.unlock()
        if pictureIssue != nil { pictureIssue = nil }
        if canRetryPicture { canRetryPicture = false }
        guard !isConnected else { return }
        if !hasBeenConnected, let address = resolvedHostAddress {
            DispatchQueue.main.async { [device] in
                NetworkDiscoveryService.shared.recordConnection(to: device, address: address)
            }
        }
        isConnected = true
        hasBeenConnected = true
        clearRecoveryState()
        connectionPhase = .streaming
        connectionStatus = connectionPhase.rawValue
    }

    private func renderFailed(_ message: String) {
        guard hostEndpoint != nil, !canRetryPicture, !isAuthenticating else { return }
        logger.error("Metal presentation failed: \(message)")
        pictureIssue = "The viewer could not display the picture. Retrying…"
        mediaClockLock.lock()
        pictureWatchdog.received(at: ProcessInfo.processInfo.systemUptime)
        pictureWatchdog.producedPicture()
        mediaClockLock.unlock()
        repairLoss()
    }

    private func checkPicture() {
        guard let endpoint = hostEndpoint, !isAuthenticating, !recoveryAbandoned, !canRetryPicture,
              authError == nil, let renderer else { return }
        let paused = renderer.isPresentationPaused
        mediaClockLock.lock()
        let action = pictureWatchdog.check(at: ProcessInfo.processInfo.systemUptime,
                                           paused: paused, canChangeCodec: authenticated && receivedCodec == "HEVC")
        mediaClockLock.unlock()
        guard let action else { return }
        logger.info("Picture recovery: \(String(describing: action))")
        isConnected = false
        connectionPhase = .waitingForVideo
        switch action {
        case .redraw:
            pictureIssue = "Video decoded. Retrying display…"
            renderer.retryPresentation()
        case .keyframe:
            pictureIssue = "Waiting for a complete video frame…"
            requestKeyFrame()
        case .resetDecoder:
            pictureIssue = "Restarting the video decoder…"
            decodeQueue.async { [weak self] in self?.decoder.invalidate() }
            requestKeyFrame()
        case .resetRenderer:
            pictureIssue = "Resetting the Metal picture…"
            renderer.rebuildPresentation()
            requestKeyFrame()
        case .requestH264:
            pictureIssue = "Trying H.264 for this session…"
            transport.send(packet: .init(type: .requestH264, sequenceNumber: 0,
                timestamp: Date().timeIntervalSince1970, payload: Data()), to: endpoint)
            requestKeyFrame()
        case .stalled:
            connectionPhase = .videoTimeout
            pictureIssue = "Video arrived but the viewer could not display it."
            canRetryPicture = true
        }
    }

    func retryPicture() {
        guard hostEndpoint != nil, !isAuthenticating, authError == nil, capturePauseMessage == nil else { return }
        isConnected = false
        let rebuild = canRetryPicture
        resetMediaPipeline(access: authenticated ? .authenticated : .viewOnly)
        if rebuild { renderer?.rebuildPresentation() }
        connectionPhase = .waitingForVideo
        connectionStatus = connectionPhase.rawValue
        connectionStartTime = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.hostEndpoint != nil else { return }
            self.startDiagnosticTimer()
        }
        requestKeyFrame()
    }
}

extension ClientSession: UDPTransportDelegate {
    func udpTransport(_ transport: UDPTransport, didReceivePacket packet: LocalCastPacket, wasAuthenticated: Bool, from endpoint: NWEndpoint) {
        if packet.type == .videoFrame || packet.type == .tileUpdate || packet.type == .refinement {
            let size = packet.payload.count
            if packet.type == .refinement, !wasAuthenticated || size > PictureRefinement.maximumBytes { return }
            switch mediaInput.admit(from: endpoint, authenticated: wasAuthenticated, size: size) {
            case .rejected: return
            case .overloaded:
                // A backed-up decoder is local pressure, not evidence that a
                // fragment failed to arrive. Keep it out of bitrate feedback.
                guard packet.type != .refinement else { return }
                mediaClockLock.withLock { decodeOverloads += 1 }
                DispatchQueue.main.async { [weak self] in self?.repairLoss() }
            case .accepted(let epoch):
                decodeQueue.async { [weak self] in
                    guard let self else { return }
                    defer { self.mediaInput.finish(size: size) }
                    guard self.mediaInput.isCurrent(epoch) else { return }
                    self.decodingEpoch = epoch
                    if packet.type == .refinement {
                        self.refinePicture(packet)
                    } else {
                        self.mediaReorder.insert(packet)
                    }
                }
            }
            return
        }
        // Only lightweight control messages cross to the main queue. Recheck
        // endpoint and handshake state when consumed, including after a close.
        DispatchQueue.main.async { [weak self] in
            self?.receiveControl(packet, authenticated: wasAuthenticated, from: endpoint)
        }
    }

    private func receiveControl(_ packet: LocalCastPacket, authenticated wasAuthenticated: Bool, from endpoint: NWEndpoint) {
        guard endpoint == hostEndpoint, authError == nil else { return }
        if isAuthenticating {
            if packet.type == .authChallenge, transport.sessionKey == nil, !wasAuthenticated {
                handleAuthChallenge(payload: packet.payload)
            } else if wasAuthenticated, packet.type == .authSuccess, packet.payload == Data("AUTH-SUCCESS".utf8) {
                handleAuthSuccess()
            } else if wasAuthenticated, packet.type == .heartbeat, packet.payload.count >= 2, proofSentAt != nil {
                handleAuthSuccess()
                handleHeartbeat(packet)
            }
            return
        }
        if authenticated {
            guard wasAuthenticated, transport.sessionKey != nil else { return }
        } else {
            guard packet.type == .heartbeat, !wasAuthenticated else { return }
        }

        switch packet.type {
        case .heartbeat:
            handleHeartbeat(packet)

        case .stats:
            // Update UI stats from host
            break

        case .appListResponse:
            // Host sent us a list of available apps
            lcDebug("📋 ClientSession: Received app list response (\(packet.payload.count) bytes)")
            handleAppListResponse(packet.payload)

        case .streamAppResponse:
            // Host confirmed stream started (or failed)
            lcDebug("🎬 ClientSession: Received stream response")
            handleStreamResponse(packet.payload)

        case .clipboardUpdate:
            guard packet.payload.count <= LocalCastConfiguration.clipboardInlinePacketCap,
                  let payload = try? JSONDecoder().decode(ClipboardUpdatePayload.self, from: packet.payload) else { return }
            DispatchQueue.main.async { [weak self] in
                self?.clipboardEngine?.handleRemoteUpdate(payload)
            }

        case .clipboardActionResult:
            guard packet.payload.count <= LocalCastConfiguration.clipboardInlinePacketCap,
                  let result = try? JSONDecoder().decode(ClipboardActionResult.self, from: packet.payload) else { return }
            DispatchQueue.main.async { [weak self] in
                self?.handleClipboardActionResult(result)
            }

        case .clipboardFetchRequest:
            guard packet.payload.count == 32 else { return }
            handleClipboardFetchRequest(token: packet.payload)

        case .mtuProbe:
            handleMTUProbe(packet.payload, from: endpoint)

        default:
            lcDebug("❓ ClientSession: Received unknown packet type: \(packet.type)")
        }
    }

    /// Apply host capabilities and liveness without mixing them with media decoding.
    private func handleHeartbeat(_ packet: LocalCastPacket) {
        let capabilities = packet.payload.count >= 2 ? packet.payload[packet.payload.startIndex + 1] : nil
        let paused = (packet.payload.first ?? 0) & HostSession.pongFlagCapturePaused != 0
        if !authenticated, let capabilities, capabilities & HostAccess.requiresPasswordFlag != 0 {
            authenticationFailed("Enter the Metal Streaming host password.")
            return
        }
        remoteAccessibilityGranted = authenticated ? capabilities.map { $0 & 0x01 != 0 } : nil
        remoteSupportsDrops = authenticated && (capabilities ?? 0) & 0x02 != 0
        remoteSupportsPaste = authenticated && (capabilities ?? 0) & 0x04 != 0
        remoteSupportsTargetedDrops = authenticated && (capabilities ?? 0) & 0x08 != 0
        if paused, capturePauseMessage == nil {
            pauseForHostCapture()
            return
        }
        let now = Date()
        recordHeartbeatResponse(now)
        if authenticated, isConnected, !paused, connectionPhase == .streaming {
            mediaClockLock.withLock {
                pictureRefresh.confirmIdle(packet, at: now, live: !pictureWatchdog.hasPendingPicture)
            }
        }
        if let flags = packet.payload.first {
            // Current hosts echo the ping's own send timestamp, so the RTT
            // is measured against the exact packet that came back rather
            // than whichever ping happened to go out last.
            let sentAt = packet.timestamp - kCFAbsoluteTimeIntervalSince1970
            let rtt = (CFAbsoluteTimeGetCurrent() - sentAt) * 1000
            if rtt >= 0, rtt < 10_000 { lastRTTms = rtt }
            let hostFastLAN = flags & HostSession.pongFlagFastLAN != 0
            if hostFastLAN != transport.isFastLAN {
                transport.setFastLAN(hostFastLAN, jumbo: false)
                logger.info("⚡️ Host Fast LAN \(hostFastLAN ? "on" : "off"); widened reassembly window to match")
            }
        } else if let sent = lastHeartbeatSent {
            lastRTTms = Date().timeIntervalSince(sent) * 1000
        }
        heartbeatsReceived += 1
        if !isConnected, !reauthInProgress, pictureIssue == nil,
           [.connecting, .waking, .firewallBlocked, .reconnecting].contains(connectionPhase) {
            connectionPhase = .waitingForVideo
            connectionStatus = connectionPhase.rawValue
        }
    }

    /// Keep the socket and key for the viewer's explicit disconnect, but
    /// stop automatic traffic: the next heartbeat after a host wake/idle
    /// reset would otherwise silently start another capture.
    private func pauseForHostCapture() {
        capturePauseMessage = StreamResponse.pausedMessage
        connectionStatus = StreamResponse.pausedMessage
        inputCaptureEnabled = false
        isConnected = false
        resetMediaPipeline(access: .stopped)
        pausedHostEndpoint = hostEndpoint
        hostEndpoint = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        diagnosticTimer?.invalidate()
        diagnosticTimer = nil
        candidateRefreshTask?.cancel()
        candidateRefreshTask = nil
        candidateRefreshState.invalidate()
        isAuthenticating = false
        clientNonce = nil
        stopClipboardSync()
        renderer?.setPaused(true, reason: .disconnected)
    }

    private func handleAppListResponse(_ payload: Data) {
        appListTimeoutWorkItem?.cancel()
        appListTimeoutWorkItem = nil

        guard payload.count < 512_000 else {
            lcDebug("❌ ClientSession: App list payload too large (\(payload.count) bytes), ignoring")
            DispatchQueue.main.async { [weak self] in
                self?.isLoadingApps = false
            }
            return
        }
        do {
            let apps = try JSONDecoder().decode([RemoteAppInfo].self, from: payload)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.remoteApps = apps
                self.isLoadingApps = false
                self.appListLoadFailed = false
                self.appListAuthRequiredHint = false
                self.appListResponseReceived = true
                self.delegate?.clientSession(self, didReceiveAppList: apps)
            }
        } catch {
            lcDebug("❌ ClientSession: Failed to decode app list: \(error)")
            DispatchQueue.main.async { [weak self] in
                self?.isLoadingApps = false
                self?.appListAuthRequiredHint = false
                self?.appListResponseReceived = true
            }
        }
    }

    private func handleStreamResponse(_ payload: Data) {
        do {
            let response = try JSONDecoder().decode(StreamResponse.self, from: payload)
            delegate?.clientSession(self, didReceiveStreamResponse: response)
            if response.success {
                streamingTargetName = response.streamingTarget ?? "Full Display"
                isConnected = false
                connectionPhase = .waitingForVideo
                connectionStatus = connectionPhase.rawValue
                resetMediaPipeline(access: .authenticated)
                requestKeyFrame()
            } else {
                connectionStatus = response.message ?? "The host could not start this stream."
            }
        } catch {
            lcDebug("❌ ClientSession: Failed to decode stream response: \(error)")
        }
    }

    func udpTransport(_ transport: UDPTransport, clientDidConnect endpoint: NWEndpoint, connection: NWConnection) {
        // Not used on client side
    }
}

extension ClientSession: VideoDecoderDelegate {
    func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer) {
        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)
        let size = CGSize(width: width, height: height)

        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        let epoch = decodingEpoch
        guard mediaInput.isCurrent(epoch) else { return }
        mediaClockLock.lock()
        decodedCount += 1
        canvas.decoded(decodingSequence)
        lastDecodedSequence = decodingSequence
        pictureWatchdog.producedPicture()
        mediaClockLock.unlock()
        if remoteResolution != size {
            remoteResolution = size
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mediaInput.isCurrent(epoch) else { return }
                self.delegate?.clientSession(self, didUpdateResolution: size)
            }
        }

        // IMPORTANT: Update renderer synchronously (or at least within the same callback scope)
        // to prevent VideoToolbox from recycling the buffer before we create the Metal texture.
        // The renderer's update method creates a Metal texture which retains the buffer contents.
        self.renderer?.update(with: imageBuffer, sequence: decodingSequence)
    }
}
