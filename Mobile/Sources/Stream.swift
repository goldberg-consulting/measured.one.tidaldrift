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

final class Stream: ObservableObject, UDPTransportDelegate, VideoDecoderDelegate {
    @Published private(set) var status = "Connecting…"
    @Published private(set) var failed = false
    @Published private(set) var control = false
    @Published private(set) var live = false
    @Published private(set) var viaVPN = false
    @Published private(set) var warning: String?
    let frames = FrameStore()
    let address: String
    let hostName: String
    private let endpoint: NWEndpoint
    private let transport = UDPTransport()
    private let decoder = VideoDecoder()
    private let worker = DispatchQueue(label: "TidalDrift.mobile.session", qos: .userInteractive)
    private lazy var buffer = MediaReorderBuffer(queue: worker) { [weak self] packet, gap in
        guard let self, self.phase == .watching else { return }
        if gap {
            self.decoder.awaitRandomAccess()
            if !VideoAccessUnit.startsPictureSequence(packet.payload) { self.recover() }
        }
        if packet.type == .videoFrame {
            self.receivedBytes += packet.payload.count
            self.decodingSequence = packet.sequenceNumber
            self.decoder.decode(packet.payload)
        } else {
            self.sendMediaFeedback()
            self.recover()
        }
    }
    private enum Phase { case idle, challenge, proof, watching, ended }
    private var phase = Phase.idle
    private var password: String
    private let remember: Bool
    private let pairing = Pairing()
    private var proof = Data()
    private var sequence: UInt32 = 0
    private var ticks = 0
    private var lastReply = Date()
    private var lastFrame = Date.distantPast
    private var lastRequest = Date.distantPast
    private var canClick = false
    private var decodingSequence: UInt32 = 0
    private var decodedSequence: UInt32?
    private var losses = 0
    private var receivedBytes = 0
    private var lastStats = 0.0
    private var rttMilliseconds = 0.0
    private var timer: DispatchSourceTimer?
    private var routeKind: MobileLAN.Route.Kind = .lan
    private var vpnSource: String?

    init(address: String, hostName: String = "Mac", password: String, remember: Bool) {
        self.address = address
        self.hostName = hostName
        self.password = password
        self.remember = remember
        endpoint = .hostPort(host: .init(address), port: 5904)
    }

    func start() {
        worker.async { [self] in
            guard phase == .idle else { return }
            guard let route = MobileLAN.route(for: address) else {
                end("Join the same Wi-Fi subnet or connect your VPN to reach your Mac.")
                return
            }
            routeKind = route.kind
            vpnSource = route.kind == .vpn ? route.source : nil
            DispatchQueue.main.async {
                self.viaVPN = route.kind == .vpn
                self.status = route.kind == .vpn ? "Connecting over VPN…" : "Connecting…"
            }
            transport.delegate = self
            decoder.delegate = self
            decoder.onError = { [weak self] _ in self?.requestPicture() }
            phase = .challenge
            let clock = DispatchSource.makeTimerSource(queue: worker)
            clock.setEventHandler { [weak self] in self?.tick() }
            clock.schedule(deadline: .now(), repeating: 1)
            timer = clock
            clock.resume()
        }
    }

    private func tick() {
        ticks += 1
        guard let current = MobileLAN.route(for: address) else {
            end(routeKind == .vpn ? "VPN connection lost." : "Local network changed.")
            return
        }
        routeKind = current.kind
        if current.kind == .vpn { vpnSource = current.source }
        if phase == .watching {
            guard Date().timeIntervalSince(lastReply) < 9 else { end("The Mac stopped responding."); return }
            send(.heartbeat)
            sendMediaFeedback()
            let now = ProcessInfo.processInfo.systemUptime
            let interval = max(0.001, now - lastStats)
            let stats = LocalCastClientTelemetry(droppedPerSec: losses,
                fecRecoveredPerSec: transport.takeFECRecovered(), latencyMs: rttMilliseconds,
                bufferDepth: 0, bitrateMbps: Double(receivedBytes) * 8 / interval / 1_000_000)
            if let payload = try? JSONEncoder().encode(stats) { send(.stats, payload) }
            receivedBytes = 0
            losses = 0
            lastStats = now
            if Date().timeIntervalSince(lastFrame) > 2 {
                if ticks == 5 { send(.requestH264) }
                if ticks > 14 && lastFrame == .distantPast {
                    end("No picture. Check Screen Recording permission on the Mac and try H.264.")
                    return
                }
                recover()
            }
        } else if ticks > 10 {
            if routeKind == .vpn {
                let subnetHint = vpnSource.flatMap(MobileLAN.suggestedSubnetCIDR(for:)) ?? "your VPN subnet"
                end("No authenticated reply over VPN. Verify your Mac’s home IP, enable Metal Streaming Host, and add \(subnetHint) under Trusted Networks in TidalDrift → Settings → Security.")
            } else {
                end("No authenticated reply. Check Local Network permission, trust this LAN on your Mac and enable Metal Streaming Host.")
            }
        } else if phase == .challenge {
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
            self.end("Couldn’t connect to \(self.address): \(message)")
        }
    }

    func udpTransport(_ transport: UDPTransport, didReceivePacket packet: LocalCastPacket,
                      wasAuthenticated: Bool, from source: NWEndpoint) {
        guard source == endpoint else { return }
        worker.async { [weak self] in self?.receive(packet, secure: wasAuthenticated) }
    }

    private func completeAuthentication() {
        phase = .watching
        ticks = 0
        lastReply = Date()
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
                end("Couldn’t verify the Mac. Check its Metal Streaming password.")
                return
            }
            transport.sessionKey = reply.key
            proof = reply.proof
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
        case .disconnect: end("The host closed the stream.")
        default: break
        }
    }

    private func handleHeartbeat(_ packet: LocalCastPacket) {
        rttMilliseconds = max(0, (Date().timeIntervalSince1970 - packet.timestamp) * 1_000)
        if let flags = packet.payload.first { transport.setFastLAN(flags & 1 != 0, jumbo: false) }
        let enabled = packet.payload.count >= 2 && packet.payload[1] & 1 != 0 && packet.payload[0] & 2 == 0
        if enabled != canClick {
            canClick = enabled
            DispatchQueue.main.async { self.control = enabled }
        }
    }

    func videoDecoder(_ decoder: VideoDecoder, didDecode imageBuffer: CVImageBuffer) {
        frames.push(imageBuffer)
        let decoded = decodingSequence
        worker.async { [weak self] in
            guard let self, self.phase == .watching else { return }
            self.decodedSequence = decoded
            if self.lastFrame == .distantPast {
                self.sendMediaFeedback()
                DispatchQueue.main.async { self.live = true; self.status = "Encrypted" }
            }
            self.lastFrame = Date()
        }
    }

    func typeKeys(_ keys: [MacKey]) {
        worker.async { [weak self] in
            guard let self, self.phase == .watching, self.canClick,
                  Date().timeIntervalSince(self.lastFrame) < 3 else { return }
            for key in keys {
                self.send(.inputEvent, key.packet(down: true))
                self.send(.inputEvent, key.packet(down: false))
            }
        }
    }

    func click(_ point: CGPoint, right: Bool) {
        worker.async { [self] in
            guard phase == .watching, canClick, Date().timeIntervalSince(lastFrame) < 3 else { return }
            for down in [true, false] {
                send(.inputEvent, Pairing.mouse(down: down, right: right, x: point.x, y: point.y))
            }
        }
    }
    func udpTransportDidLoseFrames(_ transport: UDPTransport) {
        worker.async { [weak self] in
            guard let self, self.phase == .watching else { return }
            self.losses += 1
            self.recover()
        }
    }
    func requestPicture() { worker.async { [weak self] in self?.recover() } }
    private func recover() {
        guard phase == .watching, Date().timeIntervalSince(lastRequest) > 0.65 else { return }
        lastRequest = Date()
        send(.keyframeRequest)
    }
    func stop() { worker.async { [self] in end(nil) } }
    private func end(_ error: String?) {
        guard phase != .ended else { return }
        if phase == .watching { send(.disconnect) }
        phase = .ended
        password = ""
        timer?.cancel()
        timer = nil
        buffer.reset()
        transport.delegate = nil
        transport.stopListening()
        transport.sessionKey = nil
        decoder.invalidate()
        if let error {
            DispatchQueue.main.async { self.status = error; self.failed = true; self.live = false }
        }
    }
}
