#if os(macOS)
import Foundation
import Darwin
import Network
import CryptoKit
import OSLog

// MARK: - UDPTransport BSD UDP Data Plane Integration

extension UDPTransport {
    struct BSDDestination {
        let socket: BSDUDPSocket
        let address: sockaddr_in?
    }

    /// Bind BSD UDP listener sockets on the trusted route's IPv4 source(s).
    /// Returns `true` when BSD listeners are live; throws bind errors such as
    /// `EADDRINUSE` so `startListeningAndWait` can retry cleanly.
    func startBSDListeners(port: UInt16, route: MetalRoute) throws -> Bool {
        let sources = port == 0 ? [route.source] : route.listenerSources
        var created: [BSDUDPSocket] = []
        for (index, source) in sources.enumerated() {
            do {
                let sock = try BSDUDPSocket.bind(sourceIPv4: source, port: port)
                created.append(sock)
            } catch {
                if index == 0 {
                    created.forEach { $0.close() }
                    throw error
                }
                logger.warning("BSD UDP listener could not bind secondary trusted IP \(source):\(port): \(error.localizedDescription)")
            }
        }
        guard !created.isEmpty else { return false }

        listenerStateLock.withLock {
            bsdListeners = created
        }
        let minSendBuf = created.map(\.sendBufferBytes).min() ?? 0
        activeBSDSendBufferBytes = minSendBuf

        for sock in created {
            logger.info("BSD UDP listener bound on \(sock.localSourceAddress):\(sock.localPort) (SO_SNDBUF=\(sock.sendBufferBytes), SO_RCVBUF=\(sock.receiveBufferBytes), VI=\(sock.serviceTypeApplied))")
            sock.startReceiving(
                on: queue,
                peerFilter: { !LocalLink.candidates([$0]).isEmpty },
                onDatagram: { [weak self, weak sock] bytes, endpoint, endpointKey in
                    guard let self, let sock else { return }
                    self.connectionsLock.withLock {
                        self.bsdPeerSockets[endpointKey] = sock
                    }
                    self.handleReceivedDatagram(bytes, from: endpoint)
                }
            )
        }
        return true
    }

    func detachAllBSDSockets() -> [BSDUDPSocket] {
        let listenerSockets = listenerStateLock.withLock { () -> [BSDUDPSocket] in
            let current = bsdListeners
            bsdListeners.removeAll()
            return current
        }
        let outgoingSockets = connectionsLock.withLock { () -> [BSDUDPSocket] in
            let outgoing = Array(bsdOutgoingSockets.values)
            bsdOutgoingSockets.removeAll()
            bsdPeerSockets.removeAll()
            bsdDestinations.removeAll()
            return outgoing
        }
        activeBSDSendBufferBytes = 0
        return listenerSockets + outgoingSockets
    }

    func configureBSDSchedulerHandlers(on scheduler: MediaSendScheduler) {
        scheduler.configureEndpointHandlers(
            isReady: { [weak self] endpointKey in
                guard let self else { return false }
                return self.connectionsLock.withLock {
                    guard let dest = self.bsdDestinations[endpointKey] else { return false }
                    return !dest.socket.isClosed
                }
            },
            send: { [weak self] batch, endpointKey in
                guard let self else { return }
                let dest = self.connectionsLock.withLock { self.bsdDestinations[endpointKey] }
                guard let dest else { return }
                self.sendBSDBurst(batch[...], on: dest.socket, to: dest.address)
            }
        )
    }

    /// Route `send(packet:to:)` through the BSD UDP data plane when active.
    /// Returns `true` if handled (or intentionally rejected by policy), or
    /// `false` to fall back transparently to `NWConnection`.
    func trySendViaBSD(
        packet: LocalCastPacket,
        to endpoint: NWEndpoint,
        endpointKey: String,
        forcePlaintext: Bool,
        isKeyFrame: Bool
    ) -> Bool {
        guard bsdDataPlaneEnabled else { return false }
        if plaintextMode == .viewer, packet.type == .disconnect {
            return disconnectBSDViewer(packet, endpointKey: endpointKey)
        }
        guard let destAddr = BSDUDPSocket.makeIPv4SockAddr(from: endpoint) else { return false }

        let target: BSDDestination?
        let listenerSocket = listenerStateLock.withLock { bsdListeners.first }
        if listenerSocket != nil {
            let replySocket = connectionsLock.withLock { bsdPeerSockets[endpointKey] } ?? listenerSocket
            guard let replySocket, !replySocket.isClosed else { return false }
            target = BSDDestination(socket: replySocket, address: destAddr)
        } else {
            guard let outgoing = resolveOrCreateBSDOutgoing(
                endpoint: endpoint,
                endpointKey: endpointKey,
                destAddr: destAddr
            ) else { return false }
            target = BSDDestination(socket: outgoing, address: nil)
        }
        guard let target else { return false }

        if plaintextMode == .viewer { connectionsLock.lock() }
        defer { if plaintextMode == .viewer { connectionsLock.unlock() } }
        guard plaintextMode != .viewer || !viewerDeparted else { return true }

        let keyAtEnqueue = forcePlaintext ? nil : sessionKey
        guard keyAtEnqueue != nil || plaintextMode.allows(packet.type) else { return true }

        connectionsLock.withLock { bsdDestinations[endpointKey] = target }
        sendQueue.async { [weak self] in
            self?.performBSDSend(
                packet: packet,
                target: target,
                endpointKey: endpointKey,
                key: keyAtEnqueue,
                isKeyFrame: isKeyFrame
            )
        }
        return true
    }

    private func resolveOrCreateBSDOutgoing(
        endpoint: NWEndpoint,
        endpointKey: String,
        destAddr: sockaddr_in
    ) -> BSDUDPSocket? {
        let existing: (departed: Bool, socket: BSDUDPSocket?) = connectionsLock.withLock {
            if viewerDeparted { return (true, nil) }
            if let cached = bsdOutgoingSockets[endpointKey], !cached.isClosed {
                return (false, cached)
            }
            return (false, nil)
        }
        if existing.departed { return nil }
        if let socket = existing.socket { return socket }

        guard let route = MetalTrust.shared.current,
              let peer = ClipboardBulkPeerAddress.hostString(from: endpoint),
              route.allows(peer) else { return nil }

        let peerPort = UInt16(bigEndian: destAddr.sin_port)
        guard let created = try? BSDUDPSocket.connect(
            sourceIPv4: route.source,
            peerIPv4: peer,
            peerPort: peerPort
        ) else {
            return nil
        }

        let installed: BSDUDPSocket? = connectionsLock.withLock {
            guard !viewerDeparted else { return nil }
            if let raced = bsdOutgoingSockets[endpointKey], !raced.isClosed {
                return raced
            }
            bsdOutgoingSockets[endpointKey] = created
            return created
        }
        guard let installed else {
            created.close()
            return nil
        }
        if installed !== created {
            created.close()
            return installed
        }

        if installed.sendBufferBytes > activeBSDSendBufferBytes {
            activeBSDSendBufferBytes = installed.sendBufferBytes
        }
        installed.startReceiving(
            on: queue,
            peerFilter: { host in
                host == peer && (MetalTrust.shared.current?.allows(host) ?? false)
            },
            onDatagram: { [weak self] bytes, sourceEndpoint, _ in
                self?.handleReceivedDatagram(bytes, from: sourceEndpoint)
            }
        )
        return installed
    }

    private func performBSDSend(
        packet: LocalCastPacket,
        target: BSDDestination,
        endpointKey: String,
        key: SymmetricKey?,
        isKeyFrame: Bool
    ) {
        statsLock.withLock { _sendCount += 1 }
        let media = mediaFrameKind(for: packet.type, isKeyFrame: isKeyFrame)
        let header = packet.serializeHeader()

        if let key, packet.type == .videoFrame,
           trySendBSDScatterVideo(
               header: header,
               payload: packet.payload,
               key: key,
               context: (target, endpointKey, media ?? .dependent)
           ) {
            return
        }

        let data: Data
        if let key {
            guard let encrypted = SessionCrypto.encrypt(header: header, payload: packet.payload, using: key) else {
                logger.error("Failed to encrypt packet of type \(packet.type.rawValue)")
                return
            }
            data = encrypted
        } else {
            data = SessionCrypto.wrapPlaintext(header: header, payload: packet.payload)
        }

        if packet.type != .mtuProbe, data.count + FragmentHeader.size > currentMaxPayloadSize {
            sendBSDFragmented(
                data: data,
                target: target,
                endpointKey: endpointKey,
                droppable: packet.type == .videoFrame,
                media: media
            )
            return
        }

        guard data.count <= Self.jumboPayloadSize - FragmentHeader.size else { return }
        let noFragmentData = FragmentHeader.unfragmented(data)
        if let media, let scheduler = scheduler() {
            if scheduler.canBypassIfIdle(forEndpoint: endpointKey, kind: media, pacing: .immediate) {
                sendBSDBurst([noFragmentData][...], on: target.socket, to: target.address)
            } else {
                scheduler.enqueue([noFragmentData], forEndpoint: endpointKey, kind: media)
            }
            return
        }
        _ = target.socket.sendSingle(
            noFragmentData,
            to: target.address,
            dontFragment: packet.type == .mtuProbe
        )
    }

    /// Zero-copy scatter-gather fast path for unpaced, non-FEC encrypted video
    /// frames over BSD UDP sockets: seals `[header | payload]` directly to
    /// AES-GCM `combined` and emits all fragments via `sendmsg_x` without
    /// allocating per-fragment `Data` objects or copying the frame.
    private func trySendBSDScatterVideo(
        header: Data,
        payload: Data,
        key: SymmetricKey,
        context: (target: BSDDestination, endpointKey: String, media: MediaSendScheduler.FrameKind)
    ) -> Bool {
        let state = fragmentLock.withLock { (_maxPayloadSize, _fecEnabled) }
        guard !state.1 else { return false }
        let encryptedLen = 1 + 12 + header.count + payload.count + 16
        guard encryptedLen + FragmentHeader.size > state.0 else { return false }

        let payloadSize = state.0 - FragmentHeader.size
        let totalCount = (encryptedLen + payloadSize - 1) / payloadSize
        let pacing = profilePacing(dataCount: totalCount, sendCount: totalCount, payloadSize: state.0)
        guard pacing == .immediate else { return false }
        if let scheduler = scheduler(),
           !scheduler.canBypassIfIdle(forEndpoint: context.endpointKey, kind: context.media, pacing: .immediate) {
            return false
        }

        guard totalCount <= Int(maxTotalFragments) else {
            signalOverCapacity(fragments: totalCount, limit: Int(maxTotalFragments))
            return true
        }
        guard let combined = SessionCrypto.sealCombined(header: header, payload: payload, using: key),
              combined.count + 1 == encryptedLen else {
            return true
        }
        let frameId = nextFrameId(droppable: true)
        let frame = BSDUDPSocket.ScatterFrame(
            prefixByte: SessionCrypto.encryptedFlag,
            payload: combined,
            frameId: frameId,
            payloadSize: payloadSize,
            totalFragments: UInt16(totalCount)
        )
        let sent = context.target.socket.sendFragmentedScatter(frame, to: context.target.address)
        recordSentDiagnostics(datagrams: totalCount, failures: max(0, totalCount - sent))
        return true
    }

    private func sendBSDFragmented(
        data: Data,
        target: BSDDestination,
        endpointKey: String,
        droppable: Bool,
        media: MediaSendScheduler.FrameKind?
    ) {
        guard let fragmented = fragment(data, droppable: droppable) else { return }
        if let media, let scheduler = scheduler() {
            if scheduler.canBypassIfIdle(forEndpoint: endpointKey, kind: media, pacing: fragmented.pacing) {
                sendBSDBurst(fragmented.datagrams[...], on: target.socket, to: target.address)
            } else {
                scheduler.enqueue(fragmented.datagrams, forEndpoint: endpointKey, kind: media, pacing: fragmented.pacing)
            }
        } else if fragmented.pacing == .immediate {
            sendBSDBurst(fragmented.datagrams[...], on: target.socket, to: target.address)
        } else {
            paceBSDFragments(
                fragmented.datagrams,
                target: target,
                batchSize: fragmented.pacing.batchSize,
                gapMicros: fragmented.pacing.gapMicros
            )
        }
    }

    func sendBSDBurst(_ fragments: ArraySlice<Data>, on socket: BSDUDPSocket, to destination: sockaddr_in?) {
        let sent = socket.sendBatch(fragments, to: destination)
        recordSentDiagnostics(datagrams: fragments.count, failures: max(0, fragments.count - sent))
    }

    private func paceBSDFragments(
        _ fragments: [Data],
        target: BSDDestination,
        batchSize: Int,
        gapMicros: Int
    ) {
        let total = fragments.count
        let gap = DispatchTimeInterval.microseconds(gapMicros)
        func drain(from start: Int) {
            let end = min(start + batchSize, total)
            self.sendBSDBurst(fragments[start..<end], on: target.socket, to: target.address)
            if end < total {
                paceQueue.asyncAfter(deadline: .now() + gap) { drain(from: end) }
            }
        }
        paceQueue.async { drain(from: 0) }
    }

    func disconnectBSDViewer(_ packet: LocalCastPacket, endpointKey: String) -> Bool {
        let socket: BSDUDPSocket? = connectionsLock.withLock {
            guard let existing = bsdOutgoingSockets[endpointKey] else { return nil }
            guard !viewerDeparted else { return nil }
            viewerDeparted = true
            bsdDestinations.removeValue(forKey: endpointKey)
            return bsdOutgoingSockets.removeValue(forKey: endpointKey) ?? existing
        }
        guard let socket else { return false }
        let key = sessionKey
        let queue = sendQueue
        queue.async {
            guard !socket.isClosed,
                  let drain = ViewerDisconnectDrain(
                      packet: packet,
                      key: key,
                      send: { data, completed in
                          _ = socket.sendSingle(data, to: nil, dontFragment: false)
                          queue.async { completed() }
                      },
                      cancel: { socket.close() }
                  ) else {
                socket.close()
                return
            }
            drain.start { milliseconds, action in
                queue.asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { action() }
            }
        }
        return true
    }
}

// MARK: - macOS NWListener Fallback Lifecycle

extension UDPTransport {
    private struct ListenerTransition {
        let isActive: Bool
        let readyWaiter: ((Result<Void, Error>) -> Void)?
        let cancelWaiters: [() -> Void]
        let notifyFailed: Bool
    }

    func waitForListenerReady(_ listener: NWListener, timeout: TimeInterval) async throws {
        let id = ObjectIdentifier(listener)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let gate = OneShotTimeoutGate<Result<Void, Error>> { continuation.resume(with: $0) }
            let immediate: Result<Void, Error>? = listenerStateLock.withLock {
                guard listeners.contains(where: { $0 === listener }) else {
                    return .failure(CancellationError())
                }
                switch _listenerStates[id] {
                case .ready: return .success(())
                case .failed(let error), .waiting(let error): return .failure(error)
                case .cancelled: return .failure(CancellationError())
                default:
                    listenerReadyWaiters[id] = { result in gate.finish(result) }
                    return nil
                }
            }
            if let immediate {
                gate.finish(immediate)
                return
            }

            let timer = Task.detached { [weak self] in
                let nanos = UInt64(max(1, (timeout * 1_000_000_000).rounded()))
                try? await Task.sleep(nanoseconds: nanos)
                self?.listenerStateLock.withLock {
                    _ = self?.listenerReadyWaiters.removeValue(forKey: id)
                }
                gate.finish(.failure(LocalCastError.connectionFailed("Timed out waiting for UDP listener to become ready.")))
            }
            gate.attach(timer: timer)
        }
    }

    func attachListener(_ listener: NWListener, source: String, isPrimary: Bool) {
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            self.handleListenerStateUpdate(state, for: listener, source: source, isPrimary: isPrimary)
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleIncomingConnection(connection)
        }
        listener.start(queue: queue)
    }

    private func handleListenerStateUpdate(_ state: NWListener.State, for listener: NWListener, source: String, isPrimary: Bool) {
        let id = ObjectIdentifier(listener)
        let transition = listenerStateLock.withLock { () -> ListenerTransition in
            let isActive = listeners.contains(where: { $0 === listener })
            if isActive { _listenerStates[id] = state }
            switch state {
            case .ready where isActive:
                _listenerWasReady.insert(id)
                return ListenerTransition(
                    isActive: true,
                    readyWaiter: listenerReadyWaiters.removeValue(forKey: id),
                    cancelWaiters: [],
                    notifyFailed: false
                )
            case .waiting where isActive:
                return ListenerTransition(
                    isActive: true,
                    readyWaiter: listenerReadyWaiters.removeValue(forKey: id),
                    cancelWaiters: [],
                    notifyFailed: _listenerWasReady.contains(id) && isPrimary
                )
            case .failed where isActive:
                let allDead = listeners.allSatisfy { item in
                    switch _listenerStates[ObjectIdentifier(item)] {
                    case .failed, .cancelled: return true
                    default: return false
                    }
                }
                return ListenerTransition(
                    isActive: true,
                    readyWaiter: listenerReadyWaiters.removeValue(forKey: id),
                    cancelWaiters: [],
                    notifyFailed: isPrimary || allDead
                )
            case .cancelled:
                let ready = listenerReadyWaiters.removeValue(forKey: id)
                let cancels = listenerCancelWaiters.removeValue(forKey: id) ?? []
                _listenerWasReady.remove(id)
                _listenerStates.removeValue(forKey: id)
                return ListenerTransition(isActive: isActive, readyWaiter: ready, cancelWaiters: cancels, notifyFailed: false)
            default:
                return ListenerTransition(isActive: isActive, readyWaiter: nil, cancelWaiters: [], notifyFailed: false)
            }
        }
        deliverListenerTransition(transition, state: state, listener: listener, source: source)
    }

    private func deliverListenerTransition(
        _ transition: ListenerTransition,
        state: NWListener.State,
        listener: NWListener,
        source: String
    ) {
        if let readyWaiter = transition.readyWaiter {
            switch state {
            case .ready: readyWaiter(.success(()))
            case .waiting(let error), .failed(let error): readyWaiter(.failure(error))
            default: readyWaiter(.failure(CancellationError()))
            }
        }
        for waiter in transition.cancelWaiters { waiter() }
        guard transition.isActive else { return }

        switch state {
        case .ready:
            if let boundPort = listener.port {
                logger.info("UDP transport listening on \(source):\(boundPort.rawValue)")
            }
        case .waiting(let error) where transition.notifyFailed:
            logger.error("UDP listener on \(source) fell back to waiting (\(error.localizedDescription)) — notifying owner to rebind")
            onListenerFailed?()
        case .failed(let error):
            if transition.notifyFailed {
                logger.error("UDP listener on \(source) failed: \(error.localizedDescription) — notifying owner to rebind")
                onListenerFailed?()
            } else {
                logger.warning("Secondary UDP listener on \(source) failed: \(error.localizedDescription)")
            }
        default:
            break
        }
    }

    private func handleIncomingConnection(_ connection: NWConnection) {
        guard let peer = ClipboardBulkPeerAddress.hostString(from: connection.endpoint),
              !LocalLink.candidates([peer]).isEmpty else {
            connection.cancel()
            return
        }
        let endpointKey = describeEndpoint(connection.endpoint)
        connectionsLock.withLock { incomingConnections[endpointKey] = connection }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.logger.info("Client connected: \(endpointKey)")
                self.receive(on: connection, endpointKey: endpointKey)
                self.delegate?.udpTransport(self, clientDidConnect: connection.endpoint, connection: connection)
            case .failed(let error):
                self.logger.error("UDP connection failed: \(error.localizedDescription)")
                self.removeIncomingConnection(connection, endpointKey: endpointKey)
            case .cancelled:
                self.removeIncomingConnection(connection, endpointKey: endpointKey)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }
}
#endif
