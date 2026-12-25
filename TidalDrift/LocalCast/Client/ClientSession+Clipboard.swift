import AppKit
import Foundation

// MARK: - Client-side clipboard sync and drop/paste handling
//
// Split from ClientSession.swift to keep the core session file well under
// SwiftLint's file-length limit while sharing synchronized clipboard state.

extension ClientSession {
    @MainActor
    func receiveDrop(from pasteboard: NSPasteboard, at point: ClipboardDropPoint? = nil) -> Bool {
        let hasFiles = pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        if hasFiles && (!remoteSupportsTargetedDrops || point == nil) {
            dropStatus = "Update both Macs to drop files at their remote destination."
            return false
        }
        guard canControl, remoteSupportsDrops,
              clipboardEngine?.receiveDrop(from: pasteboard, at: point) == true else {
            let alert = NSAlert()
            alert.messageText = "LocalCast could not accept this drop"
            alert.informativeText =
                "Both Macs need a version supporting LocalCast drops. Connect with a password and enable "
                + "clipboard sync on both Macs. Drop regular files, text or images within the clipboard "
                + "transfer limit; folders are not supported."
            alert.runModal()
            return false
        }
        if !hasFiles { dropStatus = "Clipboard content offered — press Paste after it reaches the host." }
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
            dropStatus = "Paste is unavailable while LocalCast reconnects."
            return
        }
        guard let board = NSPasteboard.general as NSPasteboard? else {
            dropStatus = "The Mac clipboard is unavailable."
            return
        }
        if Self.shouldPasteExistingRemoteClipboard(
            remoteCopyChangeCount: remoteCopyChangeCount,
            currentChangeCount: board.changeCount,
            clipboardFromPeer: clipboardEngine?.isCurrentClipboardFromPeer == true
        ) {
            // Cmd-C/X was forwarded to the host, but its copy may not have
            // reached our polling clipboard channel yet. Preserve that copy.
            sendInput(.keyDown(keyCode: 9, modifiers: modifiers))
            sendInput(.keyUp(keyCode: 9, modifiers: modifiers))
            return
        }
        remoteCopyChangeCount = nil
        guard remoteSupportsPaste else {
            dropStatus = "Update the host to support synchronized Paste in LocalCast."
            return
        }
        guard remoteAccessibilityGranted != false else {
            dropStatus = "Enable Accessibility for TidalDrift on the host to paste."
            return
        }
        guard clipboardEngine?.sendPaste(modifiers: modifiers) == true else {
            dropStatus =
                "Paste was not sent. Enable Clipboard Sync and copy supported text, an image, or regular "
                + "files; files and large copies require a password."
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
        engine.actionStatusChanged = { [weak self] message in
            self?.dropStatus = message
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
                        cacheDir: Self.clipboardCacheDirectory()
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
        clipboardEngine?.stop()
        remoteCopyChangeCount = nil
        clipboardBulk.cancelActive()
        clipboardOutboundLock.lock()
        clipboardOutbound = nil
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

    /// The host asked for our offered content (its user pasted, or it is
    /// eagerly resolving an image/text offer). Triple-sent, so dedup by token.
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
        let outbound = clipboardOutbound
        clipboardOutboundLock.unlock()

        guard let outbound, SessionCrypto.constantTimeEquals(outbound.token, token),
              let host = resolvedHostAddress else { return }
        let key = transport.sessionKey.map(SessionCrypto.deriveClipboardKey)
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clipboardBulk.push(
                    content: outbound.content, manifest: outbound.manifest,
                    token: token, host: host, key: key
                )
            } catch {
                lcDebug("📋 ClientSession: clipboard push failed: \(error.localizedDescription)")
            }
        }
    }

    private static func clipboardCacheDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("TidalDriftClipboard", isDirectory: true)
    }
}
