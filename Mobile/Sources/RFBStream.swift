import Foundation
import Network
import CoreGraphics

/// Pure-Swift RFB 3.8 (macOS Screen Sharing / VNC) session over TCP (`NWConnection`).
/// Supports None (1), VNC DES (2), and Apple Remote Desktop Diffie-Hellman (30) auth,
/// plus ZRLE (16), Zlib (6), CopyRect (1), Raw (0), and DesktopSize (-223) encodings.
final class RFBStream: RemoteSession {
    private enum Phase {
        case idle
        case connecting
        case handshaking
        case readingAuthFailureReason
        case watching
        case ended
    }

    private let worker = DispatchQueue(label: "TidalDrift.mobile.rfb", qos: .userInteractive)
    private var connection: NWConnection?
    private var phase: Phase = .idle
    private var version: RFBVersion = .v3_8

    private var username: String
    private var password: String
    private let remember: Bool

    private let preferLAN: Bool
    private var lanOverrideToken: MobileLAN.LANOverrideToken?
    private var routeMonitor: MobileLAN.RouteMonitor?
    private var routeKind: MobileLAN.Route.Kind = .lan
    private var timer: DispatchSourceTimer?
    private var connectingSince = 0.0
    private var firstPictureDeadline: TimeInterval?

    // Buffered TCP reader state (all accessed strictly on `worker`).
    private var readBuffer = Data()
    private var pendingReadCount = 0
    private var pendingReadHandler: ((Data) -> Void)?
    private var receiveLoopRunning = false
    private var inlineReadDepth = 0

    // Framebuffer & persistent zlib decompressors.
    private var framebuffer: RFBFramebuffer?
    private var zlibInflater: RFBZlibInflater?
    private var zrleInflater: RFBZlibInflater?
    private var hasRenderedInitialFrame = false

    // Input state.
    private var inputPaused = false
    private var heldKeys = RFBHeldKeys()
    private var pointerButtonMask: UInt8 = 0
    private var lastPointer = CGPoint.zero
    private var lastMoveSentUptime: Double = 0
    private var scrollAccumX: Double = 0
    private var scrollAccumY: Double = 0

    // Telemetry state.
    private var receivedBytes = 0
    private var decodedFrames = 0
    private var lastStatsUptime = 0.0
    private var latencyMeasureStart: Double?
    private var smoothedLatencyMs: Double = 0

    init(
        address: String,
        port: UInt16 = 5900,
        hostName: String = "Mac",
        username: String = "",
        password: String = "",
        remember: Bool = false,
        preferLAN: Bool = false
    ) {
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
        self.remember = remember
        self.preferLAN = preferLAN
        super.init(address: address, port: port, hostName: hostName, mode: .screenSharing)
    }

    deinit {
        if let token = lanOverrideToken {
            MobileLAN.endLANOverride(token)
        }
    }

    // MARK: - Lifecycle

    override func start() {
        worker.async { [self] in
            guard phase == .idle else { return }
            if preferLAN {
                lanOverrideToken = MobileLAN.beginLANOverride(for: address)
                if lanOverrideToken == nil {
                    end("Local Wi-Fi route to \(address) is no longer available.")
                    return
                }
            }
            guard let route = MobileLAN.route(for: address, preferLAN: preferLAN) else {
                end("Join the same Wi-Fi subnet or connect your VPN to reach your Mac.")
                return
            }
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                end("Invalid Screen Sharing port (\(port)).")
                return
            }

            routeMonitor = MobileLAN.RouteMonitor(initialRoute: route)
            routeKind = route.kind
            DispatchQueue.main.async {
                self.viaVPN = route.kind == .vpn
                self.status = route.kind == .vpn
                    ? "Connecting to Screen Sharing over VPN…"
                    : "Connecting to Screen Sharing…"
            }

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.connectionTimeout = 10
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 10
            tcpOptions.keepaliveInterval = 5
            tcpOptions.keepaliveCount = 3

            let params = NWParameters(tls: nil, tcp: tcpOptions)
            let endpoint = NWEndpoint.hostPort(host: .init(address), port: nwPort)
            guard MobileLAN.bind(params, to: endpoint, route: route) else {
                end("Could not bind local route to \(address).")
                return
            }

            let conn = NWConnection(to: endpoint, using: params)
            self.connection = conn
            self.phase = .connecting
            self.connectingSince = ProcessInfo.processInfo.systemUptime

            conn.stateUpdateHandler = { [weak self] state in
                self?.handleConnectionState(state)
            }
            conn.start(queue: worker)

            let clock = DispatchSource.makeTimerSource(queue: worker)
            clock.setEventHandler { [weak self] in self?.tick() }
            clock.schedule(deadline: .now() + 1, repeating: 1)
            self.timer = clock
            clock.resume()
        }
    }

    override func stop() {
        worker.async { [self] in end(nil) }
    }

    override func requestPicture() {
        worker.async { [self] in
            guard phase == .watching, let fb = framebuffer else { return }
            latencyMeasureStart = ProcessInfo.processInfo.systemUptime
            sendUpdateRequest(incremental: false, width: fb.width, height: fb.height)
        }
    }

    private func tick() {
        guard phase != .ended else { return }
        if let reason = routeMonitor?.check(for: address, preferLAN: preferLAN) {
            end(reason)
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        if phase == .readingAuthFailureReason {
            if now - connectingSince >= SessionLiveness.screenSharingHandshakeTimeout { authenticationRejected() }
            return
        }
        if let deadline = firstPictureDeadline, now >= deadline {
            end("Screen Sharing connected, but the Mac sent no picture. Check that its screen is awake and try again.")
            return
        }
        if phase == .connecting || phase == .handshaking {
            if firstPictureDeadline == nil, now - connectingSince >= SessionLiveness.screenSharingHandshakeTimeout {
                if routeKind == .vpn {
                    end("Screen Sharing timed out over VPN. Confirm Screen Sharing is enabled on your Mac and port \(port) is reachable.")
                } else {
                    end("Screen Sharing timed out on \(address):\(port). Enable Screen Sharing in System Settings → General → Sharing.")
                }
            }
            return
        }

        guard phase == .watching else { return }
        let interval = max(0.001, now - lastStatsUptime)
        let bitrateMbps = Double(receivedBytes) * 8 / interval / 1_000_000
        let fps = Double(decodedFrames) / interval
        let fbWidth = framebuffer?.width ?? 0
        let fbHeight = framebuffer?.height ?? 0
        let snapshot = StreamStats(
            latencyMs: smoothedLatencyMs,
            bitrateMbps: bitrateMbps,
            fps: fps,
            resolutionWidth: fbWidth,
            resolutionHeight: fbHeight,
            droppedPerSec: 0,
            viaVPN: routeKind == .vpn
        )
        receivedBytes = 0
        decodedFrames = 0
        lastStatsUptime = now
        DispatchQueue.main.async { self.stats = snapshot }
    }

    private func handleConnectionState(_ state: NWConnection.State) {
        guard phase != .ended else { return }
        switch state {
        case .ready:
            guard phase == .connecting else { return }
            phase = .handshaking
            DispatchQueue.main.async { self.status = "Negotiating Screen Sharing…" }
            beginHandshake()

        case .waiting(let error):
            if phase == .connecting && ProcessInfo.processInfo.systemUptime - connectingSince >= 4 {
                end("Couldn’t reach \(address):\(port) (\(error.localizedDescription)). Confirm Screen Sharing is turned on.")
            }

        case .failed(let error):
            if phase == .readingAuthFailureReason {
                authenticationRejected()
            } else {
                end("Screen Sharing connection failed: \(error.localizedDescription)")
            }

        case .cancelled:
            if phase != .ended {
                end(nil)
            }

        default:
            break
        }
    }

    // MARK: - Buffered TCP I/O

    private func send(_ data: Data, completion: (() -> Void)? = nil) {
        guard phase != .ended, let connection else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, self.phase != .ended else { return }
            if let error {
                self.end("Screen Sharing write failed: \(error.localizedDescription)")
                return
            }
            completion?()
        })
    }

    private func readExact(_ count: Int, _ handler: @escaping (Data) -> Void) {
        guard phase != .ended else { return }
        if count == 0 {
            handler(Data())
            return
        }
        if readBuffer.count >= count {
            let chunk = Data(readBuffer.prefix(count))
            readBuffer.removeFirst(count)
            if inlineReadDepth >= 16 {
                worker.async { [weak self] in
                    guard let self, self.phase != .ended else { return }
                    self.inlineReadDepth = 0
                    handler(chunk)
                }
            } else {
                inlineReadDepth += 1
                handler(chunk)
                inlineReadDepth = max(0, inlineReadDepth - 1)
            }
            return
        }
        pendingReadCount = count
        pendingReadHandler = handler
        if !receiveLoopRunning {
            receiveMore()
        }
    }

    private func receiveMore() {
        guard phase != .ended, let connection, !receiveLoopRunning else { return }
        receiveLoopRunning = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self, self.phase != .ended else { return }
            self.receiveLoopRunning = false

            if let data, !data.isEmpty {
                self.receivedBytes += data.count
                self.readBuffer.append(data)
                self.deliverPendingReadIfReady()
            }

            if self.phase == .ended { return }

            if let error {
                if self.phase == .readingAuthFailureReason {
                    self.authenticationRejected()
                } else {
                    self.end("Screen Sharing connection lost: \(error.localizedDescription)")
                }
                return
            }

            if isComplete {
                if self.phase == .readingAuthFailureReason {
                    self.authenticationRejected()
                } else {
                    self.end("The Screen Sharing host closed the connection.")
                }
                return
            }

            if self.pendingReadHandler != nil && !self.receiveLoopRunning {
                self.receiveMore()
            }
        }
    }

    private func deliverPendingReadIfReady() {
        guard let handler = pendingReadHandler, readBuffer.count >= pendingReadCount else { return }
        let chunk = Data(readBuffer.prefix(pendingReadCount))
        readBuffer.removeFirst(pendingReadCount)
        pendingReadCount = 0
        pendingReadHandler = nil
        inlineReadDepth = 0
        handler(chunk)
    }

    // MARK: - RFB 3.8 Handshake & Authentication

    private func beginHandshake() {
        readExact(12) { [self] bannerData in
            do {
                let negotiated = try RFBVersion.parseServerBanner(bannerData)
                self.version = negotiated
                self.send(negotiated.clientBanner) { [weak self] in
                    self?.negotiateSecurity()
                }
            } catch {
                self.end(error.localizedDescription)
            }
        }
    }

    private func negotiateSecurity() {
        if version == .v3_3 {
            readExact(4) { [self] rawType in
                let typeCode = RFBWire.readUInt32BE(rawType)
                if typeCode == 0 {
                    readFailureReason { reason in
                        self.end(RFBError.serverRejected(reason).localizedDescription)
                    }
                    return
                }
                guard typeCode <= 255, let secType = RFBSecurityType(rawValue: UInt8(typeCode)) else {
                    self.end(RFBError.unsupportedSecurityTypes([UInt8(clamping: typeCode)]).localizedDescription)
                    return
                }
                self.performAuthentication(secType)
            }
            return
        }

        readExact(1) { [self] countData in
            let count = Int(countData[0])
            if count == 0 {
                readFailureReason { reason in
                    self.end(RFBError.serverRejected(reason).localizedDescription)
                }
                return
            }
            readExact(count) { [self] typesData in
                let offered = Array(typesData)
                switch RFBSecuritySelection.choose(offered: offered, username: username, password: password) {
                case .failure(let error):
                    let needsCredentials = error == .usernameRequiredForARD || error == .passwordRequiredForVNC
                    self.end(error.localizedDescription, authenticationFailed: needsCredentials)
                case .success(let chosen):
                    self.send(Data([chosen.rawValue])) { [weak self] in
                        self?.performAuthentication(chosen)
                    }
                }
            }
        }
    }

    private func performAuthentication(_ type: RFBSecurityType) {
        switch type {
        case .none:
            if version.sendsSecurityResultForNone {
                readSecurityResult()
            } else {
                completeAuthentication()
            }

        case .vncAuth:
            DispatchQueue.main.async { self.status = "Authenticating (VNC)…" }
            readExact(16) { [self] challenge in
                do {
                    let response = try RFBCrypto.vncAuthResponse(challenge: challenge, password: password)
                    self.send(response) { [weak self] in
                        self?.readSecurityResult()
                    }
                } catch {
                    self.end(error.localizedDescription)
                }
            }

        case .appleRemoteDesktop:
            DispatchQueue.main.async { self.status = "Authenticating with macOS…" }
            readExact(4) { [self] header in
                let generator = RFBWire.readUInt16BE(header, at: 0)
                let keyLength = Int(RFBWire.readUInt16BE(header, at: 2))
                guard keyLength >= 16, keyLength <= 512 else {
                    self.end(RFBCryptoError.invalidARDParameters.localizedDescription)
                    return
                }
                readExact(keyLength * 2) { [self] body in
                    let prime = Data(body.prefix(keyLength))
                    let serverPub = Data(body.suffix(keyLength))
                    let challenge = RFBCrypto.ARDChallenge(
                        generator: generator,
                        keyLength: keyLength,
                        prime: prime,
                        serverPublicKey: serverPub
                    )
                    do {
                        let response = try RFBCrypto.ardAuthResponse(
                            challenge: challenge,
                            username: username,
                            password: password
                        )
                        self.send(response.wireData) { [weak self] in
                            self?.readSecurityResult()
                        }
                    } catch {
                        self.end(error.localizedDescription)
                    }
                }
            }

        case .invalid:
            end(RFBError.protocolViolation("Invalid security type 0").localizedDescription)
        }
    }

    private func readSecurityResult() {
        readExact(4) { [self] resultData in
            let code = RFBWire.readUInt32BE(resultData)
            if code == 0 {
                completeAuthentication()
                return
            }
            if version.sendsReasonOnFailure {
                phase = .readingAuthFailureReason
                readFailureReason { reason in
                    self.authenticationRejected(reason)
                }
            } else {
                authenticationRejected()
            }
        }
    }

    private func authenticationRejected(_ reason: String? = nil) {
        end(RFBError.authenticationFailed(reason).localizedDescription, authenticationFailed: true)
    }

    private func readFailureReason(_ completion: @escaping (String) -> Void) {
        readExact(4) { [self] lenData in
            let length = Int(RFBWire.readUInt32BE(lenData))
            guard length > 0, length <= 4096 else {
                completion("")
                return
            }
            readExact(length) { textData in
                let message = String(data: textData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                completion(message)
            }
        }
    }

    private func completeAuthentication() {
        firstPictureDeadline = ProcessInfo.processInfo.systemUptime + SessionLiveness.screenSharingFirstPictureTimeout
        if remember && (!username.isEmpty || !password.isEmpty) {
            let cred = ScreenShareCredential(username: username, password: password)
            if !ScreenShareCredentials.save(cred, address: address, port: port) {
                DispatchQueue.main.async { self.warning = "Credentials could not be saved." }
            }
        }
        username = ""
        password = ""

        DispatchQueue.main.async { self.status = "Starting Screen Sharing…" }
        send(RFBWire.clientInit(shared: true)) { [weak self] in
            self?.readServerInit()
        }
    }

    private func readServerInit() {
        readExact(24) { [self] header in
            let width = Int(RFBWire.readUInt16BE(header, at: 0))
            let height = Int(RFBWire.readUInt16BE(header, at: 2))
            guard let serverFormat = RFBPixelFormat(wireData: Data(header[4..<20])) else {
                self.end(RFBError.protocolViolation("Invalid ServerInit pixel format").localizedDescription)
                return
            }
            let nameLen = Int(RFBWire.readUInt32BE(header, at: 20))
            guard nameLen <= 4096 else {
                self.end(RFBError.protocolViolation("ServerInit desktop name too long").localizedDescription)
                return
            }
            readExact(nameLen) { [self] nameData in
                do {
                    let fb = try RFBFramebuffer(width: width, height: height, pixelFormat: serverFormat)
                    self.zlibInflater = try RFBZlibInflater()
                    self.zrleInflater = try RFBZlibInflater()
                    self.framebuffer = fb
                    fb.pixelFormat = .bgra32LittleEndian

                    var setupPayload = Data()
                    setupPayload.append(RFBWire.setPixelFormat(.bgra32LittleEndian))
                    setupPayload.append(RFBWire.setEncodings([.zrle, .zlib, .copyRect, .raw, .desktopSize]))
                    setupPayload.append(RFBWire.framebufferUpdateRequest(
                        incremental: false,
                        x: 0,
                        y: 0,
                        width: UInt16(clamping: width),
                        height: UInt16(clamping: height)
                    ))

                    self.phase = .watching
                    self.lastStatsUptime = ProcessInfo.processInfo.systemUptime
                    self.latencyMeasureStart = self.lastStatsUptime

                    let name = String(data: nameData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let vpn = self.routeKind == .vpn
                    DispatchQueue.main.async {
                        self.serverName = name.flatMap { $0.isEmpty ? nil : $0 }
                        self.status = "Connected · Waiting for picture"
                        self.stats.resolutionWidth = width
                        self.stats.resolutionHeight = height
                        self.stats.viaVPN = vpn
                    }

                    self.send(setupPayload)
                    self.readNextServerMessage()
                } catch {
                    self.end(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Server Message Loop

    private func sendUpdateRequest(incremental: Bool, width: Int, height: Int) {
        send(RFBWire.framebufferUpdateRequest(
            incremental: incremental,
            x: 0,
            y: 0,
            width: UInt16(clamping: width),
            height: UInt16(clamping: height)
        ))
    }

    private func readNextServerMessage() {
        guard phase == .watching else { return }
        readExact(1) { [self] typeData in
            let messageType = typeData[0]
            switch messageType {
            case 0: // FramebufferUpdate
                readExact(3) { [self] hdr in
                    let rectCount = Int(RFBWire.readUInt16BE(hdr, at: 1))
                    readRectangles(remaining: rectCount, resized: false)
                }

            case 1: // SetColourMapEntries
                readExact(5) { [self] hdr in
                    let numColours = Int(RFBWire.readUInt16BE(hdr, at: 3))
                    readExact(numColours * 6) { [self] _ in
                        readNextServerMessage()
                    }
                }

            case 2: // Bell
                readNextServerMessage()

            case 3: // ServerCutText
                readExact(7) { [self] hdr in
                    let length = Int(RFBWire.readUInt32BE(hdr, at: 3))
                    guard length <= 16 * 1024 * 1024 else {
                        self.end(RFBError.protocolViolation("ServerCutText payload too large").localizedDescription)
                        return
                    }
                    readExact(length) { [self] _ in
                        readNextServerMessage()
                    }
                }

            default:
                end(RFBError.protocolViolation("Unknown server message type \(messageType)").localizedDescription)
            }
        }
    }

    private func readRectangles(remaining: Int, resized: Bool, receivedPixels: Bool = false) {
        guard phase == .watching, let fb = framebuffer else { return }
        if remaining == 0 {
            publishFramebuffer(fb, requestFullFrame: resized, receivedPixels: receivedPixels)
            readNextServerMessage()
            return
        }

        readExact(12) { [self] headerData in
            guard let rect = RFBRectHeader.parse(headerData) else {
                self.end(RFBError.protocolViolation("Malformed rectangle header").localizedDescription)
                return
            }

            switch rect.encoding {
            case RFBEncoding.raw.rawValue:
                let byteCount = Int(rect.width) * Int(rect.height) * fb.pixelFormat.bytesPerPixel
                readExact(byteCount) { [self] pixels in
                    do {
                        try fb.applyRaw(rect: rect, data: pixels)
                        readRectangles(remaining: remaining - 1, resized: resized,
                                       receivedPixels: receivedPixels || (rect.width > 0 && rect.height > 0))
                    } catch {
                        self.end(error.localizedDescription)
                    }
                }

            case RFBEncoding.copyRect.rawValue:
                readExact(4) { [self] coords in
                    let srcX = Int(RFBWire.readUInt16BE(coords, at: 0))
                    let srcY = Int(RFBWire.readUInt16BE(coords, at: 2))
                    do {
                        try fb.applyCopyRect(rect: rect, srcX: srcX, srcY: srcY)
                        readRectangles(remaining: remaining - 1, resized: resized, receivedPixels: receivedPixels)
                    } catch {
                        self.end(error.localizedDescription)
                    }
                }

            case RFBEncoding.zlib.rawValue:
                readExact(4) { [self] lenData in
                    let length = Int(RFBWire.readUInt32BE(lenData))
                    guard length <= 32 * 1024 * 1024 else {
                        self.end(RFBError.decompressionFailed("Zlib block too large").localizedDescription)
                        return
                    }
                    readExact(length) { [self] compressed in
                        do {
                            guard let inflater = self.zlibInflater else {
                                throw RFBError.decompressionFailed("Missing Zlib inflater")
                            }
                            try fb.applyZlib(rect: rect, compressed: compressed, inflater: inflater)
                        readRectangles(remaining: remaining - 1, resized: resized,
                                       receivedPixels: receivedPixels || (rect.width > 0 && rect.height > 0))
                        } catch {
                            self.end(error.localizedDescription)
                        }
                    }
                }

            case RFBEncoding.zrle.rawValue:
                readExact(4) { [self] lenData in
                    let length = Int(RFBWire.readUInt32BE(lenData))
                    guard length <= 32 * 1024 * 1024 else {
                        self.end(RFBError.decompressionFailed("ZRLE block too large").localizedDescription)
                        return
                    }
                    readExact(length) { [self] compressed in
                        do {
                            guard let inflater = self.zrleInflater else {
                                throw RFBError.decompressionFailed("Missing ZRLE inflater")
                            }
                            try fb.applyZRLE(rect: rect, compressed: compressed, inflater: inflater)
                        readRectangles(remaining: remaining - 1, resized: resized,
                                       receivedPixels: receivedPixels || (rect.width > 0 && rect.height > 0))
                        } catch {
                            self.end(error.localizedDescription)
                        }
                    }
                }

            case RFBEncoding.desktopSize.rawValue:
                do {
                    try fb.resize(width: Int(rect.width), height: Int(rect.height))
                    let newW = fb.width
                    let newH = fb.height
                    DispatchQueue.main.async {
                        self.stats.resolutionWidth = newW
                        self.stats.resolutionHeight = newH
                    }
                    readRectangles(remaining: remaining - 1, resized: true)
                } catch {
                    self.end(error.localizedDescription)
                }

            default:
                end(RFBError.unsupportedEncoding(rect.encoding).localizedDescription)
            }
        }
    }

    private func publishFramebuffer(_ fb: RFBFramebuffer, requestFullFrame: Bool, receivedPixels: Bool) {
        if let start = latencyMeasureStart {
            let elapsedMs = max(0, (ProcessInfo.processInfo.systemUptime - start) * 1_000)
            if elapsedMs < 2_500 {
                smoothedLatencyMs = smoothedLatencyMs == 0
                    ? elapsedMs
                    : (smoothedLatencyMs * 0.7 + elapsedMs * 0.3)
            }
            latencyMeasureStart = nil
        }

        // Convert BGRA framebuffer to immutable CGImage/CIImage off the main thread.
        if !requestFullFrame, receivedPixels || hasRenderedInitialFrame, let ciImage = fb.makeCIImage() {
            frames.push(ciImage, width: fb.width, height: fb.height)
            decodedFrames += 1

            if !hasRenderedInitialFrame {
                hasRenderedInitialFrame = true
                firstPictureDeadline = nil
                let w = fb.width
                let h = fb.height
                let vpn = routeKind == .vpn
                let control = !inputPaused
                DispatchQueue.main.async {
                    self.live = true
                    self.control = control
                    self.status = "Screen Sharing"
                    self.stats.resolutionWidth = w
                    self.stats.resolutionHeight = h
                    self.stats.viaVPN = vpn
                }
            }
        }

        let needsFullFrame = requestFullFrame || !hasRenderedInitialFrame
        if needsFullFrame {
            latencyMeasureStart = ProcessInfo.processInfo.systemUptime
        }
        sendUpdateRequest(incremental: !needsFullFrame, width: fb.width, height: fb.height)
    }

    // MARK: - Pointer & Keyboard Input

    private func pixelCoords(for normalized: CGPoint) -> (x: UInt16, y: UInt16)? {
        guard let fb = framebuffer, fb.width > 0, fb.height > 0 else { return nil }
        let clamped = clampedNormalized(normalized)
        let px = Int((clamped.x * CGFloat(fb.width - 1)).rounded())
        let py = Int((clamped.y * CGFloat(fb.height - 1)).rounded())
        return (
            UInt16(clamping: min(max(px, 0), fb.width - 1)),
            UInt16(clamping: min(max(py, 0), fb.height - 1))
        )
    }

    private func noteInputForLatency() {
        if latencyMeasureStart == nil {
            latencyMeasureStart = ProcessInfo.processInfo.systemUptime
        }
    }

    private var allowsNewInput: Bool { phase == .watching && hasRenderedInitialFrame && !inputPaused }

    override func setInputPaused(_ paused: Bool) {
        worker.async { [self] in
            guard phase != .ended, inputPaused != paused else { return }
            inputPaused = paused
            if paused { releaseHeldInput() }
            let enabled = allowsNewInput
            DispatchQueue.main.async { self.control = enabled }
        }
    }

    private func releaseHeldInput() {
        guard phase == .watching else { return }
        if pointerButtonMask != 0, let (x, y) = pixelCoords(for: lastPointer) {
            pointerButtonMask = 0
            send(RFBWire.pointerEvent(buttonMask: 0, x: x, y: y))
        }
        scrollAccumX = 0
        scrollAccumY = 0
        sendKeyEvents(heldKeys.releaseAll())
    }

    override func keyEvent(_ key: MacKey, down: Bool) {
        worker.async { [self] in
            guard phase == .watching, !down || allowsNewInput else { return }
            sendKeyEvents(heldKeys.events(for: key, down: down))
        }
    }

    private func sendKeyEvents(_ events: [RFBKeyMap.Event]) {
        guard !events.isEmpty else { return }
        var batch = Data(capacity: events.count * 8)
        for event in events { batch.append(RFBWire.keyEvent(down: event.down, keysym: event.keysym)) }
        noteInputForLatency()
        send(batch)
    }

    override func moveMouse(to point: CGPoint) {
        worker.async { [self] in
            guard allowsNewInput, let (x, y) = pixelCoords(for: point) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastMoveSentUptime >= 0.012 else { return }
            lastMoveSentUptime = now
            lastPointer = point
            noteInputForLatency()
            send(RFBWire.pointerEvent(buttonMask: pointerButtonMask, x: x, y: y))
        }
    }

    override func mouseDown(at point: CGPoint, right: Bool) {
        worker.async { [self] in
            guard allowsNewInput, let (x, y) = pixelCoords(for: point) else { return }
            lastPointer = point
            pointerButtonMask |= right ? 0x04 : 0x01
            noteInputForLatency()
            send(RFBWire.pointerEvent(buttonMask: pointerButtonMask, x: x, y: y))
        }
    }

    override func mouseUp(at point: CGPoint, right: Bool) {
        worker.async { [self] in
            guard phase == .watching, let (x, y) = pixelCoords(for: point) else { return }
            lastPointer = point
            pointerButtonMask &= ~(right ? 0x04 : 0x01)
            noteInputForLatency()
            send(RFBWire.pointerEvent(buttonMask: pointerButtonMask, x: x, y: y))
        }
    }

    override func click(_ point: CGPoint, right: Bool) {
        worker.async { [self] in
            guard allowsNewInput, let (x, y) = pixelCoords(for: point) else { return }
            lastPointer = point
            let bit: UInt8 = right ? 0x04 : 0x01
            let downMask = pointerButtonMask | bit
            let upMask = pointerButtonMask & ~bit
            pointerButtonMask = upMask
            var batch = Data(capacity: 12)
            batch.append(RFBWire.pointerEvent(buttonMask: downMask, x: x, y: y))
            batch.append(RFBWire.pointerEvent(buttonMask: upMask, x: x, y: y))
            noteInputForLatency()
            send(batch)
        }
    }

    override func scroll(
        deltaX: Double,
        deltaY: Double,
        at point: CGPoint,
        precise: Bool = true,
        phase scrollPhase: UInt8 = Pairing.ScrollPhase.none
    ) {
        worker.async { [self] in
            guard allowsNewInput, let (x, y) = pixelCoords(for: point) else { return }
            if scrollPhase == Pairing.ScrollPhase.ended || scrollPhase == Pairing.ScrollPhase.cancelled {
                scrollAccumX = 0
                scrollAccumY = 0
                return
            }

            let stepThreshold = 14.0
            scrollAccumX += deltaX
            scrollAccumY += deltaY

            let stepsY = min(max(Int((scrollAccumY / stepThreshold).rounded(.towardZero)), -6), 6)
            let stepsX = min(max(Int((scrollAccumX / stepThreshold).rounded(.towardZero)), -6), 6)
            scrollAccumY -= Double(stepsY) * stepThreshold
            scrollAccumX -= Double(stepsX) * stepThreshold

            guard stepsY != 0 || stepsX != 0 else { return }

            var batch = Data()
            if stepsY != 0 {
                // Positive deltaY (drag down) -> wheel up (button 4, bit 3); negative -> wheel down (button 5, bit 4).
                let wheelBit: UInt8 = stepsY > 0 ? 0x08 : 0x10
                for _ in 0..<abs(stepsY) {
                    batch.append(RFBWire.pointerEvent(buttonMask: pointerButtonMask | wheelBit, x: x, y: y))
                    batch.append(RFBWire.pointerEvent(buttonMask: pointerButtonMask, x: x, y: y))
                }
            }
            if stepsX != 0 {
                // Positive deltaX -> wheel left (button 6, bit 5); negative -> wheel right (button 7, bit 6).
                let wheelBit: UInt8 = stepsX > 0 ? 0x20 : 0x40
                for _ in 0..<abs(stepsX) {
                    batch.append(RFBWire.pointerEvent(buttonMask: pointerButtonMask | wheelBit, x: x, y: y))
                    batch.append(RFBWire.pointerEvent(buttonMask: pointerButtonMask, x: x, y: y))
                }
            }
            noteInputForLatency()
            send(batch)
        }
    }

    override func typeKeys(_ keys: [MacKey]) {
        worker.async { [self] in
            guard allowsNewInput else { return }
            sendKeyEvents(keys.flatMap { RFBKeyMap.events(for: $0) })
        }
    }

    @discardableResult
    override func typeText(_ text: String, modifiers: UInt64) -> Bool {
        guard let events = RFBKeyMap.events(forText: text, modifiers: modifiers) else { return false }
        worker.async { [self] in
            guard allowsNewInput else { return }
            sendKeyEvents(events)
        }
        return true
    }

    // MARK: - Shutdown

    private func end(_ error: String?, authenticationFailed: Bool = false) {
        guard phase != .ended else { return }
        releaseHeldInput()
        phase = .ended
        username = ""
        password = ""
        if let token = lanOverrideToken {
            MobileLAN.endLANOverride(token)
            lanOverrideToken = nil
        }
        timer?.cancel()
        timer = nil
        pendingReadHandler = nil
        pendingReadCount = 0
        readBuffer.removeAll(keepingCapacity: false)
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        framebuffer = nil
        zlibInflater = nil
        zrleInflater = nil

        if let error {
            DispatchQueue.main.async {
                self.status = error
                self.authFailed = authenticationFailed
                self.failed = true
                self.live = false
                self.control = false
            }
        }
    }
}
