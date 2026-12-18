import Foundation
import Network
import CryptoKit
import OSLog

/// Debug-only console logging for the realtime LocalCast pipeline.
///
/// The capture, encode, transport, decode, and input-injection paths run on
/// latency-sensitive queues at up to the stream frame rate. Plain `print`
/// performs synchronous stdio on those queues, which shows up as sustained
/// CPU and stutter under load. Routing those diagnostics through this helper
/// keeps them in DEBUG builds while compiling them (and the cost of building
/// their interpolated strings) entirely out of release.
@inline(__always)
func lcDebug(_ message: @autoclosure () -> String) {
    #if DEBUG
    print(message())
    #endif
}

protocol UDPTransportDelegate: AnyObject {
    /// `wasAuthenticated` is true only when the packet arrived encrypted and
    /// was decrypted under the session key. Delegates must require it for
    /// security-sensitive packets once a session key exists.
    func udpTransport(_ transport: UDPTransport, didReceivePacket packet: LocalCastPacket, wasAuthenticated: Bool, from endpoint: NWEndpoint)
    func udpTransport(_ transport: UDPTransport, clientDidConnect endpoint: NWEndpoint, connection: NWConnection)
    /// Called when reassembly abandons one or more incomplete frames because a
    /// newer frame superseded them (i.e. at least one fragment was lost). The
    /// receiver can use this to request recovery (e.g. a keyframe).
    func udpTransportDidLoseFrames(_ transport: UDPTransport)
    func udpTransportNeedsMediaRefresh(_ transport: UDPTransport)
    /// Called when a droppable (video) frame would exceed the receiver's
    /// fragment cap at the current payload size, so the sender dropped it
    /// instead of emitting a frame that would be rejected wholesale at
    /// reassembly. The host should reduce encode load (bitrate, then
    /// resolution) so keyframes fit. The transport rate-limits this signal.
    func udpTransportFrameExceededCapacity(_ transport: UDPTransport, fragments: Int, limit: Int)
}

extension UDPTransportDelegate {
    func udpTransport(_ transport: UDPTransport, clientDidConnect endpoint: NWEndpoint, connection: NWConnection) {}
    func udpTransportDidLoseFrames(_ transport: UDPTransport) {}
    func udpTransportNeedsMediaRefresh(_ transport: UDPTransport) {}
    func udpTransportFrameExceededCapacity(_ transport: UDPTransport, fragments: Int, limit: Int) {}
}

// Fragment header for large packets
// Format: [frameId: UInt32][fragmentIndex: UInt16][totalFragments: UInt16][payloadLength: UInt16]
private struct FragmentHeader {
    static let size = 10  // 4 + 2 + 2 + 2
    let frameId: UInt32
    let fragmentIndex: UInt16
    let totalFragments: UInt16
    let payloadLength: UInt16
    
    /// Append the 10 header bytes (big-endian) directly into `data`. Byte
    /// appends avoid the four tiny `Data(bytes:)` heap objects the old
    /// `serialize()` created; at ~10k fragments/sec those temporaries alone
    /// were ~40k allocations/sec on the send path.
    func append(into data: inout Data) {
        data.append(UInt8(truncatingIfNeeded: frameId >> 24))
        data.append(UInt8(truncatingIfNeeded: frameId >> 16))
        data.append(UInt8(truncatingIfNeeded: frameId >> 8))
        data.append(UInt8(truncatingIfNeeded: frameId))
        data.append(UInt8(truncatingIfNeeded: fragmentIndex >> 8))
        data.append(UInt8(truncatingIfNeeded: fragmentIndex))
        data.append(UInt8(truncatingIfNeeded: totalFragments >> 8))
        data.append(UInt8(truncatingIfNeeded: totalFragments))
        data.append(UInt8(truncatingIfNeeded: payloadLength >> 8))
        data.append(UInt8(truncatingIfNeeded: payloadLength))
    }
    
    static func deserialize(_ data: Data) -> FragmentHeader? {
        guard data.count >= size else { return nil }
        return data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> FragmentHeader? in
            guard let b = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let fid = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
            let fidx = UInt16(b[4]) << 8 | UInt16(b[5])
            let ftotal = UInt16(b[6]) << 8 | UInt16(b[7])
            let plen = UInt16(b[8]) << 8 | UInt16(b[9])
            return FragmentHeader(frameId: fid, fragmentIndex: fidx, totalFragments: ftotal, payloadLength: plen)
        }
    }
}

class UDPTransport {
    private let plaintextMode: LocalCastPlaintextMode

    init(plaintextMode: LocalCastPlaintextMode = .viewer) {
        self.plaintextMode = plaintextMode
    }

    private let logger = Logger(subsystem: "com.tidaldrift", category: "UDPTransport")
    weak var delegate: UDPTransportDelegate?

    /// Fires when the listener dies underneath us (sleep tears the socket
    /// down, network interface change). The owner should rebind; NWListener
    /// cannot be restarted in place. Not called for deliberate stopListening.
    var onListenerFailed: (() -> Void)?

    /// NWListener exposes no public state getter, so the last state seen by
    /// the update handler is tracked here (transport queue writes, any-thread
    /// reads). Guarded by `listenerStateLock`.
    private var _listenerState: NWListener.State = .setup
    private let listenerStateLock = NSLock()

    /// True when the host listener has terminally died (failed or cancelled
    /// while still installed). `.setup`/`.waiting`/`.ready` all count as
    /// alive so the watchdog cannot mistake a listener that is still binding
    /// for a dead one and restart-loop. Used to catch listeners killed across
    /// a sleep/DarkWake cycle whose failure callback was missed.
    var isListenerDead: Bool {
        guard listener != nil else { return false }
        listenerStateLock.lock()
        defer { listenerStateLock.unlock() }
        switch _listenerState {
        case .failed, .cancelled:
            return true
        default:
            return false
        }
    }
    
    /// When set, all outgoing packets are encrypted and incoming packets are decrypted.
    /// Auth handshake packets travel in plaintext (prefix 0x00) before this is set.
    /// Protected by `sessionKeyLock`.
    private var _sessionKey: SymmetricKey?
    private let sessionKeyLock = NSLock()
    
    var sessionKey: SymmetricKey? {
        get { sessionKeyLock.lock(); defer { sessionKeyLock.unlock() }; return _sessionKey }
        set {
            sessionKeyLock.lock(); _sessionKey = newValue; sessionKeyLock.unlock()
            // A key change means a new session epoch (fresh connect, stage-2
            // re-auth after a host restart, or teardown). The peer's frame
            // counter restarts at 1, so a surviving highestFrameId from the
            // old session would make drop-to-newest discard every frame of
            // the new one and the viewer would stay frozen after an
            // otherwise successful re-auth.
            resetReassemblyState()
        }
    }

    /// Drop all partially reassembled frames and re-arm drop-to-newest for a
    /// fresh sender epoch.
    private func resetReassemblyState() {
        fragmentLock.lock()
        resetReassemblyStateLocked()
        fragmentLock.unlock()
    }

    /// Must be called with `fragmentLock` held.
    private func resetReassemblyStateLocked() {
        fragmentBuffers.removeAll()
        fragmentCounts.removeAll()
        frameDroppable.removeAll()
        parityBuffers.removeAll()
        qParityBuffers.removeAll()
        bufferedFragmentBytes = 0
        highestFrameId = 0
    }

    /// Forget every buffer for one frame. Must be called with `fragmentLock` held.
    private func dropFrameLocked(_ frameId: UInt32) {
        let dataBytes = fragmentBuffers[frameId]?.values.reduce(0) { $0 + $1.count } ?? 0
        let parityBytes = parityBuffers[frameId]?.values.reduce(0) { $0 + $1.count } ?? 0
        let qParityBytes = qParityBuffers[frameId]?.values.reduce(0) { $0 + $1.count } ?? 0
        let freed = dataBytes + parityBytes + qParityBytes
        bufferedFragmentBytes = max(0, bufferedFragmentBytes - freed)
        fragmentBuffers.removeValue(forKey: frameId)
        fragmentCounts.removeValue(forKey: frameId)
        frameDroppable.removeValue(forKey: frameId)
        parityBuffers.removeValue(forKey: frameId)
        qParityBuffers.removeValue(forKey: frameId)
    }
    
    private var listener: NWListener?
    private var connections: [String: NWConnection] = [:] // Key by endpoint description for reliable lookup
    private var incomingConnections: [String: NWConnection] = [:] // Connections from clients (for host to reply on)
    private let queue = DispatchQueue(label: "com.tidaldrift.localcast.udp", qos: .userInteractive)
    private let connectionsLock = NSLock()
    
    // Fragmentation constants
    static let defaultPayloadSize = 1400 // Fits a 1500-byte ethernet MTU with IP/UDP headers
    static let jumboPayloadSize = 8900   // Fits a 9000-byte jumbo MTU with IP/UDP headers
    /// Per-fragment payload ceiling. Read once per frame in sendFragmented so a
    /// live change only takes effect on the next frame boundary. Guarded by
    /// fragmentLock.
    private var _maxPayloadSize = UDPTransport.defaultPayloadSize
    private var maxPayloadSize: Int {
        fragmentLock.lock(); defer { fragmentLock.unlock() }; return _maxPayloadSize
    }
    private var frameCounter: UInt32 = 0 // Protected by fragmentLock
    
    // Fragment reassembly
    private var fragmentBuffers: [UInt32: [UInt16: Data]] = [:] // frameId -> [fragmentIndex -> data]
    private var fragmentCounts: [UInt32: UInt16] = [:] // frameId -> totalFragments
    private var frameDroppable: [UInt32: Bool] = [:]   // frameId -> droppable (video) vs reliable (tile)
    private let fragmentLock = NSLock()

    // Drop-to-newest reassembly. The sender's frameId increments per frame, so a
    // frame still missing fragments once newer frames are arriving will never
    // complete. Rather than buffer a long backlog (latency) or wait out the
    // straggler, abandon frames that fall behind the newest by more than this
    // window and treat any abandoned-incomplete frame as a loss.
    var dropToNewestEnabled = UserDefaults.standard.object(forKey: "localCastDropToNewest") as? Bool ?? true
    private var highestFrameId: UInt32 = 0
    static let defaultInFlightFrameWindow: UInt32 = 4
    static let fastLANInFlightFrameWindow: UInt32 = 16
    /// Reassembly slack before drop-to-newest prunes a frame. Widened in Fast
    /// LAN so a brief receiver stall during a burst does not manufacture a loss.
    /// Read only on the transport queue under fragmentLock.
    private var inFlightFrameWindow: UInt32 = UDPTransport.defaultInFlightFrameWindow

    /// A droppable frameId this far below the newest cannot be a straggler
    /// (those trail by at most the in-flight window); it means the sender
    /// restarted and its counter reset. ~16s of frames at 60fps.
    static let epochJumpThreshold: UInt32 = 1000
    
    // Safety limits for fragment reassembly
    // Quality-focused encoding at 4K can produce keyframes of 2-5 MB.
    // At 1390 bytes/fragment, a 5 MB frame needs ~3,600 fragments.
    private let maxTotalFragments: UInt16 = 5000  // ~7 MB max per frame
    private let maxBufferedFrames = 120           // Allow more in-flight frames for high-throughput
    /// Hard ceiling on bytes parked in reassembly across all frames. The
    /// per-frame and frame-count caps alone still allowed an unauthenticated
    /// peer to pin ~840 MB (120 frames x 5000 fragments x 1400 B, or several
    /// GB with jumbo payloads) by spraying fragments with distinct frame ids.
    /// 64 MB is about ten worst-case keyframes, far more than the in-flight
    /// window ever holds in practice.
    private let maxBufferedBytes = 64 << 20
    private var bufferedFragmentBytes = 0          // guarded by fragmentLock

    // Over-capacity signal rate limiting. A droppable frame whose fragment
    // count exceeds maxTotalFragments is rejected wholesale by the receiver, so
    // the sender drops it and asks the host to reduce encode load. Guard the
    // last-signal time so the host is notified at most a few times per second.
    private var lastOverCapacitySignal = Date.distantPast
    private let overCapacityLock = NSLock()
    private static let overCapacityMinInterval: TimeInterval = 0.3

    // Paced fragment sending.
    // A keyframe is hundreds of fragments. Handing them all to the network
    // stack in one tight loop overruns the Wi-Fi uplink, which sheds ~13% of
    // the burst (measured) — and losing a single fragment makes the whole
    // frame undecodable, since there is no FEC or retransmit. Draining large
    // frames in small bursts with a short gap keeps the in-flight queue under
    // the uplink's instantaneous capacity and largely removes that loss.
    private let pacingFragmentThreshold = 12   // frames at/below this go out unpaced
    private let pacingBatchSize = 16           // fragments per paced burst
    private let pacingGapBaseMicros = 700      // base gap between bursts (~256 Mbps ceiling)
    private let paceQueue = DispatchQueue(label: "com.tidaldrift.localcast.sendpace", qos: .userInteractive)

    /// Serial queue for the entire outgoing pipeline (serialize, encrypt,
    /// fragment, hand to Network.framework). Keeps this work off callers'
    /// threads, most importantly the VideoToolbox output callback, which must
    /// return promptly for the hardware encoder to keep flowing.
    private let sendQueue = DispatchQueue(label: "com.tidaldrift.localcast.send", qos: .userInteractive)

    // Adaptive pacing. The client reports drops once per second; drops mean
    // the uplink is shedding our bursts, so widen the inter-burst gap (slower,
    // safer sends). A sustained run of clean ticks narrows the gap back toward
    // the base. Loopback connections skip pacing entirely (no uplink to
    // overrun, and the gaps only add latency).
    private var _pacingBypassed = false        // guarded by pacingLock
    private var _fastLANEnabled = false        // guarded by pacingLock
    private var pacingGapScale = 1.0           // guarded by pacingLock
    private var pacingCleanTicks = 0           // guarded by pacingLock
    private let pacingLock = NSLock()

    /// Read on the encoder callback queue in sendFragmented. Guarded by pacingLock.
    private var fastLANEnabled: Bool {
        pacingLock.lock(); defer { pacingLock.unlock() }; return _fastLANEnabled
    }

    var isFastLAN: Bool { fastLANEnabled }

    /// Apply transport-level Fast LAN behavior. Pacing and the reassembly window
    /// flip live. Jumbo datagrams additionally require an independently
    /// validated end-to-end MTU; selecting Fast LAN is not MTU evidence.
    /// Until path probing supplies that value, every profile stays MTU-safe.
    func setFastLAN(_ enabled: Bool, jumbo: Bool, validatedPathMTU: Int? = nil) {
        pacingLock.lock()
        _fastLANEnabled = enabled
        // Enabling Fast LAN drops pacing, so clear any widened gap from a prior
        // congested period; otherwise it would be frozen and carried into the
        // resilient window after a later revert.
        if enabled {
            pacingGapScale = 1.0
            pacingCleanTicks = 0
        }
        pacingLock.unlock()

        fragmentLock.lock()
        inFlightFrameWindow = enabled ? Self.fastLANInFlightFrameWindow : Self.defaultInFlightFrameWindow
        _maxPayloadSize = Self.payloadSize(fastLAN: enabled, jumbo: jumbo, validatedPathMTU: validatedPathMTU)
        fragmentLock.unlock()
    }

    /// An explicit profile choice cannot establish the MTU of every hop.
    static func payloadSize(fastLAN: Bool, jumbo: Bool, validatedPathMTU: Int?) -> Int {
        guard fastLAN, jumbo, let validatedPathMTU, validatedPathMTU >= 9000 else {
            return defaultPayloadSize
        }
        return jumboPayloadSize
    }

    /// Largest keyframe, in bytes, that fits under the receiver fragment cap at
    /// the current payload size, with headroom. Drives the encoder's Fast LAN
    /// DataRateLimits so a keyframe never produces more than maxTotalFragments
    /// data fragments (which the receiver would reject, stalling the stream).
    func keyframeByteCeiling() -> Int {
        fragmentLock.lock(); defer { fragmentLock.unlock() }
        let effectivePayload = _maxPayloadSize - FragmentHeader.size
        return Int(0.7 * Double(Int(maxTotalFragments) * effectivePayload))
    }

    /// Written on the transport queue (client changes), read on the encoder
    /// callback queue in sendFragmented.
    var pacingBypassed: Bool {
        get { pacingLock.lock(); defer { pacingLock.unlock() }; return _pacingBypassed }
        set { pacingLock.lock(); _pacingBypassed = newValue; pacingLock.unlock() }
    }
    private static let pacingMaxScale = 4.0
    private static let pacingIncreaseStep = 0.5
    private static let pacingDecreaseStep = 0.25
    private static let pacingCleanTicksNeeded = 3

    /// Feed one per-second client telemetry tick into the pacing controller.
    func notePacingTelemetry(droppedPerSec: Int) {
        scheduler()?.feedback(incompleteFrames: droppedPerSec)
        pacingLock.lock()
        defer { pacingLock.unlock() }
        // Fast LAN never paces, so widening the gap in response to receiver-side
        // drops would have no effect except to re-arm a stale scale if the link
        // later falls back to resilient. Leave the scale at its baseline.
        if _fastLANEnabled { return }
        if droppedPerSec > 0 {
            pacingCleanTicks = 0
            pacingGapScale = min(Self.pacingMaxScale, pacingGapScale + Self.pacingIncreaseStep)
        } else {
            pacingCleanTicks += 1
            if pacingCleanTicks >= Self.pacingCleanTicksNeeded, pacingGapScale > 1.0 {
                pacingGapScale = max(1.0, pacingGapScale - Self.pacingDecreaseStep)
            }
        }
    }

    private var currentPacingGapMicros: Int {
        pacingLock.lock()
        defer { pacingLock.unlock() }
        return Int(Double(pacingGapBaseMicros) * pacingGapScale)
    }

    // Forward error correction. When enabled (host/sender side), each block of
    // `fecBlockSize` video data fragments gets two parity fragments:
    //   P = XOR(data[i])
    //   Q = XOR((i + 1) * data[i]) over GF(256)
    // The receiver can reconstruct up to two lost data fragments per block
    // without a retransmit. Parity reuses the 10-byte fragment header: high bit
    // of `fragmentIndex` marks parity and the next bit marks Q parity, so the
    // base header stays unchanged.
    var fecEnabled = UserDefaults.standard.object(forKey: "localCastFEC") as? Bool ?? false
    private let fecBlockSize = 16
    private static let fecParityFlag: UInt16 = 0x8000
    private static let fecQParityFlag: UInt16 = 0x4000
    private var parityBuffers: [UInt32: [UInt16: Data]] = [:] // P parity: frameId -> blockIndex -> payload
    private var qParityBuffers: [UInt32: [UInt16: Data]] = [:] // Q parity: frameId -> blockIndex -> payload
    private var _fecRecovered = 0  // guarded by fragmentLock
    
    var localPort: UInt16? {
        listener?.port?.rawValue
    }
    
    /// Configure UDP parameters optimized for high-throughput streaming.
    private func configuredUDPParameters() -> NWParameters {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        // Use .userInteractive service class to signal the OS this is latency-sensitive traffic.
        params.serviceClass = .interactiveVideo
        // Pin to IPv4. LocalCast clients resolve hosts to IPv4 addresses
        // (ConnectionResolver uses AF_INET), but NWListener can otherwise bind
        // IPv6-only, leaving the host unreachable on IPv4 — the client's
        // heartbeats get no reply ("no response from host"). Forcing v4 keeps
        // the listener and the client on the same family.
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        return params
    }
    
    #if os(macOS)
    func startListening(port: UInt16) throws {
        let params = configuredUDPParameters()
        guard let route = MetalTrust.shared.current else {
            throw LocalCastError.connectionFailed("No trusted Metal network.")
        }
        let nwPort = port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: port)!
        route.bind(params, listener: true, port: nwPort)
        listener = try NWListener(using: params)
        listenerStateLock.lock()
        _listenerState = .setup
        listenerStateLock.unlock()
        
        listener?.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.listenerStateLock.lock()
            self._listenerState = state
            self.listenerStateLock.unlock()
            switch state {
            case .ready:
                if let port = self.listener?.port {
                    self.logger.info("UDP transport listening on port \(port.rawValue)")
                }
            case .failed(let error):
                self.logger.error("UDP listener failed: \(error.localizedDescription) — notifying owner to rebind")
                self.onListenerFailed?()
            default:
                break
            }
        }
        
        listener?.newConnectionHandler = { [weak self] connection in
            self?.handleIncomingConnection(connection)
        }
        
        listener?.start(queue: queue)
    }
    
    private func handleIncomingConnection(_ connection: NWConnection) {
        guard let peer = ClipboardBulkPeerAddress.hostString(from: connection.endpoint),
              !LocalLink.candidates([peer]).isEmpty else {
            connection.cancel()
            return
        }
        let endpointKey = describeEndpoint(connection.endpoint)
        
        connectionsLock.lock()
        incomingConnections[endpointKey] = connection
        connectionsLock.unlock()
        
        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.logger.info("Client connected: \(endpointKey)")
                self.receive(on: connection, endpointKey: endpointKey)
                self.delegate?.udpTransport(self, clientDidConnect: connection.endpoint, connection: connection)
            case .failed(let error):
                self.logger.error("UDP connection failed: \(error.localizedDescription)")
                self.removeConnection(endpointKey: endpointKey)
            case .cancelled:
                self.removeConnection(endpointKey: endpointKey)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }
    
    #endif

    func stopListening() {
        // Drain queued sends before cancelling connections so a just-enqueued
        // control packet (e.g. the disconnect bye) still reaches the wire.
        // Cheap: the queue only ever holds a few frames' worth of work.
        sendQueue.sync {}
        scheduler()?.stop()

        listener?.cancel()
        listener = nil
        
        connectionsLock.lock()
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        incomingConnections.values.forEach { $0.cancel() }
        incomingConnections.removeAll()
        connectionsLock.unlock()
    }
    
    struct SendDiagnostics {
        var datagrams = 0
        var localSendFailures = 0
        var skippedMedia = 0
    }
    private let tuningLock = NSLock()
    private var mediaScheduler: MediaSendScheduler?
    private var collectSendDiagnostics = false
    private var diagnostics = SendDiagnostics()

    var sendDiagnostics: SendDiagnostics? {
        tuningLock.lock(); defer { tuningLock.unlock() }
        return collectSendDiagnostics ? diagnostics : nil
    }

    /// Called before hosting starts. Keeping settings fixed for a session avoids
    /// flushing a queued keyframe as a burst when the user switches tuning off.
    func configureNetworkTuning(_ options: NetworkTuning) {
        tuningLock.lock()
        let old = mediaScheduler
        collectSendDiagnostics = options.diagnostics
        diagnostics = SendDiagnostics()
        mediaScheduler = options.enabled ? MediaSendScheduler(settings: options, send: { [weak self] batch, connection in
            self?.sendBurst(batch[...], on: connection)
        }, dropped: { [weak self] in
            guard let self else { return }
            self.tuningLock.lock()
            if self.collectSendDiagnostics { self.diagnostics.skippedMedia += 1 }
            self.tuningLock.unlock()
        }, recover: { [weak self] in
            guard let self else { return }
            self.delegate?.udpTransportNeedsMediaRefresh(self)
        }) : nil
        tuningLock.unlock()
        old?.stop()
    }

    func resetMediaPacing() {
        sendQueue.async { [weak self] in self?.scheduler()?.reset() }
    }

    private func scheduler() -> MediaSendScheduler? {
        tuningLock.lock(); defer { tuningLock.unlock() }
        return mediaScheduler
    }

    private let statsLock = NSLock()
    private var _sendCount = 0
    private var _receiveCount = 0
    
    /// Send packet using a specific connection (for replying on incoming connections).
    /// `forcePlaintext` bypasses session-key encryption; use it only for handshake
    /// retransmits, where the peer may not have installed the key yet and a keyed
    /// peer will simply drop the duplicate.
    ///
    /// The whole serialize/encrypt/fragment/send pipeline runs on `sendQueue`,
    /// never on the caller's thread. Video frames arrive here from the
    /// VideoToolbox output callback; doing thousands of Data allocations and
    /// synchronous `NWConnection.send` calls there blocked the encoder's XPC
    /// return path and was a major heat source at high bitrate. The queue is
    /// serial, so packet ordering is preserved across all callers.
    func send(packet: LocalCastPacket, on connection: NWConnection, forcePlaintext: Bool = false, isKeyFrame: Bool = false) {
        // Snapshot the session key at enqueue time, not inside the async block.
        // The auth flow installs or clears the key immediately after handing a
        // packet to send (authChallenge goes out plaintext, then the key goes
        // live; disconnect sends the encrypted bye, then clears the key).
        // Reading the key later raced those transitions and could encrypt a
        // handshake packet the peer cannot decrypt yet, or send a post-auth
        // packet in plaintext, which the peer rightly drops.
        let keyAtEnqueue = forcePlaintext ? nil : sessionKey
        guard keyAtEnqueue != nil || plaintextMode.allows(packet.type) else { return }
        sendQueue.async { [weak self] in
            self?.performSend(packet: packet, on: connection, key: keyAtEnqueue, isKeyFrame: isKeyFrame)
        }
    }

    private func performSend(packet: LocalCastPacket, on connection: NWConnection, key: SymmetricKey?, isKeyFrame: Bool) {
        let raw = packet.serialize()
        statsLock.lock()
        _sendCount += 1
        let count = _sendCount
        statsLock.unlock()

        // Encrypt or wrap with plaintext flag
        let data: Data
        if let key {
            guard let encrypted = SessionCrypto.encrypt(raw, using: key) else {
                logger.error("Failed to encrypt packet of type \(packet.type.rawValue)")
                return
            }
            data = encrypted
        } else {
            data = SessionCrypto.wrapPlaintext(raw)
        }
        
        // Log non-video packets (input events, heartbeats, etc.)
        if packet.type != .videoFrame {
            lcDebug("📡 UDPTransport.send(on:): \(packet.type) #\(count), \(data.count) bytes, conn state: \(connection.state)")
        }
        
        // Warn if connection not ready
        if connection.state != .ready {
            if packet.type == .inputEvent {
                lcDebug("⚠️ UDPTransport: Connection NOT READY for input! State: \(connection.state)")
            }
        }
        
        // Check if we need to fragment. Only video frames are "droppable" by the
        // receiver's drop-to-newest reassembly; tiles and control packets must
        // be delivered whole (a lost tile is healed by periodic refresh instead).
        let media: MediaSendScheduler.FrameKind?
        switch packet.type {
        case .videoFrame: media = isKeyFrame ? .keyFrame : .dependent
        case .tileUpdate: media = .dependent
        default: media = nil
        }
        if data.count + FragmentHeader.size > maxPayloadSize {
            sendFragmented(data: data, on: connection, droppable: packet.type == .videoFrame,
                           media: media)
        } else {
            // Small packet, send directly with a "no fragment" header
            var noFragmentData = Data(capacity: FragmentHeader.size + data.count)
            let header = FragmentHeader(frameId: 0, fragmentIndex: 0, totalFragments: 1, payloadLength: UInt16(data.count))
            header.append(into: &noFragmentData)
            noFragmentData.append(data)
            
            if let media, let scheduler = scheduler() {
                scheduler.enqueue([noFragmentData], on: connection, kind: media)
                return
            }
            let packetType = packet.type // Capture for closure
            connection.send(content: noFragmentData, completion: .contentProcessed { [weak self] error in
                if let error = error {
                    self?.logger.error("UDP send error: \(error.localizedDescription)")
                    lcDebug("❌ UDPTransport: Send error for \(packetType): \(error.localizedDescription)")
                } else if packetType == .inputEvent {
                    lcDebug("✅ UDPTransport: Input packet sent successfully")
                }
            })
        }
    }
    
    /// Top bit of the wire frameId marks a frame as droppable (video). The
    /// receiver's drop-to-newest reassembly only discards droppable frames; the
    /// remaining 31 bits are the frame counter (wraps after ~414 days at 60fps).
    static let droppableFrameFlag: UInt32 = 0x8000_0000

    private func sendFragmented(data: Data, on connection: NWConnection, droppable: Bool, media: MediaSendScheduler.FrameKind?) {
        fragmentLock.lock()
        frameCounter &+= 1
        let frameId = (frameCounter & ~Self.droppableFrameFlag) | (droppable ? Self.droppableFrameFlag : 0)
        let currentMaxPayload = _maxPayloadSize
        fragmentLock.unlock()
        
        let payloadSize = currentMaxPayload - FragmentHeader.size
        let totalFragmentCount = (data.count + payloadSize - 1) / payloadSize

        // A droppable (video) frame whose data-fragment count exceeds the
        // receiver's cap is rejected at reassembly (the receiver guards against
        // totalFragments > maxTotalFragments), so the decoder never gets it.
        // Emitting it wastes the uplink and only adds congestion, and a keyframe
        // that never arrives stalls the stream ("connected but no video"). Drop
        // it here and signal the host to reduce encode load so the next keyframe
        // fits. Computed from the current payload size, so the threshold is
        // correct under both default and jumbo MTUs.
        guard totalFragmentCount <= Int(maxTotalFragments) else {
            if droppable {
                signalOverCapacity(fragments: totalFragmentCount, limit: Int(maxTotalFragments))
            }
            return
        }

        let totalFragments = UInt16(totalFragmentCount)

        var fragments: [Data] = []
        fragments.reserveCapacity(Int(totalFragments))
        for i in 0..<Int(totalFragments) {
            let start = i * payloadSize
            let end = min(start + payloadSize, data.count)
            let fragmentPayload = data[start..<end]
            
            let header = FragmentHeader(
                frameId: frameId,
                fragmentIndex: UInt16(i),
                totalFragments: totalFragments,
                payloadLength: UInt16(fragmentPayload.count)
            )
            
            var fragmentData = Data(capacity: FragmentHeader.size + fragmentPayload.count)
            header.append(into: &fragmentData)
            fragmentData.append(fragmentPayload)
            fragments.append(fragmentData)
        }

        // Optionally interleave two parity fragments after each block of data
        // fragments, so the receiver can recover up to two lost fragments per
        // block without a retransmit.
        var sendList = fragments
        if fecEnabled && droppable && totalFragments > 1 {
            sendList = []
            sendList.reserveCapacity(fragments.count + (fragments.count / fecBlockSize + 1) * 2)
            var index = 0
            var blockIndex: UInt16 = 0
            while index < fragments.count {
                let blockEnd = min(index + fecBlockSize, fragments.count)
                for j in index..<blockEnd { sendList.append(fragments[j]) }

                let parity = fecParity(of: data, fragmentRange: index..<blockEnd, payloadSize: payloadSize)
                let pHeader = FragmentHeader(
                    frameId: frameId,
                    fragmentIndex: Self.fecParityFlag | blockIndex,
                    totalFragments: totalFragments,
                    payloadLength: UInt16(parity.p.count)
                )
                var pData = Data(capacity: FragmentHeader.size + parity.p.count)
                pHeader.append(into: &pData)
                pData.append(parity.p)
                sendList.append(pData)

                let qHeader = FragmentHeader(
                    frameId: frameId,
                    fragmentIndex: Self.fecParityFlag | Self.fecQParityFlag | blockIndex,
                    totalFragments: totalFragments,
                    payloadLength: UInt16(parity.q.count)
                )
                var qData = Data(capacity: FragmentHeader.size + parity.q.count)
                qHeader.append(into: &qData)
                qData.append(parity.q)
                sendList.append(qData)

                index = blockEnd
                blockIndex += 1
            }
        }

        if let media, let scheduler = scheduler() {
            scheduler.enqueue(sendList, on: connection, kind: media)
            return
        }

        // Small frames go out immediately; pacing them would only add latency
        // and they are too small to overrun the link. Loopback always skips
        // pacing. Fast LAN skips it for ordinary frames but micro-paces very
        // large ones (keyframes): blasting a multi-MB keyframe as thousands of
        // back-to-back datagrams sheds fragments in the NIC/switch buffers
        // even on a clean 10GbE path, and one lost fragment makes the whole
        // keyframe undecodable (observed as a blank viewer window with endless
        // keyframe retries at high bitrate).
        let fastLAN = fastLANEnabled
        let smallEnoughToBlast = fastLAN
            ? sendList.count <= Self.fastLANPacedThreshold
            : totalFragments <= pacingFragmentThreshold
        if pacingBypassed || smallEnoughToBlast {
            self.sendBurst(sendList[...], on: connection)
            return
        }

        if fastLAN {
            // ~90 KB per burst / 250 µs gap ≈ 3 Gbps instantaneous ceiling,
            // fast enough that a 2 MB keyframe drains in ~6 ms but bounded so
            // buffers are never overrun. Batch size derives from the payload
            // size so jumbo frames get the same byte budget.
            let batch = max(8, Self.fastLANBatchBytes / currentMaxPayload)
            paceFragments(sendList, on: connection, frameId: frameId,
                          batchSize: batch, gapMicros: Self.fastLANGapMicros)
            return
        }

        // Resilient profile: drain in small bursts so the uplink isn't overrun.
        paceFragments(sendList, on: connection, frameId: frameId,
                      batchSize: pacingBatchSize, gapMicros: currentPacingGapMicros)
    }

    /// Hand a run of datagrams to Network.framework in one batch. `batch`
    /// lets the framework coalesce the enqueues into fewer trips through the
    /// socket layer, and `.idempotent` skips allocating and dispatching a
    /// completion closure per fragment. At 200+ Mbps that is tens of
    /// thousands of closures per second saved on the send path; a failed
    /// datagram is indistinguishable from a lost one anyway, and the receiver
    /// drives recovery.
    private func sendBurst(_ fragments: ArraySlice<Data>, on connection: NWConnection) {
        tuningLock.lock()
        let observe = collectSendDiagnostics
        if observe { diagnostics.datagrams += fragments.count }
        tuningLock.unlock()
        connection.batch {
            for fragment in fragments {
                if observe {
                    connection.send(content: fragment, completion: .contentProcessed { [weak self] error in
                        guard error != nil, let self else { return }
                        self.tuningLock.lock()
                        self.diagnostics.localSendFailures += 1
                        self.tuningLock.unlock()
                    })
                } else {
                    connection.send(content: fragment, completion: .idempotent)
                }
            }
        }
    }

    /// Fast LAN micro-pacing constants. Frames at or below the threshold are
    /// sent unpaced (lowest latency); larger frames drain in byte-budgeted
    /// bursts. 256 fragments ≈ 350 KB at the default payload size, comfortably
    /// above any P-frame at 150-400 Mbps, so only keyframes are paced.
    private static let fastLANPacedThreshold = 256
    private static let fastLANGapMicros = 250
    private static let fastLANBatchBytes = 90_000

    /// Notify the host that a video frame exceeded the receiver's fragment cap,
    /// rate-limited so a run of oversized keyframes produces at most a few
    /// signals per second. Runs on the send queue.
    private func signalOverCapacity(fragments: Int, limit: Int) {
        overCapacityLock.lock()
        let now = Date()
        let shouldSignal = now.timeIntervalSince(lastOverCapacitySignal) >= Self.overCapacityMinInterval
        if shouldSignal { lastOverCapacitySignal = now }
        overCapacityLock.unlock()
        guard shouldSignal else { return }
        logger.warning("⚠️ Dropped over-capacity video frame: \(fragments) fragments > limit \(limit). Signalling host to reduce encode load.")
        delegate?.udpTransportFrameExceededCapacity(self, fragments: fragments, limit: limit)
    }

    /// Number of fragments recovered via FEC since the last call; resets the
    /// counter. Read once per second by the client for the stats HUD.
    func takeFECRecovered() -> Int {
        fragmentLock.lock(); defer { fragmentLock.unlock() }
        let v = _fecRecovered
        _fecRecovered = 0
        return v
    }

    /// P/Q parity of the given data fragments (each zero-padded to
    /// `payloadSize`), forming the FEC payloads for one block.
    private func fecParity(of data: Data, fragmentRange: Range<Int>, payloadSize: Int) -> (p: Data, q: Data) {
        var pParity = [UInt8](repeating: 0, count: payloadSize)
        var qParity = [UInt8](repeating: 0, count: payloadSize)
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = buf.count
            for i in fragmentRange {
                let start = i * payloadSize
                guard start < count else { continue }
                let end = min(start + payloadSize, count)
                let coefficient = UInt8((i - fragmentRange.lowerBound) + 1)
                var k = 0
                var p = start
                while p < end {
                    let byte = base[p]
                    pParity[k] ^= byte
                    qParity[k] ^= Self.gfMul(coefficient, byte)
                    k += 1
                    p += 1
                }
            }
        }
        return (Data(pParity), Data(qParity))
    }
    
    /// Drain a frame's fragments in bursts separated by a short gap, keeping
    /// the instantaneous send rate under the link's capacity so the burst
    /// isn't partially dropped. Burst size and gap come from the caller so the
    /// resilient (Wi-Fi) and Fast LAN profiles can pace at very different
    /// rates. Runs on `paceQueue` off the send queue.
    private func paceFragments(_ fragments: [Data], on connection: NWConnection, frameId: UInt32,
                               batchSize: Int, gapMicros: Int) {
        let total = fragments.count
        let gap = DispatchTimeInterval.microseconds(gapMicros)
        
        func drain(from start: Int) {
            let end = min(start + batchSize, total)
            self.sendBurst(fragments[start..<end], on: connection)
            if end < total {
                paceQueue.asyncAfter(deadline: .now() + gap) { drain(from: end) }
            } else {
                logger.debug("Paced \(total) fragments for frame \(frameId)")
            }
        }
        
        paceQueue.async { drain(from: 0) }
    }
    
    func send(packet: LocalCastPacket, to endpoint: NWEndpoint, forcePlaintext: Bool = false, isKeyFrame: Bool = false) {
        let endpointKey = describeEndpoint(endpoint)
        
        // Verbose logging for input events
        if packet.type == .inputEvent {
            lcDebug("📡 UDPTransport.send(to:): Sending INPUT to \(endpointKey)")
        }
        
        connectionsLock.lock()
        // First check if we have an incoming connection from this endpoint (prefer this for replies)
        if let incomingConn = incomingConnections[endpointKey] {
            connectionsLock.unlock()
            if packet.type == .inputEvent {
                lcDebug("   Using INCOMING connection, state: \(incomingConn.state)")
            }
            send(packet: packet, on: incomingConn, forcePlaintext: forcePlaintext, isKeyFrame: isKeyFrame)
            return
        }
        
        // Otherwise use or create outgoing connection
        var connection: NWConnection
        var isNewConnection = false
        if let existing = connections[endpointKey] {
            connection = existing
            connectionsLock.unlock()
            if packet.type == .inputEvent {
                lcDebug("   Using EXISTING outgoing connection, state: \(connection.state)")
            }
        } else {
            connectionsLock.unlock()
            isNewConnection = true
            
            let params = configuredUDPParameters()
            #if os(iOS)
            guard MobileLAN.bind(params, to: endpoint) else { return }
            #else
            guard let route = MetalTrust.shared.current,
                  let peer = ClipboardBulkPeerAddress.hostString(from: endpoint), route.allows(peer) else { return }
            route.bind(params, listener: false)
            #endif
            connection = NWConnection(to: endpoint, using: params)
            setupOutgoingConnection(connection, endpointKey: endpointKey)
            
            connectionsLock.lock()
            connections[endpointKey] = connection
            connectionsLock.unlock()
            
            if packet.type == .inputEvent {
                lcDebug("   Created NEW outgoing connection, state: \(connection.state)")
            }
        }
        
        // For input events on new connections, wait briefly for connection to be ready
        if packet.type == .inputEvent && isNewConnection {
            // Give the connection a moment to establish
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [weak self] in
                if packet.type == .inputEvent {
                    lcDebug("   Delayed send, connection state now: \(connection.state)")
                }
                self?.send(packet: packet, on: connection, forcePlaintext: forcePlaintext, isKeyFrame: isKeyFrame)
            }
        } else {
            send(packet: packet, on: connection, forcePlaintext: forcePlaintext, isKeyFrame: isKeyFrame)
        }
    }
    
    private func setupOutgoingConnection(_ connection: NWConnection, endpointKey: String) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receive(on: connection, endpointKey: endpointKey)
            case .failed(let error):
                // Evict the dead connection so the next send creates a fresh
                // one. Leaving it cached sent every subsequent heartbeat, auth
                // retry, and keyframe request into a black hole (with the
                // receive loop dead too), which is what made reconnect
                // attempts against a restarted host fail permanently.
                self?.logger.error("UDP outgoing connection failed: \(error.localizedDescription) — evicting \(endpointKey)")
                connection.cancel()
                self?.removeOutgoingConnection(connection, endpointKey: endpointKey)
            case .cancelled:
                self?.removeOutgoingConnection(connection, endpointKey: endpointKey)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Remove a specific outgoing connection. Identity-checked so a stale
    /// handler firing after a replacement was cached cannot evict the healthy
    /// replacement, and scoped to `connections` so a live incoming connection
    /// from the same endpoint is untouched.
    private func removeOutgoingConnection(_ connection: NWConnection, endpointKey: String) {
        connectionsLock.lock()
        if connections[endpointKey] === connection {
            connections.removeValue(forKey: endpointKey)
        }
        connectionsLock.unlock()
    }
    
    private func receive(on connection: NWConnection, endpointKey: String) {
        connection.receiveMessage { [weak self] data, context, isComplete, error in
            guard let self = self else { return }
            
            if let data = data {
                self.handleReceivedData(data, from: connection.endpoint)
            }
            
            if error == nil && connection.state == .ready {
                self.receive(on: connection, endpointKey: endpointKey)
            }
        }
    }
    
    /// Decrypt, parse and hand a complete (unfragmented) datagram to the delegate.
    private func deliverUnfragmented(_ data: Data, count: Int, from endpoint: NWEndpoint) {
        guard let (packet, wasAuthenticated) = decryptAndParse(data) else {
            lcDebug("⚠️ UDPTransport: Could not parse packet (\(data.count) bytes)")
            return
        }
        if packet.type != .videoFrame {
            lcDebug("📨 UDPTransport: Received \(packet.type) packet #\(count), payload: \(packet.payload.count) bytes")
        }
        if packet.type == .inputEvent {
            lcDebug("🎮 UDPTransport: *** INPUT EVENT RECEIVED *** from \(describeEndpoint(endpoint))")
        }
        delegate?.udpTransport(self, didReceivePacket: packet, wasAuthenticated: wasAuthenticated, from: endpoint)
    }

    /// Validate one fragment against its frame and park it in the reassembly
    /// buffers, attempting FEC recovery on its block. Returns false when the
    /// fragment is rejected. Must be called with `fragmentLock` held.
    ///
    /// A fragment must index inside the frame it claims to belong to: a data
    /// index at or past totalFragments would still count toward completion, so
    /// a frame could "complete" with a real fragment missing and hand the
    /// decoder (keyless sessions) a corrupted access unit. A fragment whose
    /// totalFragments disagrees with the frame as first seen is stale or forged.
    private func storeFragmentLocked(_ header: FragmentHeader, payload: Data.SubSequence,
                                     realFrameId: UInt32, droppable: Bool) -> Bool {
        let isParity = (header.fragmentIndex & Self.fecParityFlag) != 0
        let blockCount = (Int(header.totalFragments) + fecBlockSize - 1) / fecBlockSize
        let blockIndex = header.fragmentIndex & ~(Self.fecParityFlag | Self.fecQParityFlag)
        if isParity ? Int(blockIndex) >= blockCount : header.fragmentIndex >= header.totalFragments {
            return false
        }

        // header.totalFragments is the data fragment count, carried on both
        // data and parity fragments.
        if fragmentBuffers[realFrameId] == nil {
            fragmentBuffers[realFrameId] = [:]
            fragmentCounts[realFrameId] = header.totalFragments
            frameDroppable[realFrameId] = droppable
        } else if fragmentCounts[realFrameId] != header.totalFragments || frameDroppable[realFrameId] != droppable {
            return false
        }

        // A parity fragment goes into a separate buffer so it never counts
        // toward frame completion; a data fragment is stored normally. Either
        // way, FEC recovery on the affected block can fill in missing data.
        if isParity {
            let isQParity = (header.fragmentIndex & Self.fecQParityFlag) != 0
            if isQParity {
                if qParityBuffers[realFrameId] == nil { qParityBuffers[realFrameId] = [:] }
                if let existing = qParityBuffers[realFrameId]?[blockIndex] { return existing == payload }
                bufferedFragmentBytes += payload.count
                qParityBuffers[realFrameId]?[blockIndex] = Data(payload)
            } else {
                if parityBuffers[realFrameId] == nil { parityBuffers[realFrameId] = [:] }
                if let existing = parityBuffers[realFrameId]?[blockIndex] { return existing == payload }
                bufferedFragmentBytes += payload.count
                parityBuffers[realFrameId]?[blockIndex] = Data(payload)
            }
            recoverBlock(realFrameId, blockIndex: blockIndex, totalFragments: Int(header.totalFragments))
        } else {
            if let existing = fragmentBuffers[realFrameId]?[header.fragmentIndex] { return existing == payload }
            bufferedFragmentBytes += payload.count
            fragmentBuffers[realFrameId]?[header.fragmentIndex] = Data(payload)
            recoverBlock(realFrameId, blockIndex: header.fragmentIndex / UInt16(fecBlockSize), totalFragments: Int(header.totalFragments))
        }
        return true
    }

    private func handleReceivedData(_ data: Data, from endpoint: NWEndpoint) {
        statsLock.lock()
        _receiveCount += 1
        let count = _receiveCount
        statsLock.unlock()
        
        if count <= 10 || count % 500 == 0 {
            lcDebug("📨 UDPTransport: handleReceivedData #\(count), \(data.count) bytes from \(describeEndpoint(endpoint))")
        }
        
        // Parse fragment header. A payload without one is a raw packet from an
        // older build.
        guard let header = FragmentHeader.deserialize(data) else {
            deliverUnfragmented(data, count: count, from: endpoint)
            return
        }
        
        let payload = data.dropFirst(FragmentHeader.size)
        guard !payload.isEmpty, payload.count == Int(header.payloadLength),
              payload.count <= Self.jumboPayloadSize - FragmentHeader.size else { return }

        // Single fragment (no reassembly needed)
        if header.totalFragments == 1 {
            guard header.fragmentIndex == 0 else { return }
            deliverUnfragmented(Data(payload), count: count, from: endpoint)
            return
        }
        
        // Multi-fragment: store and reassemble
        fragmentLock.lock()
        
        // Reject obviously bogus fragment counts (DoS protection)
        guard header.totalFragments > 0 && header.totalFragments <= maxTotalFragments else {
            fragmentLock.unlock()
            if header.totalFragments > maxTotalFragments {
                logger.warning("⚠️ Frame \(header.frameId) has \(header.totalFragments) fragments (limit: \(self.maxTotalFragments)) — dropped. Frame too large for UDP transport.")
            }
            return
        }
        
        // The top frameId bit marks a droppable (video) frame; the low 31 bits
        // are the real id. Drop-to-newest only applies to droppable frames so
        // tiles (and other reliable packets) are never discarded as "stale".
        let droppable = (header.frameId & Self.droppableFrameFlag) != 0
        let realFrameId = header.frameId & ~Self.droppableFrameFlag

        // Sender-restart (epoch) detection. A restarted host's frame counter
        // begins again at 1. On keyed sessions the re-auth key change already
        // resets reassembly, but keyless sessions get no such signal, and
        // without this every frame of the new session would be rejected as
        // ancient. A genuine straggler trails the newest frame by at most the
        // in-flight window, so a frame this far behind can only be a new epoch.
        if droppable,
           highestFrameId > Self.epochJumpThreshold,
           realFrameId + Self.epochJumpThreshold < highestFrameId {
            logger.info("🔄 Frame counter jumped backward (\(realFrameId) << \(self.highestFrameId)) — sender restarted, adopting new epoch")
            resetReassemblyStateLocked()
            highestFrameId = realFrameId
        }

        // Drop-to-newest: a droppable frame that fell behind the newest by more
        // than the in-flight window will never complete (its siblings were
        // pruned), so ignore a late fragment instead of resurrecting it.
        if dropToNewestEnabled, droppable,
           highestFrameId > inFlightFrameWindow,
           realFrameId < highestFrameId - inFlightFrameWindow {
            fragmentLock.unlock()
            return
        }

        guard storeFragmentLocked(header, payload: payload, realFrameId: realFrameId, droppable: droppable) else {
            fragmentLock.unlock()
            return
        }

        if droppable, realFrameId > highestFrameId {
            highestFrameId = realFrameId
        }

        // Prune droppable frames that fell behind the newest. A pruned-but-
        // incomplete frame is a lost frame worth signalling for recovery. Tiles
        // (non-droppable) are kept; a lost tile is healed by periodic refresh.
        var lostIncomplete = false
        if dropToNewestEnabled, highestFrameId > inFlightFrameWindow {
            let cutoff = highestFrameId - inFlightFrameWindow
            for (fid, frags) in fragmentBuffers where fid < cutoff && (frameDroppable[fid] ?? true) {
                if frags.count < Int(fragmentCounts[fid] ?? 0) { lostIncomplete = true }
                dropFrameLocked(fid)
            }
        }

        // Memory backstop (covers never-completing tiles and the drop-to-newest
        // off case): evict the oldest buffered frame while over either cap.
        // Never evict the frame we are about to test for completion.
        while fragmentBuffers.count > maxBufferedFrames || bufferedFragmentBytes > maxBufferedBytes,
              let oldest = fragmentBuffers.keys.filter({ $0 != realFrameId }).min() {
            dropFrameLocked(oldest)
        }
        
        // Check if we have all fragments
        let received = fragmentBuffers[realFrameId]?.count ?? 0
        let total = Int(fragmentCounts[realFrameId] ?? 0)
        
        if total > 0, received == total {
            // Take the fragments out under the lock, but do the multi-megabyte
            // concatenation after releasing it. Growing an unreserved Data by
            // repeated append while holding fragmentLock stalled every other
            // incoming fragment for the duration of a keyframe reassembly.
            let fragments = fragmentBuffers[realFrameId] ?? [:]
            dropFrameLocked(realFrameId)
            fragmentLock.unlock()

            var fullData = Data(capacity: fragments.values.reduce(0) { $0 + $1.count })
            for i in 0..<UInt16(total) {
                if let fragmentData = fragments[i] {
                    fullData.append(fragmentData)
                }
            }
            
            // Parse and deliver (decrypt if needed)
            if let (packet, wasAuthenticated) = decryptAndParse(fullData) {
                logger.debug("Reassembled frame \(realFrameId): \(fullData.count) bytes from \(total) fragments")
                delegate?.udpTransport(self, didReceivePacket: packet, wasAuthenticated: wasAuthenticated, from: endpoint)
            }
        } else {
            fragmentLock.unlock()
        }

        if lostIncomplete {
            delegate?.udpTransportDidLoseFrames(self)
        }
    }
    
    /// Reconstruct up to two missing data fragments in `blockIndex` from P/Q
    /// parity. Must be called with `fragmentLock` held. We still skip the
    /// frame's last (short) fragment because its exact payload length is not in
    /// the frame metadata; all earlier fragments are full-sized.
    private func recoverBlock(_ frameId: UInt32, blockIndex: UInt16, totalFragments: Int) {
        guard totalFragments > 0,
              let pParity = parityBuffers[frameId]?[blockIndex],
              var frags = fragmentBuffers[frameId] else { return }

        let blockStart = Int(blockIndex) * fecBlockSize
        guard blockStart < totalFragments else { return }
        let blockEnd = min(blockStart + fecBlockSize, totalFragments)
        let lastFrameIndex = totalFragments - 1

        // The P parity is always padded to the sender's payload size, so its
        // length is the exact reference even when host and client run different
        // MTUs (e.g. a jumbo host and a default-payload client).
        let payloadSize = pParity.count

        var missing: [Int] = []
        for i in blockStart..<blockEnd where frags[UInt16(i)] == nil {
            missing.append(i)
        }
        guard !missing.isEmpty else { return }
        guard missing.count <= 2 else { return }
        guard !missing.contains(lastFrameIndex) else { return }

        if missing.count == 1 {
            var recovered = [UInt8](repeating: 0, count: payloadSize)
            pParity.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                for k in 0..<min(b.count, payloadSize) { recovered[k] ^= b[k] }
            }
            for i in blockStart..<blockEnd where i != missing[0] {
                guard let frag = frags[UInt16(i)] else { return }
                xorInto(&recovered, fragment: frag, payloadSize: payloadSize)
            }
            frags[UInt16(missing[0])] = Data(recovered)
            fragmentBuffers[frameId] = frags
            bufferedFragmentBytes += payloadSize
            _fecRecovered += 1
            return
        }

        guard let qParity = qParityBuffers[frameId]?[blockIndex] else { return }
        let missingA = missing[0]
        let missingB = missing[1]
        let coeffA = UInt8((missingA - blockStart) + 1)
        let coeffB = UInt8((missingB - blockStart) + 1)
        let denom = coeffA ^ coeffB
        guard denom != 0 else { return }
        let invDenom = Self.gfInv(denom)

        var pSyndrome = [UInt8](repeating: 0, count: payloadSize)
        var qSyndrome = [UInt8](repeating: 0, count: payloadSize)
        pParity.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            for k in 0..<min(b.count, payloadSize) { pSyndrome[k] ^= b[k] }
        }
        qParity.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            for k in 0..<min(b.count, payloadSize) { qSyndrome[k] ^= b[k] }
        }
        for i in blockStart..<blockEnd where i != missingA && i != missingB {
            guard let frag = frags[UInt16(i)] else { return }
            let coeff = UInt8((i - blockStart) + 1)
            frag.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                let n = min(b.count, payloadSize)
                for k in 0..<n {
                    let byte = b[k]
                    pSyndrome[k] ^= byte
                    qSyndrome[k] ^= Self.gfMul(coeff, byte)
                }
            }
        }

        var recoveredA = [UInt8](repeating: 0, count: payloadSize)
        var recoveredB = [UInt8](repeating: 0, count: payloadSize)
        for k in 0..<payloadSize {
            let rhs = qSyndrome[k] ^ Self.gfMul(coeffB, pSyndrome[k])
            let a = Self.gfMul(rhs, invDenom)
            recoveredA[k] = a
            recoveredB[k] = pSyndrome[k] ^ a
        }

        frags[UInt16(missingA)] = Data(recoveredA)
        frags[UInt16(missingB)] = Data(recoveredB)
        fragmentBuffers[frameId] = frags
        bufferedFragmentBytes += 2 * payloadSize
        _fecRecovered += 2
    }

    private func xorInto(_ target: inout [UInt8], fragment: Data, payloadSize: Int) {
        fragment.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            for k in 0..<min(b.count, payloadSize) { target[k] ^= b[k] }
        }
    }

    /// GF(256) multiply with primitive polynomial 0x11d (represented as 0x1d
    /// after the high bit is shifted out).
    private static func gfMul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var a = a
        var b = b
        var p: UInt8 = 0
        for _ in 0..<8 {
            if (b & 1) != 0 { p ^= a }
            let hi = (a & 0x80) != 0
            a <<= 1
            if hi { a ^= 0x1d }
            b >>= 1
        }
        return p
    }

    /// Precomputed GF(256) inverses. The naive a^254 computation cost 254
    /// multiplications per recovered FEC block on the receive queue; this is
    /// a 256-byte table built once.
    private static let gfInverseTable: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for a in 1...255 {
            var result: UInt8 = 1
            for _ in 0..<254 {
                result = gfMul(result, UInt8(a))
            }
            table[a] = result
        }
        return table
    }()

    private static func gfInv(_ a: UInt8) -> UInt8 {
        gfInverseTable[Int(a)]
    }

    /// Strip the encryption/plaintext prefix and decrypt if needed, then parse.
    /// `wasAuthenticated` is true only when the packet was decrypted under the
    /// session key. Once a session key is established, plaintext is rejected;
    /// plaintext is accepted only before key establishment (the auth handshake
    /// phase, or sessions that never set a key).
    private func decryptAndParse(_ data: Data) -> (packet: LocalCastPacket, wasAuthenticated: Bool)? {
        guard !data.isEmpty else { return nil }
        let key = sessionKey
        
        if data[0] == SessionCrypto.encryptedFlag {
            // Encrypted payload — need session key
            guard let key = key else {
                logger.warning("Received encrypted packet but no session key set")
                return nil
            }
            guard let decrypted = SessionCrypto.decrypt(data, using: key) else {
                logger.warning("Failed to decrypt packet (\(data.count) bytes)")
                return nil
            }
            guard let packet = LocalCastPacket.deserialize(decrypted) else { return nil }
            return (packet, true)
        }
        
        guard key == nil else {
            logger.warning("Rejected non-encrypted packet after session key establishment")
            return nil
        }
        guard data[0] == SessionCrypto.plaintextFlag,
              let unwrapped = SessionCrypto.unwrapPlaintext(data),
              let packet = LocalCastPacket.deserialize(unwrapped) else { return nil }
        return (packet, false)
    }
    
    private func removeConnection(endpointKey: String) {
        connectionsLock.lock()
        connections.removeValue(forKey: endpointKey)
        incomingConnections.removeValue(forKey: endpointKey)
        connectionsLock.unlock()
    }
    
    private func describeEndpoint(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, let port):
            return "\(host):\(port)"
        default:
            return "\(endpoint)"
        }
    }
}
