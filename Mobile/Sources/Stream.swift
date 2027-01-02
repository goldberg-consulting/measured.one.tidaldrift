import Foundation
import Network
import CoreVideo
import Combine
import Security

enum Credentials {
    private static func query(_ address: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "TidalDrift.Mobile.Metal",
         kSecAttrAccount as String: address]
    }
    static func read(_ address: String) -> String? {
        var q = query(address)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func forget(_ address: String) {
        SecItemDelete(query(address) as CFDictionary)
    }
    static func save(_ password: String, for address: String) -> Bool {
        let q = query(address)
        let attrs: [String: Any] = [kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let result = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if result == errSecItemNotFound {
            return SecItemAdd(q.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
        }
        return result == errSecSuccess
    }
}

struct ScreenShareCredential: Codable, Equatable {
    let username: String
    let password: String
}

/// Keychain storage for Screen Sharing (VNC / ARD) credentials, isolated from Metal credentials.
enum ScreenShareCredentials {
    private static let service = "TidalDrift.Mobile.ScreenSharing"

    private static func accountKey(address: String, port: UInt16) -> String {
        port == 5900 ? address : "\(address):\(port)"
    }

    private static func query(address: String, port: UInt16) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey(address: address, port: port)
        ]
    }

    static func read(address: String, port: UInt16 = 5900) -> ScreenShareCredential? {
        var q = query(address: address, port: port)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let decoded = try? JSONDecoder().decode(ScreenShareCredential.self, from: data) else {
            return nil
        }
        return decoded
    }

    static func forget(address: String, port: UInt16 = 5900) {
        SecItemDelete(query(address: address, port: port) as CFDictionary)
    }

    static func save(_ credential: ScreenShareCredential, address: String, port: UInt16 = 5900) -> Bool {
        guard let encoded = try? JSONEncoder().encode(credential) else { return false }
        let q = query(address: address, port: port)
        let attrs: [String: Any] = [
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let result = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if result == errSecItemNotFound {
            return SecItemAdd(q.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
        }
        return result == errSecSuccess
    }
}

struct StreamStats: Equatable {
    enum Quality: String {
        case excellent = "Excellent"
        case good = "Good"
        case fair = "Fair"
        case poor = "Poor"
    }

    var latencyMs: Double = 0
    var bitrateMbps: Double = 0
    var fps: Double = 0
    var resolutionWidth: Int = 0
    var resolutionHeight: Int = 0
    var droppedPerSec: Int = 0
    var viaVPN: Bool = false

    var resolutionLabel: String {
        guard resolutionWidth > 0, resolutionHeight > 0 else { return "—" }
        return "\(resolutionWidth)×\(resolutionHeight)"
    }

    var quality: Quality {
        if droppedPerSec >= 4 || latencyMs >= 120 { return .poor }
        if droppedPerSec >= 1 || latencyMs >= 50 { return .fair }
        if latencyMs >= 20 { return .good }
        return .excellent
    }
}

/// Shared observable base class for both LocalCast and Screen Sharing sessions.
class RemoteSession: ObservableObject {
    @Published var status = "Connecting…"
    @Published var failed = false
    @Published var control = false
    @Published var live = false
    @Published var isReconnecting = false
    @Published var authFailed = false
    @Published var serverName: String? = nil
    @Published var viaVPN = false
    @Published var warning: String?
    @Published var stats = StreamStats()

    let frames = FrameStore()
    let address: String
    let port: UInt16
    let hostName: String
    let mode: ConnectionMode
    /// Kept after the session ends so retries from its failure screen use the same route.
    let routeChoice: MobileLAN.RouteChoice

    init(address: String, port: UInt16, hostName: String, mode: ConnectionMode,
         routeChoice: MobileLAN.RouteChoice = .automatic) {
        self.routeChoice = routeChoice
        self.address = address
        self.port = port
        self.hostName = hostName
        self.mode = mode
    }

    func clampedNormalized(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(point.x, 0), 1),
            y: min(max(point.y, 0), 1)
        )
    }

    func start() {}
    func stop() {}
    func requestPicture() {}
    func setInputPaused(_ paused: Bool) {}
    func keyEvent(_ key: MacKey, down: Bool) {}
    func typeKeys(_ keys: [MacKey]) {}
    @discardableResult
    func typeText(_ text: String, modifiers: UInt64) -> Bool {
        guard let keys = MacKey.translate(text, modifiers: modifiers) else { return false }
        typeKeys(keys)
        return true
    }
    func moveMouse(to point: CGPoint) {}
    func mouseDown(at point: CGPoint, right: Bool) {}
    func mouseUp(at point: CGPoint, right: Bool) {}
    func click(_ point: CGPoint, right: Bool) {}
    func scroll(
        deltaX: Double,
        deltaY: Double,
        at point: CGPoint,
        precise: Bool = true,
        phase scrollPhase: UInt8 = Pairing.ScrollPhase.none
    ) {}
}

final class Stream: RemoteSession, UDPTransportDelegate, VideoDecoderDelegate {
    private let endpoint: NWEndpoint
    private let transport = UDPTransport()
    private let decoder = VideoDecoder()
    private let worker = DispatchQueue(label: "TidalDrift.mobile.session", qos: .userInteractive)
    private lazy var buffer = MediaReorderBuffer(queue: worker) { [weak self] packet, gap in
        guard let self, self.phase == .watching else { return }
        if gap {
            self.decoder.awaitRandomAccess()
            self.picture.invalidatePicture()
            self.updateReconnecting(at: Date())
            if packet.type != .videoFrame || !VideoAccessUnit.startsPictureSequence(packet.payload) {
                self.recover()
            }
        }
        if packet.type == .videoFrame {
            self.receivedBytes += packet.payload.count
            self.decoder.decode(packet.payload, sequence: packet.sequenceNumber)
        } else {
            self.sendMediaFeedback()
            self.recover()
        }
    }
    private enum Phase { case idle, challenge, proof, watching, ended }
    private var phase = Phase.idle
    private var password: String
    private let remember: Bool
    private var pairing = Pairing()
    private var proof = Data()
    private var proofStartedAt = 0.0
    private var sequence: UInt32 = 0
    private var connectingSince = 0.0
    private var waitingForPictureSince = Date.distantPast
    private var sentCodecFallback = false
    private var showingWakeStatus = false
    private var lastConnectError: String?
    private var lastCaptureIssue: String?
    private var lastReply = Date()
    private var lastRequest = Date.distantPast
    private var picture = LocalCastPictureLiveness()
    private var hostAllowsInput = false
    private var inputPaused = false
    private var reconnecting = false
    private var heldKeys = LocalCastHeldKeys()
    private var heldButtons: Set<Bool> = []
    private var openScroll: (anchor: CGPoint, precise: Bool)?
    private var lastPointer = CGPoint.zero
    private var decodedSequence: UInt32?
    private var losses = 0
    private var receivedBytes = 0
    private var decodedFrames = 0
    private var frameWidth = 0
    private var frameHeight = 0
    private var lastStats = 0.0
    private var rttMilliseconds = 0.0
    private var timer: DispatchSourceTimer?
    private var lanOverrideToken: MobileLAN.LANOverrideToken?
    private var routeMonitor: MobileLAN.RouteMonitor?
    private var routeKind: MobileLAN.Route.Kind = .lan
    private var vpnSource: String?

    init(address: String, hostName: String = "Mac", password: String, remember: Bool, routeChoice: MobileLAN.RouteChoice) {
        self.password = password
        self.remember = remember
        self.endpoint = .hostPort(host: .init(address), port: 5904)
        super.init(address: address, port: 5904, hostName: hostName, mode: .metal, routeChoice: routeChoice)
    }

    deinit {
        if let token = lanOverrideToken {
            MobileLAN.endLANOverride(token)
        }
    }

    override func start() {
        worker.async { [self] in
            guard phase == .idle else { return }
            let route: MobileLAN.Route
            switch routeChoice.startSession(for: address) {
            case .ready(let selected, let token):
                route = selected
                lanOverrideToken = token
            case .unavailable(let reason):
                end(reason)
                return
            }
            routeMonitor = MobileLAN.RouteMonitor(initialRoute: route)
            routeKind = route.kind
            vpnSource = route.kind == .vpn ? route.source : nil
            DispatchQueue.main.async {
                self.viaVPN = route.kind == .vpn
                self.status = route.kind == .vpn ? "Connecting over VPN…" : "Connecting…"
            }
            transport.delegate = self
            decoder.delegate = self
            decoder.onError = { [weak self] _ in
                self?.worker.async { [weak self] in
                    guard let self, self.phase == .watching else { return }
                    self.picture.invalidatePicture()
                    self.updateReconnecting(at: Date())
                    self.recover()
                }
            }
            phase = .challenge
            connectingSince = ProcessInfo.processInfo.systemUptime
            let clock = DispatchSource.makeTimerSource(queue: worker)
            clock.setEventHandler { [weak self] in self?.tick() }
            clock.schedule(deadline: .now(), repeating: 1)
            timer = clock
            clock.resume()
        }
    }

    private func tick() {
        if let reason = routeMonitor?.check(for: address, preferLAN: routeChoice.prefersLAN) {
            end(reason)
            return
        }
        if phase == .watching {
            let wallTime = Date()
            guard wallTime.timeIntervalSince(lastReply) < 9 else { end("The Mac stopped responding."); return }
            send(.heartbeat)
            sendMediaFeedback()
            let now = ProcessInfo.processInfo.systemUptime
            let interval = max(0.001, now - lastStats)
            let bitrateMbps = Double(receivedBytes) * 8 / interval / 1_000_000
            let fps = Double(decodedFrames) / interval
            let snapshot = StreamStats(
                latencyMs: rttMilliseconds,
                bitrateMbps: bitrateMbps,
                fps: fps,
                resolutionWidth: frameWidth,
                resolutionHeight: frameHeight,
                droppedPerSec: losses,
                viaVPN: routeKind == .vpn
            )
            let telemetry = LocalCastClientTelemetry(droppedPerSec: losses,
                fecRecoveredPerSec: transport.takeFECRecovered(), latencyMs: rttMilliseconds,
                bufferDepth: 0, bitrateMbps: bitrateMbps)
            if let payload = try? JSONEncoder().encode(telemetry) { send(.stats, payload) }
            receivedBytes = 0
            decodedFrames = 0
            losses = 0
            lastStats = now
            DispatchQueue.main.async { self.stats = snapshot }
            if !picture.hasPicture {
                let waiting = wallTime.timeIntervalSince(waitingForPictureSince)
                if waiting >= 5, !sentCodecFallback {
                    sentCodecFallback = true
                    send(.requestH264)
                }
            }
            updateReconnecting(at: wallTime)
            switch picture.check(at: wallTime, waitingSince: waitingForPictureSince) {
            case .wait: break
            case .request: recover()
            case .expired:
                let fallback = picture.hasPicture
                    ? "The picture stopped updating. Check the Mac’s network connection and reconnect."
                    : "No picture. Check Screen Recording permission on the Mac and try H.264."
                end(lastCaptureIssue ?? fallback)
            }
            return
        }

        let uptime = ProcessInfo.processInfo.systemUptime
        switch SessionLiveness.localCastConnection(after: uptime - connectingSince) {
        case .timedOut:
            let detail = lastConnectError.map { " Last network error: \($0)" } ?? ""
            if routeKind == .vpn {
                let subnetHint = vpnSource.flatMap(MobileLAN.suggestedSubnetCIDR(for:)) ?? "your VPN subnet"
                end("No authenticated reply over VPN. Verify your Mac’s home IP, enable LocalCast hosting, and add \(subnetHint) under Trusted Networks in TidalDrift → Settings → Security." + detail)
            } else {
                end("No authenticated reply. Check Local Network permission, trust this LAN on your Mac and enable LocalCast hosting." + detail)
            }
            return
        case .waking:
            if !showingWakeStatus {
                showingWakeStatus = true
                DispatchQueue.main.async { self.status = "Waking your Mac…" }
            }
        case .connecting: break
        }

        // As in the Mac client, abandon an unconfirmed attempt before the
        // host's challenge expires. This does not extend the overall deadline.
        if phase == .proof, uptime - proofStartedAt >= SessionLiveness.localCastProofTimeout {
            transport.sessionKey = nil
            proof.removeAll()
            pairing = Pairing()
            phase = .challenge
        }
        if phase == .challenge {
            send(.authRequest, pairing.request)
        } else if phase == .proof {
            send(.authComplete, proof, plain: true)
            // If all authSuccess datagrams were lost after the host installed
            // our session key, an encrypted heartbeat pong still proves auth.
            send(.heartbeat)
        }
    }

    private func sendMediaFeedback() {
        guard phase == .watching else { return }
        send(.mediaFeedback, ViewerMediaFeedback(acceptsTiles: false, decodedSequence: decodedSequence).payload)
    }

    private func send(_ type: LocalCastPacket.PacketType, _ data: Data = Data(), plain: Bool = false) {
        sequence &+= 1
        let packet = LocalCastPacket(type: type, sequenceNumber: sequence,
                                     timestamp: Date().timeIntervalSince1970, payload: data)
        transport.send(packet: packet, to: endpoint, forcePlaintext: plain)
    }

    func udpTransport(_ transport: UDPTransport, didFailToConnect endpoint: NWEndpoint, message: String) {
        guard endpoint == self.endpoint else { return }
        worker.async { [weak self] in
            guard let self, self.phase == .challenge || self.phase == .proof else { return }
            // UDP failures can be transient while the Mac wakes. The next
            // handshake tick gets a new socket; loss of the route still ends.
            self.lastConnectError = message
        }
    }

    func udpTransport(_ transport: UDPTransport, didReceivePacket packet: LocalCastPacket,
                      wasAuthenticated: Bool, from source: NWEndpoint) {
        guard source == endpoint else { return }
        worker.async { [weak self] in self?.receive(packet, secure: wasAuthenticated) }
    }

    private func completeAuthentication() {
        phase = .watching
        lastReply = Date()
        waitingForPictureSince = lastReply
        if remember && !Credentials.save(password, for: address) {
            DispatchQueue.main.async { self.warning = "Password could not be saved." }
        }
        password = ""
        proof.removeAll()
        DispatchQueue.main.async { self.status = "Encrypted · Waiting for picture" }
        lastStats = ProcessInfo.processInfo.systemUptime
        sendMediaFeedback()
        send(.heartbeat)
        recover()
    }

    private func receive(_ packet: LocalCastPacket, secure: Bool) {
        if phase == .challenge, packet.type == .authChallenge, !secure, packet.payload.count == 93 {
            guard let reply = pairing.answer(packet.payload, password: password) else {
                end("Couldn’t verify the Mac. Check its LocalCast host password.", authenticationFailed: true)
                return
            }
            transport.sessionKey = reply.key
            proof = reply.proof
            proofStartedAt = ProcessInfo.processInfo.systemUptime
            phase = .proof
            send(.authComplete, proof, plain: true)
            return
        }
        guard secure else { return }
        if phase == .proof {
            if packet.type == .authSuccess, packet.payload == Data("AUTH-SUCCESS".utf8) {
                completeAuthentication()
                return
            }
            if packet.type == .heartbeat, packet.payload.count >= 2 {
                completeAuthentication()
                handleHeartbeat(packet)
                return
            }
            return
        }
        guard phase == .watching else { return }
        lastReply = Date()
        switch packet.type {
        case .heartbeat: handleHeartbeat(packet)
        case .videoFrame, .tileUpdate: buffer.insert(packet)
        case .streamAppResponse:
            if packet.payload.count <= 4_096,
               let response = try? JSONDecoder().decode(StreamResponse.self, from: packet.payload),
               !response.success {
                let message = response.message.flatMap { $0.isEmpty ? nil : $0 }
                    ?? "The Mac couldn’t start screen capture."
                if message == StreamResponse.pausedMessage {
                    end(message)
                } else {
                    // This response also carries recoverable capture failures
                    // and settings rollbacks. Only an explicit pause is final.
                    lastCaptureIssue = message
                    let hasPicture = picture.hasPicture
                    DispatchQueue.main.async {
                        if hasPicture { self.warning = message } else { self.status = message }
                    }
                }
            }
        case .disconnect: end("The host closed the stream.")
        default: break
        }
    }

    private func handleHeartbeat(_ packet: LocalCastPacket) {
        rttMilliseconds = max(0, (Date().timeIntervalSince1970 - packet.timestamp) * 1_000)
        let state = Pairing.parseHeartbeat(packet.payload)
        if state.capturePaused {
            end(StreamResponse.pausedMessage)
            return
        }
        if let fastLAN = state.fastLAN { transport.setFastLAN(fastLAN, jumbo: false) }
        let now = Date()
        picture.recordPong(packet, at: now)
        if state.controlEnabled != hostAllowsInput {
            hostAllowsInput = state.controlEnabled
            if !hostAllowsInput { releaseHeldInput() }
            publishControl()
        }
        updateReconnecting(at: now)
    }

    func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer) {
        videoDecoder(decoder, didDecode: imageBuffer, sequence: nil)
    }

    func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer, sequence: UInt32?) {
        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)
        worker.async { [weak self] in
            guard let self, self.phase == .watching else { return }
            let firstPicture = !self.picture.hasPicture
            self.frames.push(imageBuffer)
            self.decodedSequence = sequence
            let now = Date()
            if self.reconnecting, let message = self.lastCaptureIssue {
                DispatchQueue.main.async {
                    if self.warning == message { self.warning = nil }
                }
            }
            self.lastCaptureIssue = nil
            self.picture.recordPicture(sequence: sequence, at: now)
            self.updateReconnecting(at: now)
            self.decodedFrames += 1
            let resolutionChanged = width != self.frameWidth || height != self.frameHeight
            self.frameWidth = width
            self.frameHeight = height
            if firstPicture {
                self.sendMediaFeedback()
                let vpn = self.routeKind == .vpn
                DispatchQueue.main.async {
                    self.live = true
                    self.status = "Encrypted"
                    self.stats.resolutionWidth = width
                    self.stats.resolutionHeight = height
                    self.stats.viaVPN = vpn
                }
            } else if resolutionChanged {
                DispatchQueue.main.async {
                    self.stats.resolutionWidth = width
                    self.stats.resolutionHeight = height
                }
            }
        }
    }

    private var allowsNewInput: Bool {
        phase == .watching && hostAllowsInput && !inputPaused && picture.allowsInput(at: Date())
    }

    private func publishControl() {
        let enabled = hostAllowsInput && !inputPaused && !reconnecting
        DispatchQueue.main.async { self.control = enabled }
    }

    private func updateReconnecting(at now: Date) {
        let stalled = picture.isStalled(at: now)
        guard reconnecting != stalled else { return }
        reconnecting = stalled
        if stalled { releaseHeldInput() }
        publishControl()
        DispatchQueue.main.async { self.isReconnecting = stalled }
    }

    override func setInputPaused(_ paused: Bool) {
        worker.async { [self] in
            guard phase != .ended, inputPaused != paused else { return }
            inputPaused = paused
            if paused { releaseHeldInput() }
            publishControl()
        }
    }

    private func releaseHeldInput() {
        guard phase == .watching else { return }
        for key in heldKeys.releaseAll() { send(.inputEvent, key.packet(down: false)) }
        for right in heldButtons { sendMouse(down: false, right: right, at: lastPointer) }
        heldButtons.removeAll()
        if let scroll = openScroll {
            openScroll = nil
            sendScroll(deltaX: 0, deltaY: 0, at: scroll.anchor, precise: scroll.precise,
                       phase: Pairing.ScrollPhase.cancelled)
        }
    }

    override func keyEvent(_ key: MacKey, down: Bool) {
        worker.async { [self] in
            guard phase == .watching, !down || allowsNewInput else { return }
            let event = heldKeys.event(for: key, down: down)
            send(.inputEvent, event.packet(down: down))
        }
    }

    override func typeKeys(_ keys: [MacKey]) {
        worker.async { [weak self] in
            guard let self, self.allowsNewInput else { return }
            for key in keys {
                self.send(.inputEvent, key.packet(down: true))
                self.send(.inputEvent, key.packet(down: false))
            }
        }
    }

    override func moveMouse(to point: CGPoint) {
        let target = clampedNormalized(point)
        worker.async { [self] in
            guard allowsNewInput else { return }
            lastPointer = target
            send(.inputEvent, Pairing.mouseMove(x: target.x, y: target.y))
        }
    }

    override func mouseDown(at point: CGPoint, right: Bool) {
        let target = clampedNormalized(point)
        worker.async { [self] in
            guard allowsNewInput else { return }
            lastPointer = target
            heldButtons.insert(right)
            sendMouse(down: true, right: right, at: target)
        }
    }

    override func mouseUp(at point: CGPoint, right: Bool) {
        let target = clampedNormalized(point)
        worker.async { [self] in
            guard phase == .watching else { return }
            lastPointer = target
            heldButtons.remove(right)
            sendMouse(down: false, right: right, at: target)
        }
    }

    private func sendMouse(down: Bool, right: Bool, at target: CGPoint) {
        send(.inputEvent, Pairing.mouse(down: down, right: right, x: target.x, y: target.y))
    }

    override func click(_ point: CGPoint, right: Bool) {
        let target = clampedNormalized(point)
        worker.async { [self] in
            guard allowsNewInput else { return }
            lastPointer = target
            for down in [true, false] {
                send(.inputEvent, Pairing.mouse(down: down, right: right, x: target.x, y: target.y))
            }
        }
    }

    override func scroll(
        deltaX: Double,
        deltaY: Double,
        at point: CGPoint,
        precise: Bool = true,
        phase scrollPhase: UInt8 = Pairing.ScrollPhase.none
    ) {
        let target = clampedNormalized(point)
        worker.async { [self] in
            switch scrollPhase {
            case Pairing.ScrollPhase.ended, Pairing.ScrollPhase.cancelled:
                guard phase == .watching, openScroll != nil else { return }
                openScroll = nil
            case Pairing.ScrollPhase.began, Pairing.ScrollPhase.changed:
                guard allowsNewInput else { return }
                openScroll = (anchor: target, precise: precise)
            default:
                guard allowsNewInput else { return }
            }
            sendScroll(deltaX: deltaX, deltaY: deltaY, at: target, precise: precise, phase: scrollPhase)
        }
    }

    private func sendScroll(deltaX: Double, deltaY: Double, at target: CGPoint, precise: Bool, phase: UInt8) {
        send(.inputEvent, Pairing.scroll(deltaX: deltaX, deltaY: deltaY, precise: precise,
                                        x: target.x, y: target.y, phase: phase))
    }

    func udpTransportDidLoseFrames(_ transport: UDPTransport) {
        worker.async { [weak self] in
            guard let self, self.phase == .watching else { return }
            self.losses += 1
            self.recover()
        }
    }

    override func requestPicture() { worker.async { [weak self] in self?.recover() } }
    private func recover() {
        guard phase == .watching, Date().timeIntervalSince(lastRequest) > 0.65 else { return }
        lastRequest = Date()
        send(.keyframeRequest)
    }
    override func stop() { worker.async { [self] in end(nil) } }
    private func end(_ error: String?, authenticationFailed: Bool = false) {
        guard phase != .ended else { return }
        if phase == .watching {
            releaseHeldInput()
            send(.disconnect)
        }
        phase = .ended
        password = ""
        if let token = lanOverrideToken {
            MobileLAN.endLANOverride(token)
            lanOverrideToken = nil
        }
        timer?.cancel()
        timer = nil
        buffer.reset()
        transport.delegate = nil
        transport.stopListening()
        transport.sessionKey = nil
        decoder.invalidate()
        if let error {
            DispatchQueue.main.async {
                self.status = error
                self.authFailed = authenticationFailed
                self.failed = true
                self.live = false
                self.control = false
                self.isReconnecting = false
            }
        }
    }
}
