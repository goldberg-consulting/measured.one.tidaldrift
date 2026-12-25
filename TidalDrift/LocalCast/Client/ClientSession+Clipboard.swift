import AppKit
import Foundation

// MARK: - Client-side clipboard sync and drop/paste handling
//
// Split from ClientSession.swift to keep the core session file well under
// SwiftLint's file-length limit while sharing synchronized clipboard state.

extension ClientSession {
    @MainActor
    func setDropStatus(_ message: String?, kind: ClipboardActionStatusKind = .error, progress: Double? = nil) {
        dropStatusClearTask?.cancel()
        dropStatusClearTask = nil
        dropStatus = message
        dropProgress = progress

        guard let message, !message.isEmpty, kind != .inProgress else { return }
        let delay = kind == .success ? dropStatusSuccessClearDelay : dropStatusErrorClearDelay
        guard delay > 0 else {
            dropStatus = nil
            dropProgress = nil
            return
        }
        let nanoseconds = UInt64(delay * 1_000_000_000)
        dropStatusClearTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard let self, self.dropStatus == message else { return }
            self.dropStatus = nil
            self.dropProgress = nil
            self.dropStatusClearTask = nil
        }
    }

    @MainActor
    func receiveDrop(from pasteboard: NSPasteboard, at point: ClipboardDropPoint? = nil) -> Bool {
        let urls = pasteboard.clipboardFileURLs
        let hasFiles = !urls.isEmpty
        if hasFiles && (!remoteSupportsTargetedDrops || point == nil) {
            setDropStatus("Update both Macs to drop files at their remote destination.", kind: .error)
            return false
        }
        let hasDirectory = urls.contains { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).map {
                $0.isDirectory == true && $0.isSymbolicLink != true
            } == true
        }
        if hasDirectory && !remoteSupportsLargeBulkChunks {
            setDropStatus("Update the host Mac to drop folders in LocalCast.", kind: .error)
            return false
        }
        guard canControl, remoteSupportsDrops,
              clipboardEngine?.receiveDrop(from: pasteboard, at: point) == true else {
            let alert = NSAlert()
            alert.messageText = "LocalCast could not accept this drop"
            alert.informativeText =
                "Both Macs need a version supporting LocalCast drops. Connect with a password and enable "
                + "clipboard sync on both Macs. Drop regular files, folders, text, or images within the "
                + "transfer limit (1 GiB / 512 items); symbolic links are not supported."
            alert.runModal()
            return false
        }
        if !hasFiles {
            setDropStatus("Clipboard content offered — press Paste after it reaches the host.", kind: .success)
        }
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
            setDropStatus("Paste is unavailable while LocalCast reconnects.", kind: .error)
            return
        }
        guard let board = NSPasteboard.general as NSPasteboard? else {
            setDropStatus("The Mac clipboard is unavailable.", kind: .error)
            return
        }
        if Self.shouldPasteExistingRemoteClipboard(
            remoteCopyChangeCount: remoteCopyChangeCount,
            currentChangeCount: board.changeCount,
            clipboardFromPeer: clipboardEngine?.isCurrentClipboardFromPeer == true
        ) {
            sendInput(.keyDown(keyCode: 9, modifiers: modifiers))
            sendInput(.keyUp(keyCode: 9, modifiers: modifiers))
            return
        }
        remoteCopyChangeCount = nil
        guard remoteSupportsPaste else {
            setDropStatus("Update the host to support synchronized Paste in LocalCast.", kind: .error)
            return
        }
        guard remoteAccessibilityGranted != false else {
            setDropStatus("Enable Accessibility for TidalDrift on the host to paste.", kind: .error)
            return
        }
        guard clipboardEngine?.sendPaste(modifiers: modifiers) == true else {
            setDropStatus(
                "Paste was not sent. Enable Clipboard Sync and copy supported text, an image, or regular "
                + "files; files and large copies require a password.",
                kind: .error
            )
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

    @MainActor
    func startClipboardSync() {
        guard authenticated, transport.sessionKey != nil, !isAuthenticating, !reauthInProgress else { return }
        // A loopback session (viewing this same Mac) would have both roles
        // watching one pasteboard.
        if let host = resolvedHostAddress,
           host == "127.0.0.1" || host == "::1" || host == NetworkUtils.getLocalIPAddress() {
            return
        }

        guard let engine = clipboardEngine ?? ClipboardSyncEngine() else { return }
        clipboardEngine = engine
        engine.actionStatusChanged = { [weak self] message, kind in
            self?.setDropStatus(message, kind: kind, progress: nil)
        }
        engine.allowFolderDrops = { [weak self] in
            self?.remoteSupportsLargeBulkChunks == true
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
        engine.publishDropOutbound = { [weak self] outbound in
            guard let self else { return }
            self.clipboardOutboundLock.lock()
            self.clipboardDropOutbound = outbound
            self.clipboardOutboundLock.unlock()
        }
        engine.cancelDropOutbound = { [weak self] in
            guard let self else { return }
            self.clipboardOutboundLock.lock()
            self.clipboardDropOutbound = nil
            self.clipboardOutboundLock.unlock()
            self.clipboardDropBulk.cancelActive()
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
                        cacheDir: ClipboardStagingCleanup.defaultRoot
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

    func stopClipboardSync() {
        // Recovery clears the transport key immediately after this call. An
        // asynchronous stop leaves the retry task able to send in that gap.
        if Thread.isMainThread {
            MainActor.assumeIsolated { stopClipboardSyncOnMain() }
        } else {
            DispatchQueue.main.sync { self.stopClipboardSyncOnMain() }
        }
    }

    @MainActor
    func stopClipboardSyncOnMain() {
        dropStatusClearTask?.cancel()
        dropStatusClearTask = nil
        dropProgress = nil
        clipboardEngine?.stop()
        remoteCopyChangeCount = nil
        clipboardBulk.cancelActive()
        clipboardDropBulk.cancelActive()
        clipboardOutboundLock.lock()
        clipboardOutbound = nil
        clipboardDropOutbound = nil
        recentFetchTokens.removeAll()
        clipboardOutboundLock.unlock()
    }

    @MainActor
    func sendClipboardUpdate(_ payload: ClipboardUpdatePayload) {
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

    /// The host asked for our offered content (its user pasted, dropped files,
    /// or is eagerly resolving an image/text offer). Triple-sent, so dedup by token.
    func handleClipboardFetchRequest(token: Data) {
        guard ClipboardSyncPreferences.isEnabledSnapshot() else { return }

        let now = Date()
        clipboardOutboundLock.lock()
        recentFetchTokens.removeAll { now.timeIntervalSince($0.at) > 2.0 }
        if recentFetchTokens.contains(where: { $0.token == token }) {
            clipboardOutboundLock.unlock()
            return
        }
        recentFetchTokens.append((token, now))
        let dropMatch = clipboardDropOutbound.flatMap {
            SessionCrypto.constantTimeEquals($0.token, token) ? $0 : nil
        }
        let clipboardMatch = clipboardOutbound.flatMap {
            SessionCrypto.constantTimeEquals($0.token, token) ? $0 : nil
        }
        clipboardOutboundLock.unlock()

        let isDrop = dropMatch != nil
        guard let outbound = dropMatch ?? clipboardMatch,
              let host = resolvedHostAddress else { return }
        let key = transport.sessionKey.map(SessionCrypto.deriveClipboardKey)
        let maxChunk = remoteSupportsLargeBulkChunks ? ClipboardBulkFraming.chunkSize : ClipboardBulkFraming.legacyChunkSize
        let client = isDrop ? clipboardDropBulk : clipboardBulk

        let reportProgress: (@Sendable (Int64, Int64) -> Void)?
        if isDrop {
            let weakSession = WeakClientSessionBox(self)
            reportProgress = { sent, total in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        weakSession.session?.reportDropProgress(sent: sent, total: total)
                    }
                }
            }
        } else {
            reportProgress = nil
        }

        Task<Void, Never> {
            do {
                try await client.push(
                    content: outbound.content,
                    manifest: outbound.manifest,
                    token: token,
                    host: host,
                    key: key,
                    maxChunkSize: maxChunk,
                    progress: reportProgress
                )
            } catch {
                lcDebug("📋 ClientSession: clipboard push failed: \(error.localizedDescription)")
            }
        }
    }

    @MainActor
    private func reportDropProgress(sent: Int64, total: Int64) {
        guard total > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(sent) / Double(total)))
        if sent >= total {
            setDropStatus("Saving dropped files on host…", kind: .inProgress, progress: 1.0)
        } else {
            let pct = Int((fraction * 100).rounded())
            let sentText = ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)
            let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            setDropStatus("Dropping files… \(pct)% (\(sentText) / \(totalText))", kind: .inProgress, progress: fraction)
        }
    }
}

private final class WeakClientSessionBox: @unchecked Sendable {
    weak var session: ClientSession?
    init(_ session: ClientSession) { self.session = session }
}
