import Foundation
import Network
import OSLog

// MARK: - Path-MTU probing & recoverable capacity ladder (P2 throughput)
//
// Split from HostSession.swift to keep the main session file well under
// SwiftLint's file-length limit while sharing synchronized transport-profile
// and capacity-ladder state.

extension HostSession {

    // MARK: - Path-MTU Probing

    var validatedPathMTU: Int? {
        profileLock.withLock { mtuProber.validatedPathMTU }
    }

    func resetPathMTUProbe(reapplyProfile: Bool = true) {
        profileLock.lock()
        let hadValidated = mtuProber.validatedPathMTU != nil || mtuProber.state != .idle
        mtuProber.reset()
        if reapplyProfile && hadValidated {
            applyTransportProfileLocked()
        }
        profileLock.unlock()
    }

    /// Emit the next unfragmented Path-MTU probe when Fast LAN is active for an
    /// authenticated viewer. Safe to call from telemetry ticks or auth completion.
    @discardableResult
    func drivePathMTUProbeIfNeeded(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> PathMTUProber.ProbeRequest? {
        guard isRunning, access == .authenticated, let endpoint = clientEndpoint else { return nil }
        let request: PathMTUProber.ProbeRequest? = profileLock.withLock {
            guard _fastLANActive else { return nil }
            return mtuProber.nextProbe(at: now)
        }
        guard let request else { return nil }

        let packet = LocalCastPacket(
            type: .mtuProbe,
            sequenceNumber: UInt32(request.probeID),
            timestamp: Date().timeIntervalSince1970,
            payload: request.payload
        )
        if let connection = clientConnection {
            transport.send(packet: packet, on: connection)
        } else {
            transport.send(packet: packet, to: endpoint)
        }
        logger.debug("📏 Sent Path-MTU probe #\(request.probeID) (\(request.datagramBytes) B, target MTU \(request.targetMTU))")
        return request
    }

    func handleMTUProbeAck(payload: Data, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard case .ack(let probeID, let receivedBytes) = PathMTUProber.decode(payload) else { return }
        let validated: Int? = profileLock.withLock {
            guard _fastLANActive else { return nil }
            let newlyValidated = mtuProber.receiveAck(probeID: probeID, receivedDatagramBytes: receivedBytes)
            if let newlyValidated, newlyValidated >= PathMTUProber.jumboPathMTU {
                applyTransportProfileLocked()
            }
            return newlyValidated
        }
        guard let validated else { return }
        logger.info("📏 Path-MTU validated: \(validated) B (ack reported \(receivedBytes) B datagram)")
        if validated >= PathMTUProber.jumboPathMTU {
            promoteCapacityLadderForJumboMTU(at: now)
        } else {
            drivePathMTUProbeIfNeeded(at: now)
        }
    }

    // MARK: - Recoverable Capacity Resolution Ladder

    /// Must be called on `adaptiveQueue`.
    func observeCapacityLadderTelemetry(droppedFrames: Int, at now: TimeInterval) {
        if droppedFrames > 0 {
            capacityLock.withLock { _capacityLadder.observeDrop(at: now) }
            return
        }
        let atCeiling = bitratePolicy.isAtCapacityCeiling
        let transition: Int?? = capacityLock.withLock {
            _capacityLadder.observeCleanTick(at: now, atCapacityCeiling: atCeiling)
        }
        guard case .some(let newCap) = transition else { return }
        bitratePolicy.relaxCapacityCeiling(full: newCap == nil, at: now)
        capacityBitrateCuts = 0
        applyAdaptiveBitrate()
        let label = newCap.map(String.init) ?? "uncapped"
        logger.info("📐 Capacity ladder recovered after clean telemetry: cap → \(label)")
        restartCaptureForCapacityChange()
    }

    /// Clear any capacity resolution cap immediately when Path-MTU probing
    /// unlocks 8900 B jumbo frames (~44 MB single-frame ceiling).
    func promoteCapacityLadderForJumboMTU(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        adaptiveQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            let promoted = self.capacityLock.withLock { self._capacityLadder.promoteForJumboMTU() }
            self.bitratePolicy.relaxCapacityCeiling(full: true, at: now)
            self.capacityBitrateCuts = 0
            self.applyAdaptiveBitrate()
            guard promoted else { return }
            self.logger.info("🚀 Jumbo MTU unlocked: cleared capacity resolution cap")
            self.restartCaptureForCapacityChange()
        }
    }

    /// Rebuild capture when the capacity ladder changes rungs while a stream is live.
    func restartCaptureForCapacityChange() {
        guard isCaptureActive else { return }
        let shouldRestart: Bool = capacityLock.withLock {
            guard !_capacityRestartInFlight else { return false }
            _capacityRestartInFlight = true
            return true
        }
        guard shouldRestart else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.retarget(to: self.captureTarget)
            self.capacityRestartInFlight = false
        }
    }

    // MARK: - Transport Profile & Fast LAN FEC Policy

    /// Bypass scalar Swift GF(256) FEC whenever Fast LAN is active (both explicit
    /// `.fastLAN` and `.auto`-promoted) unless sustained packet loss re-arms it.
    static func shouldEnableFEC(configured: Bool, fastLANActive: Bool, fastLANLossFallback: Bool = false) -> Bool {
        configured && (!fastLANActive || fastLANLossFallback)
    }

    /// Push the current `_fastLANActive` decision to the transport and encoder.
    /// Must be called with `profileLock` held.
    func applyTransportProfileLocked() {
        let active = _fastLANActive
        if !active {
            mtuProber.reset()
            fastLANFECOverride = false
            fastLANLossTicks = 0
            fastLANCleanTicks = 0
        }
        let validatedMTU = active ? mtuProber.validatedPathMTU : nil
        let jumbo = active && mtuProber.hasValidatedJumbo
        transport.setFastLAN(active, jumbo: jumbo, validatedPathMTU: validatedMTU)
        transport.fecEnabled = Self.shouldEnableFEC(
            configured: configuration.forwardErrorCorrection,
            fastLANActive: active,
            fastLANLossFallback: fastLANFECOverride
        )
        let ceiling = active ? transport.keyframeByteCeiling() : nil
        encoder.setFastLAN(keyframeCeilingBytes: ceiling)
        if withCaptureState({ captureActive }) {
            adaptiveQueue.async { [weak self] in self?.applyAdaptiveBitrate() }
        }
    }

    /// Resolve the configured profile into the initial `_fastLANActive` decision.
    func applyConfiguredTransportProfile() {
        profileLock.lock()
        defer { profileLock.unlock() }
        autoGoodTicks = 0
        autoBadTicks = 0
        fastLANFECOverride = false
        fastLANLossTicks = 0
        fastLANCleanTicks = 0
        switch configuration.transportProfile {
        case .fastLAN: _fastLANActive = true
        case .resilient, .auto: _fastLANActive = false
        }
        applyTransportProfileLocked()
    }

    /// Auto controller: promote to Fast LAN after clean low-RTT telemetry
    /// (1 tick on sub-1ms wired LAN, or 3 clean <1.5ms ticks) and revert on
    /// sustained loss or rising RTT. On explicit Fast LAN, adaptively re-arm
    /// FEC only if consecutive packet drops appear.
    func updateAutoTransportProfile(_ telemetry: LocalCastClientTelemetry) {
        profileLock.lock()
        defer { profileLock.unlock() }
        if configuration.transportProfile == .fastLAN && _fastLANActive {
            updateExplicitFastLANFEC(droppedPerSec: telemetry.droppedPerSec)
            return
        }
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
                let ticksNeeded = rtt < Self.autoSubMsRTTms ? 1 : Self.autoGoodTicksNeeded
                if autoGoodTicks >= ticksNeeded {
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

    private func updateExplicitFastLANFEC(droppedPerSec: Int) {
        if droppedPerSec > 0 {
            fastLANLossTicks += 1
            fastLANCleanTicks = 0
            if !fastLANFECOverride && fastLANLossTicks >= Self.fastLANFECRearmLossTicks {
                fastLANFECOverride = true
                applyTransportProfileLocked()
                logger.info("🛡️ Fast LAN: re-armed FEC after \(self.fastLANLossTicks) consecutive loss ticks")
            }
        } else {
            fastLANLossTicks = 0
            if fastLANFECOverride {
                fastLANCleanTicks += 1
                if fastLANCleanTicks >= Self.fastLANFECClearCleanTicks {
                    fastLANFECOverride = false
                    fastLANCleanTicks = 0
                    applyTransportProfileLocked()
                    logger.info("🚀 Fast LAN: bypassed FEC after \(Self.fastLANFECClearCleanTicks) clean ticks")
                }
            }
        }
    }

    // MARK: - Remote Cursor Shape Sync

    func updateCursorShapeSync() {
        let shouldSync = isRunning && hasActiveClient && access == .authenticated
            && !isLoopbackConnection && !configuration.captureCursor
        if shouldSync {
            if cursorMonitor == nil {
                cursorMonitor = HostCursorMonitor { [weak self] message in
                    self?.sendCursorShape(message)
                }
            }
            cursorMonitor?.start()
        } else {
            cursorMonitor?.stop()
        }
    }

    private func sendCursorShape(_ message: CursorShapeMessage) {
        guard isRunning, access == .authenticated, let endpoint = clientEndpoint else { return }
        let packet = LocalCastPacket(
            type: .cursorShape,
            sequenceNumber: 0,
            timestamp: Date().timeIntervalSince1970,
            payload: message.serialize()
        )
        if let connection = clientConnection {
            transport.send(packet: packet, on: connection)
        } else {
            transport.send(packet: packet, to: endpoint)
        }
    }
}
