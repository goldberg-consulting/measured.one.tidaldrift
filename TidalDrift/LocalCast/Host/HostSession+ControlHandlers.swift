import Foundation
import AppKit
import Network
import OSLog

// MARK: - Auth handshake and remote-control packet handlers
//
// Split from HostSession.swift for file size; these are the self-contained
// handlers dispatched from `udpTransport(_:didReceivePacket:...)`. Session
// state they touch goes through the lock-backed properties on HostSession.

extension HostSession {

    // MARK: - Auth Handshake (Host Side)

    /// Re-arm the handshake after the previous client goes away. The transport
    /// drops every plaintext packet while a key is installed, so without this
    /// reset a new client's authRequest could never be processed.
    func resetAuthForNewClient() {
        guard hostPassword != nil else { return }
        authState = .waitingForAuth
        pairing = nil
        transport.sessionKey = nil
        logger.info("🔐 Auth re-armed, waiting for new client")
    }

    func handleAuthRequest(payload: Data, from endpoint: NWEndpoint) {
        guard let password = hostPassword, authState == .waitingForAuth,
              let (nonce, _) = SessionCrypto.parseAuthRequest(payload),
              authAttemptsAllowed(), authRequestLimiter.shouldAllow() else { return }
        let challenge: HostPairing
        if let active = pairing, active.isCurrent(for: endpoint), active.clientNonce == nonce {
            challenge = active
        } else {
            guard let fresh = HostPairing(request: payload, password: password, from: endpoint),
                  isRunning, authState == .waitingForAuth else { return }
            pairing = fresh
            challenge = fresh
        }
        let packet = LocalCastPacket(type: .authChallenge, sequenceNumber: 0,
                                     timestamp: Date().timeIntervalSince1970, payload: challenge.payload)
        transport.send(packet: packet, to: endpoint)
        for delay in [0.4, 1.0] {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isRunning, self.authState == .waitingForAuth,
                      self.pairing?.key == challenge.key else { return }
                self.transport.send(packet: packet, to: endpoint)
            }
        }
    }

    func handleAuthComplete(payload: Data, from endpoint: NWEndpoint) {
        guard isRunning, authState == .waitingForAuth, authAttemptsAllowed(),
              let challenge = pairing, challenge.isCurrent(for: endpoint) else { return }
        guard challenge.verifies(payload) else {
            noteAuthFailure()
            return
        }
        resetAuthFailures()
        pairing = nil
        transport.sessionKey = challenge.key
        setActiveClient(endpoint: endpoint, connection: nil)
        authState = .authenticated
        declareRemoteUserActivity()
        logger.info("🔐 Client authenticated, encryption enabled")

        // Send authSuccess (encrypted with session key now that transport has the key)
        let successPacket = LocalCastPacket(
            type: .authSuccess,
            sequenceNumber: 0,
            timestamp: CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970,
            payload: Data("AUTH-SUCCESS".utf8)
        )
        transport.send(packet: successPacket, to: endpoint)

        // authSuccess is a single UDP datagram, and once the key is installed
        // the client's plaintext authComplete retransmits are dropped at the
        // transport, so a lost authSuccess cannot be recovered reactively. It
        // would deadlock the session in the worst way: both sides hold the key
        // and video flows, but the client never starts heartbeats, so the host
        // idle-drops it after it appeared to work. Resend a couple
        // of times; the client ignores duplicates.
        for delay in [0.4, 1.2] {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isRunning, self.authState == .authenticated,
                      self.sessionKey == challenge.key else { return }
                self.transport.send(packet: successPacket, to: endpoint)
            }
        }

        beginCaptureForClient()
        updateCursorShapeSync()
        startClipboardSyncIfEligible()
        drivePathMTUProbeIfNeeded()
    }

    // MARK: - Auth brute-force throttle
    //
    // The pairing key is derived from the host password, so every failed
    // proof is a password guess. A LAN peer could otherwise stream guesses
    // at the host as fast as the round trip allows. After a handful of
    // consecutive failures the host ignores auth traffic for a cooldown.

    /// Whether a handshake packet may be processed right now.
    func authAttemptsAllowed() -> Bool {
        authThrottleLock.lock()
        defer { authThrottleLock.unlock() }
        return Date() >= authCooldownUntil
    }

    func noteAuthFailure() {
        authThrottleLock.lock()
        defer { authThrottleLock.unlock() }
        authFailureCount += 1
        if authFailureCount >= Self.authMaxFailures {
            authFailureCount = 0
            authCooldownUntil = Date().addingTimeInterval(Self.authCooldownSeconds)
            logger.warning("🔐 \(Self.authMaxFailures) failed auth attempts — ignoring handshakes for \(Int(Self.authCooldownSeconds))s")
        }
    }

    func resetAuthFailures() {
        authThrottleLock.lock()
        authFailureCount = 0
        authCooldownUntil = .distantPast
        authThrottleLock.unlock()
    }

    // MARK: - Window Resize

    func handleWindowResize(payload: Data) {
        guard payload.count >= 16 else { return }

        let (width, height) = payload.withUnsafeBytes { raw -> (Double, Double) in
            let wBits = raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self).bigEndian
            let hBits = raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self).bigEndian
            return (Double(bitPattern: wBits), Double(bitPattern: hBits))
        }
        guard width.isFinite, height.isFinite,
              (64...16384).contains(width), (64...16384).contains(height) else {
            logger.warning("📐 Resize request rejected: \(width)x\(height) out of range")
            return
        }

        switch captureTarget {
        case .fullDisplay:
            // Nothing to resize in full display mode
            return
        case .window, .app:
            break
        }

        guard let pid = targetPID else {
            logger.warning("📐 Resize requested but no target PID stored")
            return
        }

        if isLoopbackConnection {
            // On loopback, resizing would fight with the user's own window.
            lcDebug("📐 HostSession: Loopback — skipping remote resize")
            return
        }

        logger.info("📐 Resizing remote window (PID \(pid)) to \(Int(width))x\(Int(height))")
        inputInjector.resizeWindow(pid: pid, to: CGSize(width: width, height: height))
    }

    // MARK: - Focus App

    /// Bring a remote app to the foreground. Payload is a JSON-encoded FocusRequest.
    func handleFocusAppRequest(payload: Data) {
        struct FocusRequest: Decodable {
            let processID: pid_t
            let appName: String?
        }

        guard let request = try? JSONDecoder().decode(FocusRequest.self, from: payload) else {
            logger.warning("focusAppRequest: could not decode payload")
            return
        }
        guard allowedAppPIDs.contains(request.processID) else {
            logger.warning("focusAppRequest: rejected PID \(request.processID), not in last app list")
            return
        }

        logger.info("🎯 Focus request: '\(request.appName ?? "PID \(request.processID)")' (PID \(request.processID))")
        inputInjector.focusApp(pid: request.processID)
    }

    // MARK: - App Isolation (VNC single-app mode)

    func handleIsolateAppRequest(payload: Data) {
        struct IsolateRequest: Decodable {
            let processID: pid_t
            let appName: String?
        }

        guard let request = try? JSONDecoder().decode(IsolateRequest.self, from: payload) else {
            logger.warning("isolateAppRequest: could not decode payload")
            return
        }
        guard allowedAppPIDs.contains(request.processID) else {
            logger.warning("isolateAppRequest: rejected PID \(request.processID), not in last app list")
            return
        }

        logger.info("🔒 Isolate request: '\(request.appName ?? "PID \(request.processID)")' (PID \(request.processID))")
        inputInjector.isolateApp(pid: request.processID)
    }

    func handleRestoreAppsRequest() {
        logger.info("🔓 Restore apps request")
        inputInjector.restoreApps()
    }

    func handleQualityUpdate(payload: Data) {
        guard let update = try? JSONDecoder().decode(QualityUpdatePayload.self, from: payload) else {
            logger.warning("qualityUpdate: could not decode payload")
            return
        }
        let tuning = StreamingTuning()
        tuning.apply(update)
        logger.info("🎚️ Quality update from client: q=\(update.quality), fps=\(tuning.effectiveFps), bitrate=\(tuning.effectiveBitrateMbps)Mbps")
        updateStreamingQuality(tuning)
    }

    func receiveDisplayProfile(_ profile: ViewerDisplayProfile) {
        let previousColorProfile = effectiveColorProfile
        guard let clean = profile.sanitized, storeViewerDisplayProfileIfAuthenticated(clean) else { return }
        let nextColorProfile = effectiveColorProfile
        logger.info("🖥️ Viewer display profile: \(clean.pixelWidth)x\(clean.pixelHeight) @\(clean.maxRefreshRate)Hz (\(clean.scaleFactor)x, main10=\(clean.supportsHEVCMain10), main42210=\(clean.supportsHEVCMain42210), negotiated=\(nextColorProfile.rawValue))")
        guard isCaptureActive else { return }
        let needsVirtualDisplayRebuild: Bool
        if configuration.matchViewerDisplay, !isLoopbackConnection, case .fullDisplay = captureTarget {
            needsVirtualDisplayRebuild = virtualDisplay.activeSpec != VirtualDisplaySpec(profile: clean)
        } else {
            needsVirtualDisplayRebuild = false
        }
        let needsColorRebuild = nextColorProfile != previousColorProfile
        if needsVirtualDisplayRebuild || needsColorRebuild {
            Task { [weak self] in
                guard let self, self.isRunning, self.hasActiveClient else { return }
                await self.retarget(to: self.captureTarget)
            }
        }
    }
}
