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
}
