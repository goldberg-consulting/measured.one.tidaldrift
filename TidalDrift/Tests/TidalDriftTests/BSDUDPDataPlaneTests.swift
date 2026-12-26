import XCTest
import CoreMedia
import CryptoKit
import Network
@testable import TidalDrift

final class BSDUDPDataPlaneTests: XCTestCase {
    private final class PacketCollector: UDPTransportDelegate {
        private let lock = NSLock()
        private var received: [(packet: LocalCastPacket, authenticated: Bool, endpoint: NWEndpoint)] = []
        var onPacket: ((LocalCastPacket, Bool) -> Void)?

        func snapshot() -> [(packet: LocalCastPacket, authenticated: Bool, endpoint: NWEndpoint)] {
            lock.withLock { received }
        }

        func udpTransport(
            _ transport: UDPTransport,
            didReceivePacket packet: LocalCastPacket,
            wasAuthenticated: Bool,
            from endpoint: NWEndpoint
        ) {
            lock.withLock {
                received.append((packet, wasAuthenticated, endpoint))
            }
            onPacket?(packet, wasAuthenticated)
        }
    }

    private func makeLoopbackRoute(mask: String = "255.0.0.0", gateway: String = "127.0.0.1") -> MetalRoute {
        MetalRoute(
            network: TrustedNetwork(gateway: gateway, mac: "02:00:00:00:00:01", mask: mask, vpn: nil),
            source: "127.0.0.1",
            interface: "lo0"
        )
    }

    // MARK: - Darwin msghdr_x Layout & Loopback Batch Round-Trip

    func test_msghdrXLayoutMatches64BitDarwinABI() {
        XCTAssertEqual(RawMsgHdrXBuffer.hdrStride, 48)
        XCTAssertEqual(RawMsgHdrXBuffer.slotStride, 56)
        XCTAssertTrue(DarwinBatchUDP.supportsBatchedSyscalls)
    }

    func test_bsdSocket_loopbackBatchedSendmsgXRecvmsgXRoundTrip() throws {
        let queue = DispatchQueue(label: "test.bsd.udp.batch", qos: .userInteractive)
        let receiver = try BSDUDPSocket.bind(sourceIPv4: "127.0.0.1", port: 0)
        defer { receiver.close() }
        XCTAssertGreaterThan(receiver.localPort, 0)

        let sender = try BSDUDPSocket.connect(
            sourceIPv4: "127.0.0.1",
            peerIPv4: "127.0.0.1",
            peerPort: receiver.localPort
        )
        defer { sender.close() }

        // Exceed batchCapacity (64) to exercise multi-batch sendmsg_x & recvmsg_x.
        let totalCount = 96
        let expected: [Data] = (0..<totalCount).map { index in
            var payload = Data(count: 1200)
            payload[0] = UInt8(index & 0xFF)
            payload[1] = UInt8((index >> 8) & 0xFF)
            payload[payload.count - 1] = UInt8((index ^ 0xA5) & 0xFF)
            return payload
        }

        let allReceived = expectation(description: "All 96 batched datagrams received")
        let lock = NSLock()
        var received: [Data] = []
        var fulfilled = false
        receiver.startReceiving(
            on: queue,
            peerFilter: { $0 == "127.0.0.1" },
            onDatagram: { bytes, _, _ in
                let copy = Data(bytes)
                let shouldFulfill: Bool = lock.withLock {
                    received.append(copy)
                    if received.count == totalCount, !fulfilled {
                        fulfilled = true
                        return true
                    }
                    return false
                }
                if shouldFulfill { allReceived.fulfill() }
            }
        )

        let sent = sender.sendBatch(expected[...])
        XCTAssertEqual(sent, totalCount)

        wait(for: [allReceived], timeout: 3.0)
        let captured = lock.withLock { received }
        XCTAssertEqual(captured.count, totalCount)
        XCTAssertEqual(Set(captured), Set(expected))
    }

    // MARK: - SO_SNDBUF / SO_RCVBUF Step-Down & Service Type

    func test_socketBufferStepDownCandidatesRespectTargetAndKernMaxSockBuf() {
        let defaultMac = BSDUDPSocket.bufferCandidates(
            targetBytes: 16 * 1024 * 1024,
            maxSockBuf: 8 * 1024 * 1024
        )
        XCTAssertEqual(defaultMac, defaultMac.sorted(by: >))
        XCTAssertEqual(defaultMac.first, 16 * 1024 * 1024)
        XCTAssertTrue(defaultMac.contains(7 * 1024 * 1024))
        XCTAssertTrue(defaultMac.contains(6 * 1024 * 1024))
        XCTAssertEqual(defaultMac.last, 256 * 1024)

        let constrained = BSDUDPSocket.bufferCandidates(
            targetBytes: 4 * 1024 * 1024,
            maxSockBuf: 8 * 1024 * 1024
        )
        XCTAssertTrue(constrained.allSatisfy { $0 <= 4 * 1024 * 1024 })
        XCTAssertEqual(constrained.first, 4 * 1024 * 1024)

        let noSysctl = BSDUDPSocket.bufferCandidates(
            targetBytes: 16 * 1024 * 1024,
            maxSockBuf: nil
        )
        XCTAssertEqual(noSysctl.first, 16 * 1024 * 1024)
        XCTAssertTrue(noSysctl.contains(8 * 1024 * 1024))
        XCTAssertTrue(noSysctl.contains(1 * 1024 * 1024))
    }

    func test_bsdSocket_bufferStepDownNeverFailsEvenAboveKernMaxSockBuf() throws {
        // Request far above kern.ipc.maxsockbuf to force graceful step-down.
        let sock = try BSDUDPSocket.bind(
            sourceIPv4: "127.0.0.1",
            port: 0,
            targetBufferBytes: 512 * 1024 * 1024
        )
        defer { sock.close() }
        XCTAssertGreaterThanOrEqual(sock.sendBufferBytes, 256 * 1024)
        XCTAssertGreaterThanOrEqual(sock.receiveBufferBytes, 256 * 1024)
        XCTAssertTrue(sock.serviceTypeApplied)
        XCTAssertGreaterThan(sock.boundInterfaceIndex, 0)
    }

    // MARK: - IP_DONTFRAG Option

    func test_bsdSocket_ipDontFragToggleAndPerProbeRestore() throws {
        let queue = DispatchQueue(label: "test.bsd.udp.df", qos: .userInteractive)
        let receiver = try BSDUDPSocket.bind(sourceIPv4: "127.0.0.1", port: 0)
        defer { receiver.close() }

        let sender = try BSDUDPSocket.bind(sourceIPv4: "127.0.0.1", port: 0)
        defer { sender.close() }

        XCTAssertFalse(sender.dontFragmentEnabled)
        XCTAssertTrue(sender.setDontFragment(true))
        XCTAssertTrue(sender.dontFragmentEnabled)
        XCTAssertTrue(sender.setDontFragment(false))
        XCTAssertFalse(sender.dontFragmentEnabled)

        let received = expectation(description: "DF probe received")
        receiver.startReceiving(
            on: queue,
            peerFilter: { $0 == "127.0.0.1" },
            onDatagram: { bytes, _, _ in
                if bytes.count == 512 { received.fulfill() }
            }
        )

        let dest = try XCTUnwrap(BSDUDPSocket.makeIPv4SockAddr(host: "127.0.0.1", port: receiver.localPort))
        XCTAssertTrue(sender.sendSingle(Data(repeating: 0x5A, count: 512), to: dest, dontFragment: true))
        // Per-packet DF must restore the socket's persistent state (false) afterward.
        XCTAssertFalse(sender.dontFragmentEnabled)
        wait(for: [received], timeout: 2.0)
    }

    // MARK: - MetalTrust Peer Filtering & Exact Source Bind

    func test_bsdSocket_rejectsWildcardSourceBind() {
        XCTAssertThrowsError(try BSDUDPSocket.bind(sourceIPv4: "0.0.0.0", port: 0))
    }

    func test_bsdListener_enforcesMetalTrustPeerFilteringLive() async throws {
        let previousTrust = MetalTrust.shared.current
        defer { MetalTrust.shared.update(previousTrust) }

        // Start listening on 127.0.0.1 with a route that ONLY trusts 192.168.99.0/24.
        let restrictive = MetalRoute(
            network: TrustedNetwork(gateway: "192.168.99.1", mac: "02:00:00:00:00:02", mask: "255.255.255.0", vpn: nil),
            source: "127.0.0.1",
            interface: "lo0"
        )
        MetalTrust.shared.update(restrictive)

        let host = UDPTransport(plaintextMode: .viewOnlyHost)
        let collector = PacketCollector()
        host.delegate = collector
        try await host.startListeningAndWait(port: 0, timeout: 2.0)
        let port = try XCTUnwrap(host.localPort)

        let rawSender = try BSDUDPSocket.connect(sourceIPv4: "127.0.0.1", peerIPv4: "127.0.0.1", peerPort: port)
        defer { rawSender.close() }

        let ping = LocalCastPacket(type: .heartbeat, sequenceNumber: 1, timestamp: 10.0, payload: Data())
        let wire = FragmentHeader.unfragmented(SessionCrypto.wrapPlaintext(ping.serialize()))
        XCTAssertTrue(rawSender.sendSingle(wire))

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(collector.snapshot().isEmpty, "Datagram from untrusted 127.0.0.1 must be dropped")

        // Now trust loopback and resend: packet must be accepted.
        MetalTrust.shared.update(makeLoopbackRoute())
        let accepted = expectation(description: "Trusted peer heartbeat accepted")
        collector.onPacket = { packet, _ in
            if packet.type == .heartbeat && packet.sequenceNumber == 2 {
                accepted.fulfill()
            }
        }
        let ping2 = LocalCastPacket(type: .heartbeat, sequenceNumber: 2, timestamp: 11.0, payload: Data())
        let wire2 = FragmentHeader.unfragmented(SessionCrypto.wrapPlaintext(ping2.serialize()))
        XCTAssertTrue(rawSender.sendSingle(wire2))

        await fulfillment(of: [accepted], timeout: 2.0)
        await host.stopListeningAndWait(timeout: 2.0)
    }

    // MARK: - Scatter-Gather Wire Identity & End-to-End Encrypted Loopback

    func test_scatterSendProducesBitIdenticalWireFormatAndReassemblesOverBSDLoopback() async throws {
        let previousTrust = MetalTrust.shared.current
        defer { MetalTrust.shared.update(previousTrust) }
        MetalTrust.shared.update(makeLoopbackRoute())

        let key = SessionCrypto.generateSessionKey()
        let host = UDPTransport(plaintextMode: .protectedHost)
        let viewer = UDPTransport(plaintextMode: .viewer)
        host.sessionKey = key
        viewer.sessionKey = key
        host.fecEnabled = false
        viewer.fecEnabled = false
        host.setFastLAN(true, jumbo: false)
        viewer.setFastLAN(true, jumbo: false)
        host.configureNetworkTuning(NetworkTuning(enabled: false, diagnostics: true))
        viewer.configureNetworkTuning(NetworkTuning(enabled: false, diagnostics: true))

        let hostCollector = PacketCollector()
        let viewerCollector = PacketCollector()
        host.delegate = hostCollector
        viewer.delegate = viewerCollector

        try await host.startListeningAndWait(port: 0, timeout: 2.0)
        let hostPort = try XCTUnwrap(host.localPort)
        let hostEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: hostPort)))

        // Step 1: Viewer -> Host encrypted heartbeat establishes viewer's ephemeral endpoint.
        let viewerEndpointReady = expectation(description: "Host received viewer heartbeat")
        var viewerEndpoint: NWEndpoint?
        hostCollector.onPacket = { packet, authenticated in
            if packet.type == .heartbeat && authenticated {
                viewerEndpoint = hostCollector.snapshot().last?.endpoint
                viewerEndpointReady.fulfill()
            }
        }
        viewer.send(
            packet: LocalCastPacket(type: .heartbeat, sequenceNumber: 1, timestamp: 1.0, payload: Data()),
            to: hostEndpoint
        )
        await fulfillment(of: [viewerEndpointReady], timeout: 2.0)
        let replyEndpoint = try XCTUnwrap(viewerEndpoint)

        // Step 2: Host -> Viewer 200 KB encrypted video frame over BSD scatter-gather sendmsg_x.
        let framePayload = Data((0..<200_000).map { UInt8(($0 &* 31 &+ 7) & 0xFF) })
        let videoArrived = expectation(description: "Viewer reassembled 200 KB encrypted video frame")
        viewerCollector.onPacket = { packet, authenticated in
            if packet.type == .videoFrame && authenticated {
                XCTAssertEqual(packet.sequenceNumber, 42)
                XCTAssertEqual(packet.payload, framePayload)
                videoArrived.fulfill()
            }
        }

        host.send(
            packet: LocalCastPacket(type: .videoFrame, sequenceNumber: 42, timestamp: 2.5, payload: framePayload),
            to: replyEndpoint,
            isKeyFrame: true
        )
        await fulfillment(of: [videoArrived], timeout: 3.0)

        let expectedEncrypted = 1 + 12 + LocalCastPacket.headerSize + framePayload.count + 16
        let payloadPerFrag = UDPTransport.defaultPayloadSize - FragmentHeader.size
        let expectedFragments = (expectedEncrypted + payloadPerFrag - 1) / payloadPerFrag
        let diag = try XCTUnwrap(host.sendDiagnostics)
        XCTAssertEqual(diag.datagrams, expectedFragments)
        XCTAssertEqual(diag.localSendFailures, 0)

        await host.stopListeningAndWait(timeout: 2.0)
        await viewer.stopListeningAndWait(timeout: 2.0)
    }

    func test_bsdScatterFragmentsMatchLegacyFragmenterByteForByte() throws {
        let queue = DispatchQueue(label: "test.bsd.udp.scatter.wire", qos: .userInteractive)
        let receiver = try BSDUDPSocket.bind(sourceIPv4: "127.0.0.1", port: 0)
        defer { receiver.close() }
        let sender = try BSDUDPSocket.connect(
            sourceIPv4: "127.0.0.1",
            peerIPv4: "127.0.0.1",
            peerPort: receiver.localPort
        )
        defer { sender.close() }

        let combined = Data((0..<4500).map { UInt8(($0 &* 17 &+ 3) & 0xFF) })
        let fullEncrypted = Data([SessionCrypto.encryptedFlag]) + combined
        let refTransport = UDPTransport()
        refTransport.fecEnabled = false
        let expected = try XCTUnwrap(refTransport.fragment(fullEncrypted, droppable: true))

        let receivedAll = expectation(description: "All scatter fragments arrived")
        let lock = NSLock()
        var captured: [Data] = []
        var done = false
        receiver.startReceiving(
            on: queue,
            peerFilter: { $0 == "127.0.0.1" },
            onDatagram: { bytes, _, _ in
                let copy = Data(bytes)
                let shouldFinish: Bool = lock.withLock {
                    captured.append(copy)
                    if captured.count == expected.datagrams.count, !done {
                        done = true
                        return true
                    }
                    return false
                }
                if shouldFinish { receivedAll.fulfill() }
            }
        )

        let payloadSize = UDPTransport.defaultPayloadSize - FragmentHeader.size
        let frame = BSDUDPSocket.ScatterFrame(
            prefixByte: SessionCrypto.encryptedFlag,
            payload: combined,
            frameId: expected.frameId,
            payloadSize: payloadSize,
            totalFragments: UInt16(expected.datagrams.count)
        )
        XCTAssertEqual(sender.sendFragmentedScatter(frame), expected.datagrams.count)
        wait(for: [receivedAll], timeout: 2.0)

        let actual = lock.withLock { captured }
        XCTAssertEqual(actual, expected.datagrams)
    }

    // MARK: - .idempotent Diagnostics Batch Counting

    func test_nwConnectionSendBurstCountsDatagramsPerBatchWithDiagnosticsToggle() throws {
        let transport = UDPTransport()
        let connection = NWConnection(host: "127.0.0.1", port: 15999, using: .udp)
        defer { connection.cancel() }

        transport.configureNetworkTuning(NetworkTuning(enabled: false, diagnostics: true))
        let batch = (0..<24).map { Data(repeating: UInt8($0), count: 64) }
        transport.sendBurst(batch[...], on: connection)
        let diag = try XCTUnwrap(transport.sendDiagnostics)
        XCTAssertEqual(diag.datagrams, 24)
        XCTAssertEqual(diag.localSendFailures, 0)

        transport.sendBurst(batch.prefix(10), on: connection)
        XCTAssertEqual(transport.sendDiagnostics?.datagrams, 34)

        transport.configureNetworkTuning(NetworkTuning(enabled: false, diagnostics: false))
        XCTAssertNil(transport.sendDiagnostics)
        transport.sendBurst(batch[...], on: connection)
        XCTAssertNil(transport.sendDiagnostics)
    }

    // MARK: - Fast LAN Large BSD Buffer Pacing Relaxation

    func test_fastLANPacingRelaxesWhenBackedByLargeBSDSendBuffers() {
        // Without a large BSD send buffer (NWConnection / constrained socket): conservative 90 KB / 250 us.
        XCTAssertEqual(
            UDPTransport.fastLANPacing(sendCount: 300, payloadSize: 1400, bsdSendBufferBytes: 0),
            .init(batchSize: 64, gapMicros: 250)
        )
        XCTAssertEqual(
            UDPTransport.fastLANPacing(sendCount: 300, payloadSize: 1400, bsdSendBufferBytes: 512 * 1024),
            .init(batchSize: 64, gapMicros: 250)
        )

        // Default macOS granted SO_SNDBUF (~7 MB): 4K/5K keyframes up to ~3.5 MB transmit .immediate.
        let sevenMB = 7 * 1024 * 1024
        XCTAssertEqual(
            UDPTransport.fastLANPacing(sendCount: 300, payloadSize: 1400, bsdSendBufferBytes: sevenMB),
            .immediate
        )
        XCTAssertEqual(
            UDPTransport.fastLANPacing(sendCount: 1800, payloadSize: 1400, bsdSendBufferBytes: sevenMB),
            .immediate
        )

        // Extreme frame (> half buffer, ~5 MB): relaxed ~1 MB bursts / 100 us instead of 90 KB / 250 us.
        let extreme = UDPTransport.fastLANPacing(sendCount: 3600, payloadSize: 1400, bsdSendBufferBytes: sevenMB)
        XCTAssertGreaterThan(extreme.batchSize, 500)
        XCTAssertEqual(extreme.gapMicros, UDPTransport.bsdFastLANRelaxedGapMicros)

        // Live transport respects activeBSDSendBufferBytes.
        let transport = UDPTransport()
        transport.fecEnabled = false
        transport.setFastLAN(true, jumbo: false)
        transport.activeBSDSendBufferBytes = 8 * 1024 * 1024
        let pacing = transport.fragment(Data(count: 2_000_000), droppable: true)?.pacing
        XCTAssertEqual(pacing, .immediate)
    }

    // MARK: - Copy-Elimination & Wire Compatibility

    func test_splitHeaderCryptoAndZeroCopyPictureBlockPreserveExactWireCompatibility() throws {
        let key = SessionCrypto.generateSessionKey()
        let payload = Data((0..<4096).map { UInt8($0 & 0xFF) })
        let packet = LocalCastPacket(type: .videoFrame, sequenceNumber: 77, timestamp: 1234.5, payload: payload)

        // serializeHeader + payload == serialize()
        XCTAssertEqual(packet.serializeHeader() + payload, packet.serialize())

        // encrypt(header:payload:) decrypts identically to encrypt(serialize()).
        let splitEncrypted = try XCTUnwrap(
            SessionCrypto.encrypt(header: packet.serializeHeader(), payload: payload, using: key)
        )
        let decrypted = try XCTUnwrap(SessionCrypto.decrypt(splitEncrypted, using: key))
        let decoded = try XCTUnwrap(LocalCastPacket.deserialize(decrypted))
        XCTAssertEqual(decoded.type, .videoFrame)
        XCTAssertEqual(decoded.sequenceNumber, 77)
        XCTAssertEqual(decoded.timestamp, 1234.5)
        XCTAssertEqual(decoded.payload, payload)

        // sealCombined + 0x01 prefix decrypts directly via UnsafeRawBufferPointer overload.
        let combined = try XCTUnwrap(
            SessionCrypto.sealCombined(header: packet.serializeHeader(), payload: payload, using: key)
        )
        var wire = Data([SessionCrypto.encryptedFlag])
        wire.append(combined)
        let rawDecrypted = try XCTUnwrap(wire.withUnsafeBytes { SessionCrypto.decrypt($0, using: key) })
        XCTAssertEqual(rawDecrypted, packet.serialize())

        // Plaintext wrap/unwrap zero-copy slice round-trip.
        let plain = SessionCrypto.wrapPlaintext(header: packet.serializeHeader(), payload: payload)
        let unwrapped = try XCTUnwrap(SessionCrypto.unwrapPlaintext(plain))
        let plainDecoded = try XCTUnwrap(LocalCastPacket.deserialize(unwrapped))
        XCTAssertEqual(plainDecoded.payload, payload)

        // VideoAccessUnit.pictureBlock zero-copy CMBlockBuffer survives unit release
        // including for non-zero startIndex Data slices.
        let slices = [Data([0x26, 0x01, 0xAA, 0xBB, 0xCC]), Data([0x26, 0x01, 0x11, 0x22])]
        let body = VideoAccessUnit.lengthPrefixed(slices)
        let vps = Data([0x40, 0x01, 0x16])
        let sps = Data([0x42, 0x01, 0x15])
        let pps = Data([0x44, 0x01, 0x17])
        let fullPacket = Data(VideoAccessUnit.header(codec: .hevc, isKeyFrame: true))
            + VideoAccessUnit.lengthPrefixed([vps, sps, pps]) + body
        let offsetSlice = (Data([0xEE, 0xFF]) + fullPacket).dropFirst(2)

        let retainedBlock: CMBlockBuffer = try {
            let unit = try XCTUnwrap(VideoAccessUnit(data: offsetSlice))
            return try XCTUnwrap(unit.pictureBlock(codec: .hevc))
        }()

        var extracted = Data(count: CMBlockBufferGetDataLength(retainedBlock))
        try extracted.withUnsafeMutableBytes { buf in
            let status = CMBlockBufferCopyDataBytes(
                retainedBlock,
                atOffset: 0,
                dataLength: buf.count,
                destination: try XCTUnwrap(buf.baseAddress)
            )
            XCTAssertEqual(status, noErr)
        }
        XCTAssertEqual(extracted, body)
    }
}
