import AppKit
import OSLog

/// Status category for clipboard paste and file-drop banners in the viewer.
enum ClipboardActionStatusKind: Equatable {
    case inProgress
    case success
    case error
}

/// Role-agnostic clipboard sync core, owned by both `HostSession` and
/// `ClientSession`. Watches the local pasteboard while a session is active,
/// decides inline versus bulk, applies remote updates, and suppresses echoes.
/// Targeted file drops (`dropPoint != nil`) run in an isolated lane so host or
/// client clipboard changes never abort an in-flight drop transfer.
@MainActor
final class ClipboardSyncEngine {
    struct OutboundBulk {
        let updateId: UUID
        let token: Data
        let manifest: ClipboardBulkManifest
        let content: ClipboardBulkContent
    }

    // MARK: - Hooks supplied by the owning session

    var sendUpdate: ((ClipboardUpdatePayload) -> Void)?
    var publishOutbound: ((OutboundBulk) -> Void)?
    var cancelOutbound: (() -> Void)?
    var publishDropOutbound: ((OutboundBulk) -> Void)?
    var cancelDropOutbound: (() -> Void)?
    var fetchEager: ((ClipboardBulkOffer, ClipboardContentKind, @escaping (Result<ClipboardBulkReceived, Error>) -> Void) -> Void)?
    var fetchFilesForPaste: ((ClipboardBulkOffer, @escaping (Result<[URL], Error>) -> Void) -> Void)?
    var fetchFilesForDrop: ((ClipboardBulkOffer, @escaping (Result<[URL], Error>) -> Void) -> Void)?
    var isBulkSyncAllowed: (() -> Bool)?
    var allowFolderDrops: (() -> Bool)?
    var performPaste: ((UInt64) throws -> Void)?
    var preparePasteTarget: (() throws -> (() throws -> Void))?
    typealias FileDropDelivery = ([URL]) async throws -> [URL]
    var prepareFileDrop: ((ClipboardDropPoint) throws -> FileDropDelivery)?
    var sendActionResult: ((ClipboardActionResult) -> Void)?
    var actionStatusChanged: ((String, ClipboardActionStatusKind) -> Void)?

    private let logger = Logger(subsystem: "com.tidaldrift", category: "ClipboardSyncEngine")
    private let pasteboard: ClipboardBoard
    private let isSyncEnabled: @MainActor () -> Bool
    private var pendingRemoteUpdateID: UUID?
    private var pendingRemoteAction: ClipboardUpdatePayload?
    private var pendingRemoteDrop: ClipboardUpdatePayload?
    private var outgoingActionID: UUID?
    private var outgoingDropID: UUID?
    private var completedActions: [UUID: ClipboardActionResult] = [:]
    private var runID = UUID()
    private var outboundRevision: UInt64 = 0
    private var remoteSenderID: UUID?
    private var remoteRevision: UInt64 = 0
    private var retiredRemoteSenders: Set<UUID> = []
    private var updateSendTask: Task<Void, Never>?
    private var dropSendTask: Task<Void, Never>?
    private var wasSyncEnabled = false
    private var timer: Timer?
    private var lastChangeCount = 0
    private var lastAppliedDigest: Data?
    private var lastAppliedAt: Date = .distantPast
    private static let appliedEchoWindow: TimeInterval = 2.0
    private static let inlineOfferFileLimit = 64
    private static let inlineOfferByteLimit = 12 * 1024
    private var recentUpdateIds: [UUID] = []
    private var promiseDelegate: ClipboardFilePromiseDelegate?
    private var eagerStagedDirectories: [URL] = []
    private(set) var isRunning = false

    var isCurrentClipboardFromPeer: Bool {
        lastAppliedDigest != nil && pasteboard.changeCount == lastChangeCount
    }

    convenience init?(systemPasteboard: NSPasteboard? = NSPasteboard.general) {
        guard let systemPasteboard else { return nil }
        self.init(pasteboard: systemPasteboard)
    }

    init(pasteboard: ClipboardBoard, isSyncEnabled: (@MainActor () -> Bool)? = nil) {
        self.pasteboard = pasteboard
        self.isSyncEnabled = isSyncEnabled ?? { ClipboardSyncPreferences.shared.isEnabled }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        runID = UUID()
        outboundRevision = 0
        wasSyncEnabled = isSyncEnabled()
        lastChangeCount = pasteboard.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkPasteboard() }
        }
        logger.info("📋 Clipboard sync engine started")
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        pendingRemoteUpdateID = nil
        pendingRemoteAction = nil
        pendingRemoteDrop = nil
        outgoingActionID = nil
        outgoingDropID = nil
        completedActions.removeAll()
        remoteSenderID = nil
        remoteRevision = 0
        retiredRemoteSenders.removeAll()
        updateSendTask?.cancel()
        updateSendTask = nil
        dropSendTask?.cancel()
        dropSendTask = nil
        timer?.invalidate()
        timer = nil
        promiseDelegate?.invalidate()
        promiseDelegate = nil
        cancelOutbound?()
        cancelDropOutbound?()
        cleanEagerStaging()
        lastAppliedDigest = nil
        recentUpdateIds.removeAll()
        logger.info("📋 Clipboard sync engine stopped")
    }

    // MARK: - Local pasteboard to peer

    func checkPasteboard() {
        guard isRunning else { return }
        let enabled = isSyncEnabled()
        if !enabled || !wasSyncEnabled {
            lastChangeCount = pasteboard.changeCount
            if wasSyncEnabled != enabled {
                supersedePendingContent()
                if !enabled { supersedePendingDrop() }
                lastAppliedDigest = nil
            }
            wasSyncEnabled = enabled
            return
        }
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count

        guard let snapshot = ClipboardPasteboard.capture(from: pasteboard) else {
            supersedePendingContent()
            lastAppliedDigest = nil
            return
        }
        if snapshot.digest == lastAppliedDigest,
           Date().timeIntervalSince(lastAppliedAt) < Self.appliedEchoWindow {
            return
        }
        broadcast(snapshot)
    }

    /// Explicit user gesture; does not replace or expose the sender's clipboard.
    func receiveDrop(from source: ClipboardBoard, at point: ClipboardDropPoint? = nil) -> Bool {
        guard isRunning, isSyncEnabled(), isBulkSyncAllowed?() == true else { return false }
        if let point, !point.isValid { return false }

        let snapshot: ClipboardSnapshot?
        if point != nil {
            snapshot = ClipboardPasteboard.captureTargetedDrop(
                from: source,
                allowDirectories: allowFolderDrops?() ?? true
            )
        } else {
            let urls = source.clipboardFileURLs
            if !urls.isEmpty,
               !urls.allSatisfy({ (try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map {
                   $0.isRegularFile == true && $0.isSymbolicLink != true
               } == true }) { return false }
            snapshot = ClipboardPasteboard.capture(from: source)
        }

        guard let snapshot,
              snapshot.totalContentBytes <= LocalCastConfiguration.clipboardMaxTransferBytes else { return false }

        if snapshot.kind == .files, let point {
            return broadcastTargetedDrop(snapshot, dropPoint: point)
        }
        if snapshot.kind == .files, makeOutbound(updateId: UUID(), snapshot: snapshot) == nil { return false }
        lastChangeCount = pasteboard.changeCount
        return broadcast(snapshot, eagerFiles: snapshot.kind == .files, dropPoint: nil)
    }

    /// User-requested Paste may share content copied before connection.
    func sendPaste(modifiers: UInt64) -> Bool {
        guard isRunning, isSyncEnabled(),
              let snapshot = ClipboardPasteboard.capture(from: pasteboard) else { return false }
        lastChangeCount = pasteboard.changeCount
        return broadcast(snapshot, eagerFiles: snapshot.kind == .files, pasteModifiers: modifiers)
    }

    private func broadcastTargetedDrop(_ snapshot: ClipboardSnapshot, dropPoint: ClipboardDropPoint) -> Bool {
        guard isBulkSyncAllowed?() == true else { return false }
        let updateId = UUID()
        guard let outbound = makeOutbound(updateId: updateId, snapshot: snapshot) else { return false }
        supersedePendingDrop()
        outboundRevision += 1

        if let publishDropOutbound {
            publishDropOutbound(outbound)
        } else {
            publishOutbound?(outbound)
        }

        let offer = makeBulkOffer(for: outbound, allowCompactManifest: true)
        let payload = ClipboardUpdatePayload(
            updateId: updateId, kind: .files,
            text: nil, rtf: nil, png: nil,
            bulk: offer, digest: snapshot.digest, eagerFiles: true,
            pasteModifiers: nil, dropPoint: dropPoint,
            senderID: runID, revision: outboundRevision
        )
        sendDrop(payload)
        return true
    }

    @discardableResult
    private func broadcast(_ snapshot: ClipboardSnapshot, eagerFiles: Bool = false,
                           pasteModifiers: UInt64? = nil, dropPoint: ClipboardDropPoint? = nil) -> Bool {
        supersedePendingContent()
        lastAppliedDigest = nil

        let updateId = UUID()
        outboundRevision += 1

        if snapshot.kind != .files {
            let inline = ClipboardUpdatePayload(
                updateId: updateId, kind: snapshot.kind,
                text: snapshot.text, rtf: snapshot.rtf, html: snapshot.html, png: snapshot.png,
                bulk: nil, digest: snapshot.digest, pasteModifiers: pasteModifiers,
                senderID: runID, revision: outboundRevision
            )
            if let encoded = try? JSONEncoder().encode(inline),
               encoded.count <= LocalCastConfiguration.clipboardInlineLimit {
                send(inline)
                return true
            }
        }

        if isBulkSyncAllowed?() != true {
            logger.info("📋 \(snapshot.kind == .files ? "File" : "Large") copy not offered: bulk sync requires a password-protected session")
            return false
        }

        guard let outbound = makeOutbound(updateId: updateId, snapshot: snapshot) else { return false }
        publishOutbound?(outbound)
        let offer = makeBulkOffer(for: outbound, allowCompactManifest: false)
        send(ClipboardUpdatePayload(
            updateId: updateId, kind: snapshot.kind,
            text: nil, rtf: nil, png: nil,
            bulk: offer, digest: snapshot.digest, eagerFiles: eagerFiles ? true : nil,
            pasteModifiers: pasteModifiers, dropPoint: dropPoint,
            senderID: runID, revision: outboundRevision
        ))
        return true
    }

    private func makeBulkOffer(for outbound: OutboundBulk, allowCompactManifest: Bool) -> ClipboardBulkOffer {
        if allowCompactManifest, let files = outbound.manifest.files {
            let hasFolders = files.contains { $0.isDirectory == true || $0.relativePath != nil }
            let encodedSize = (try? JSONEncoder().encode(files))?.count ?? Int.max
            if hasFolders || files.count > Self.inlineOfferFileLimit || encodedSize > Self.inlineOfferByteLimit {
                return ClipboardBulkOffer(
                    token: outbound.token,
                    totalBytes: outbound.manifest.totalBytes,
                    files: nil,
                    manifestDigest: ClipboardBulkManifest.filesDigest(files),
                    entryCount: files.count
                )
            }
        }
        return ClipboardBulkOffer(
            token: outbound.token,
            totalBytes: outbound.manifest.totalBytes,
            files: outbound.manifest.files
        )
    }

    private func makeOutbound(updateId: UUID, snapshot: ClipboardSnapshot) -> OutboundBulk? {
        let content: ClipboardBulkContent
        let stubs = snapshot.fileStubs
        switch snapshot.kind {
        case .files:
            guard !stubs.isEmpty, stubs.count <= LocalCastConfiguration.clipboardMaxFiles else {
                logger.info("📋 Copy skipped: \(stubs.count) items exceeds the \(LocalCastConfiguration.clipboardMaxFiles)-entry limit")
                return nil
            }
            content = .files(snapshot.regularFileURLs)
        case .image:
            guard let png = snapshot.png else { return nil }
            content = .data(kind: .image, data: png)
        case .text:
            guard let text = snapshot.text,
                  let encoded = try? JSONEncoder().encode(ClipboardTextContent(text: text, rtf: snapshot.rtf, html: snapshot.html)) else { return nil }
            content = .data(kind: .text, data: encoded)
        }

        let totalBytes = snapshot.kind == .files ? snapshot.totalContentBytes : content.totalBytes
        guard totalBytes > 0 || snapshot.kind == .files,
              totalBytes <= LocalCastConfiguration.clipboardMaxTransferBytes else {
            logger.info("📋 Copy skipped: \(totalBytes) bytes exceeds the transfer limit")
            return nil
        }

        let manifest = ClipboardBulkManifest(
            updateId: updateId,
            kind: snapshot.kind,
            totalBytes: totalBytes,
            files: snapshot.kind == .files ? stubs : nil
        )
        return OutboundBulk(updateId: updateId, token: SessionCrypto.generateNonce(), manifest: manifest, content: content)
    }

    private static let actionRetryDelays: [UInt64] = [
        80_000_000, 160_000_000, 500_000_000, 1_000_000_000, 2_000_000_000,
        4_000_000_000, 8_000_000_000, 16_000_000_000, 30_000_000_000,
        30_000_000_000, 30_000_000_000, 30_000_000_000, 30_000_000_000
    ]

    private func sendDrop(_ payload: ClipboardUpdatePayload) {
        outgoingDropID = payload.updateId
        actionStatusChanged?("Transferring files to the drop destination…", .inProgress)
        sendUpdate?(payload)
        dropSendTask?.cancel()
        dropSendTask = Task { @MainActor [weak self] in
            for delay in Self.actionRetryDelays {
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                guard let self, self.isRunning, self.isSyncEnabled(),
                      self.outgoingDropID == payload.updateId else { return }
                self.sendUpdate?(payload)
            }
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            guard let self, self.outgoingDropID == payload.updateId else { return }
            self.outgoingDropID = nil
            self.actionStatusChanged?(
                "The host has not confirmed completion. Check the remote window before trying again.",
                .error
            )
        }
    }

    private func send(_ payload: ClipboardUpdatePayload) {
        if payload.isAction {
            outgoingActionID = payload.updateId
            actionStatusChanged?("Preparing remote paste…", .inProgress)
        }
        sendUpdate?(payload)
        updateSendTask?.cancel()
        updateSendTask = Task { @MainActor [weak self] in
            let delays: [UInt64] = payload.isAction ? Self.actionRetryDelays : [80_000_000, 160_000_000]
            for delay in delays {
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                guard let self, self.isRunning, self.isSyncEnabled() else { return }
                guard !payload.isAction || self.outgoingActionID == payload.updateId else { return }
                self.sendUpdate?(payload)
            }
            guard payload.isAction else { return }
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            guard let self, self.outgoingActionID == payload.updateId else { return }
            self.outgoingActionID = nil
            self.actionStatusChanged?(
                "The host has not confirmed completion. Check the remote window before trying again.",
                .error
            )
        }
    }

    func handleActionResult(_ result: ClipboardActionResult) {
        guard isRunning else { return }
        if outgoingDropID == result.updateId {
            outgoingDropID = nil
            dropSendTask?.cancel()
            dropSendTask = nil
            actionStatusChanged?(result.message, result.success ? .success : .error)
            return
        }
        guard outgoingActionID == result.updateId else { return }
        outgoingActionID = nil
        updateSendTask?.cancel()
        updateSendTask = nil
        actionStatusChanged?(result.message, result.success ? .success : .error)
    }

    /// Supersede regular clipboard / paste sync state without disrupting an
    /// active targeted file drop.
    private func supersedePendingContent() {
        if let action = pendingRemoteAction {
            finishAction(action, success: false, message: "The transfer was cancelled by newer clipboard content.")
        }
        if outgoingActionID != nil {
            actionStatusChanged?("The transfer was cancelled by newer clipboard content.", .error)
            outgoingActionID = nil
        }
        pendingRemoteUpdateID = nil
        updateSendTask?.cancel()
        updateSendTask = nil
        cancelOutbound?()
        promiseDelegate?.invalidate()
        promiseDelegate = nil
    }

    private func supersedePendingDrop() {
        if let drop = pendingRemoteDrop {
            finishAction(drop, success: false, message: "The drop was superseded by a newer file drop.")
        }
        if outgoingDropID != nil {
            outgoingDropID = nil
        }
        dropSendTask?.cancel()
        dropSendTask = nil
        cancelDropOutbound?()
    }

    private func cleanEagerStaging() {
        for dir in eagerStagedDirectories {
            ClipboardStagingCleanup.removeStagingDirectory(dir)
        }
        eagerStagedDirectories.removeAll()
    }

    // MARK: - Peer to local pasteboard

    func handleRemoteUpdate(_ payload: ClipboardUpdatePayload) {
        guard admitRemoteUpdate(payload) else { return }

        if let point = payload.dropPoint {
            handleRemoteTargetedDrop(payload, at: point)
            return
        }

        supersedePendingContent()
        pendingRemoteUpdateID = payload.updateId
        pendingRemoteAction = payload.isAction ? payload : nil
        let expectedChangeCount = pasteboard.changeCount
        let validatePasteTarget: (() throws -> Void)?
        do {
            validatePasteTarget = payload.pasteModifiers != nil ? try preparePasteTarget?() : nil
        } catch {
            finishAction(payload, success: false, message: error.localizedDescription)
            return
        }

        guard let bulk = payload.bulk else {
            guard self.validatePasteTarget(validatePasteTarget, for: payload) else { return }
            let count = ClipboardPasteboard.applyInline(
                kind: payload.kind, text: payload.text, rtf: payload.rtf, html: payload.html, png: payload.png,
                to: pasteboard
            )
            recordApplied(changeCount: count, digest: payload.digest)
            completePaste(payload, validateTarget: validatePasteTarget)
            return
        }

        guard isBulkSyncAllowed?() == true else {
            finishAction(payload, success: false, message: "Files and large copies require a password-protected LocalCast session.")
            return
        }
        handleRemoteBulkClipboard(payload, bulk: bulk, expectedChangeCount: expectedChangeCount, validateTarget: validatePasteTarget)
    }

    private func handleRemoteTargetedDrop(_ payload: ClipboardUpdatePayload, at point: ClipboardDropPoint) {
        supersedePendingDrop()
        pendingRemoteDrop = payload
        guard isBulkSyncAllowed?() == true, let bulk = payload.bulk else {
            finishAction(payload, success: false, message: "Files and large copies require a password-protected LocalCast session.")
            return
        }
        let deliver: FileDropDelivery
        do {
            guard let prepareFileDrop else {
                finishAction(payload, success: false, message: "The host does not support dropping files at this location.")
                return
            }
            deliver = try prepareFileDrop(point)
        } catch {
            finishAction(payload, success: false, message: error.localizedDescription)
            return
        }
        guard let fetch = fetchFilesForDrop ?? fetchFilesForPaste else {
            finishAction(payload, success: false, message: "The file transfer channel is unavailable.")
            return
        }
        fetch(bulk) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.canCompleteDrop(payload) else {
                    if case .success(let urls) = result {
                        ClipboardStagingCleanup.removeStagingDirectory(for: urls)
                    }
                    return
                }
                switch result {
                case .success(let urls):
                    defer { ClipboardStagingCleanup.removeStagingDirectory(for: urls) }
                    self.pendingRemoteDrop = nil
                    let runID = self.runID
                    do {
                        let delivered = try await deliver(urls)
                        guard self.isRunning, self.runID == runID else { return }
                        let hasDirs = urls.contains {
                            (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                        }
                        let noun = hasDirs ? "item" : "file"
                        self.finishAction(
                            payload,
                            success: true,
                            message: "Delivered \(delivered.count) \(noun)\(delivered.count == 1 ? "" : "s") to the drop destination."
                        )
                    } catch {
                        guard self.isRunning, self.runID == runID else { return }
                        self.finishAction(payload, success: false, message: error.localizedDescription)
                    }
                case .failure(let error):
                    self.logger.error("LocalCast drop failed: \(error.localizedDescription)")
                    self.finishAction(payload, success: false, message: error.localizedDescription)
                }
            }
        }
    }

    private func handleRemoteBulkClipboard(
        _ payload: ClipboardUpdatePayload,
        bulk: ClipboardBulkOffer,
        expectedChangeCount: Int,
        validateTarget: (() throws -> Void)?
    ) {
        switch payload.kind {
        case .files:
            handleRemoteBulkFiles(payload, bulk: bulk, expectedChangeCount: expectedChangeCount, validateTarget: validateTarget)
        case .text, .image:
            handleRemoteBulkData(payload, bulk: bulk, expectedChangeCount: expectedChangeCount, validateTarget: validateTarget)
        }
    }

    private func handleRemoteBulkFiles(
        _ payload: ClipboardUpdatePayload,
        bulk: ClipboardBulkOffer,
        expectedChangeCount: Int,
        validateTarget: (() throws -> Void)?
    ) {
        guard payload.eagerFiles == true || payload.isAction else {
            applyFileOffer(bulk, digest: payload.digest)
            return
        }
        guard let fetchFilesForPaste else {
            finishAction(payload, success: false, message: "The file transfer channel is unavailable.")
            return
        }
        fetchFilesForPaste(bulk) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.canComplete(payload, expectedChangeCount: expectedChangeCount,
                                                 validateTarget: validateTarget) else {
                    if case .success(let urls) = result {
                        ClipboardStagingCleanup.removeStagingDirectory(for: urls)
                    }
                    return
                }
                switch result {
                case .success(let urls):
                    self.cleanEagerStaging()
                    if let first = urls.first {
                        self.eagerStagedDirectories.append(first.deletingLastPathComponent())
                    }
                    self.pasteboard.clearContents()
                    self.pasteboard.writeObjects(urls as [NSURL])
                    self.recordApplied(changeCount: self.pasteboard.changeCount, digest: payload.digest)
                    self.completePaste(payload, validateTarget: validateTarget)
                case .failure(let error):
                    self.logger.error("LocalCast drop failed: \(error.localizedDescription)")
                    self.finishAction(payload, success: false, message: error.localizedDescription)
                }
            }
        }
    }

    private func handleRemoteBulkData(
        _ payload: ClipboardUpdatePayload,
        bulk: ClipboardBulkOffer,
        expectedChangeCount: Int,
        validateTarget: (() throws -> Void)?
    ) {
        guard bulk.totalBytes <= LocalCastConfiguration.clipboardMaxTransferBytes else { return }
        guard let fetchEager else {
            finishAction(payload, success: false, message: "The clipboard transfer channel is unavailable.")
            return
        }
        fetchEager(bulk, payload.kind) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.canComplete(payload, expectedChangeCount: expectedChangeCount,
                                                 validateTarget: validateTarget) else { return }
                switch result {
                case .success(.data(let kind, let data)):
                    guard kind == payload.kind,
                          self.applyFetched(kind: kind, data: data, digest: payload.digest) else {
                        self.finishAction(payload, success: false, message: "The received clipboard content failed verification.")
                        return
                    }
                    self.completePaste(payload, validateTarget: validateTarget)
                case .success(.files):
                    self.logger.error("📋 Eager fetch unexpectedly returned files")
                    self.finishAction(payload, success: false, message: "The received clipboard content has the wrong format.")
                case .failure(let error):
                    self.logger.warning("📋 Eager clipboard fetch failed: \(error.localizedDescription)")
                    self.finishAction(payload, success: false, message: error.localizedDescription)
                }
            }
        }
    }

    private func admitRemoteUpdate(_ payload: ClipboardUpdatePayload) -> Bool {
        guard isRunning, Self.isValid(payload) else { return false }
        if let result = completedActions[payload.updateId] {
            sendActionResult?(result)
            return false
        }
        guard !recentUpdateIds.contains(payload.updateId) else { return false }
        guard acceptsRevision(of: payload) else {
            finishAction(payload, success: false, message: "Paste or drop was superseded by newer clipboard content.")
            return false
        }
        guard isSyncEnabled() else {
            finishAction(payload, success: false, message: "Clipboard Sync is disabled on the host.")
            return false
        }
        recentUpdateIds.append(payload.updateId)
        if recentUpdateIds.count > 64 {
            completedActions.removeValue(forKey: recentUpdateIds.removeFirst())
        }

        return payload.isAction || payload.eagerFiles == true || payload.digest != lastAppliedDigest
    }

    private func acceptsRevision(of payload: ClipboardUpdatePayload) -> Bool {
        guard let sender = payload.senderID, let revision = payload.revision else {
            return remoteSenderID == nil
        }
        if sender != remoteSenderID {
            guard !retiredRemoteSenders.contains(sender), retiredRemoteSenders.count < 64 else { return false }
            if let previous = remoteSenderID { retiredRemoteSenders.insert(previous) }
            remoteSenderID = sender
            remoteRevision = 0
        }
        guard revision > remoteRevision else { return false }
        remoteRevision = revision
        return true
    }

    private func canCompleteDrop(_ payload: ClipboardUpdatePayload) -> Bool {
        guard isRunning, pendingRemoteDrop?.updateId == payload.updateId else { return false }
        guard isSyncEnabled() else {
            finishAction(payload, success: false, message: "File drop was cancelled because Clipboard Sync was disabled.")
            return false
        }
        return true
    }

    private func canComplete(_ payload: ClipboardUpdatePayload, expectedChangeCount: Int,
                             validateTarget: (() throws -> Void)? = nil) -> Bool {
        guard isRunning, pendingRemoteUpdateID == payload.updateId else { return false }
        guard isSyncEnabled(), pasteboard.changeCount == expectedChangeCount else {
            finishAction(payload, success: false, message: "Paste or drop was cancelled because the host clipboard changed or sync was disabled.")
            return false
        }
        return validatePasteTarget(validateTarget, for: payload)
    }

    private func validatePasteTarget(_ validate: (() throws -> Void)?, for payload: ClipboardUpdatePayload) -> Bool {
        do {
            try validate?()
            return true
        } catch {
            finishAction(payload, success: false, message: error.localizedDescription)
            return false
        }
    }

    private func completePaste(_ payload: ClipboardUpdatePayload, validateTarget: (() throws -> Void)? = nil) {
        guard let modifiers = payload.pasteModifiers else { return }
        guard validatePasteTarget(validateTarget, for: payload) else { return }
        do {
            guard let performPaste else {
                finishAction(payload, success: false, message: "The host cannot perform this paste.")
                return
            }
            try performPaste(modifiers)
            finishAction(payload, success: true, message: "Clipboard ready; Paste sent to the remote app.")
        } catch {
            finishAction(payload, success: false, message: error.localizedDescription)
        }
    }

    private func finishAction(_ payload: ClipboardUpdatePayload, success: Bool, message: String) {
        guard payload.isAction else { return }
        if pendingRemoteAction?.updateId == payload.updateId { pendingRemoteAction = nil }
        if pendingRemoteDrop?.updateId == payload.updateId { pendingRemoteDrop = nil }
        let result = ClipboardActionResult(updateId: payload.updateId, success: success, message: message)
        completedActions[payload.updateId] = result
        if completedActions.count > 64, let oldest = completedActions.keys.first(where: { $0 != payload.updateId }) {
            completedActions.removeValue(forKey: oldest)
        }
        sendActionResult?(result)
    }

    private func applyFetched(kind: ClipboardContentKind, data: Data, digest: Data) -> Bool {
        switch kind {
        case .text:
            guard let content = try? JSONDecoder().decode(ClipboardTextContent.self, from: data),
                  ClipboardPasteboard.textDigest(text: content.text, rtf: content.rtf, html: content.html) == digest else { return false }
            let count = ClipboardPasteboard.applyInline(kind: .text, text: content.text, rtf: content.rtf, html: content.html, png: nil, to: pasteboard)
            recordApplied(changeCount: count, digest: digest)
        case .image:
            guard ClipboardPasteboard.isValidInline(kind: .image, text: nil, rtf: nil, png: data),
                  ClipboardPasteboard.digest(kind: .image, chunks: [data]) == digest else { return false }
            let count = ClipboardPasteboard.applyInline(kind: .image, text: nil, rtf: nil, png: data, to: pasteboard)
            recordApplied(changeCount: count, digest: digest)
        case .files:
            return false
        }
        return true
    }

    /// Reject malformed announcements before they change the pasteboard or
    /// allocate file promise state. Limits cover both inline and bulk shapes.
    static func isValid(_ payload: ClipboardUpdatePayload) -> Bool {
        guard payload.digest.count == 32 else { return false }
        guard (payload.senderID == nil) == (payload.revision == nil),
              payload.revision.map({ $0 > 0 }) ?? true else { return false }
        if let modifiers = payload.pasteModifiers {
            let allowed = CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue
                | CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskControl.rawValue
                | CGEventFlags.maskAlphaShift.rawValue | CGEventFlags.maskSecondaryFn.rawValue
            guard modifiers & CGEventFlags.maskCommand.rawValue != 0,
                  modifiers & ~allowed == 0, payload.dropPoint == nil else { return false }
        }
        if let point = payload.dropPoint {
            guard point.isValid, payload.kind == .files, payload.bulk != nil,
                  payload.eagerFiles == true else { return false }
        }
        if let bulk = payload.bulk {
            return isValidBulk(bulk, for: payload)
        }
        guard let encoded = try? JSONEncoder().encode(payload),
              encoded.count <= LocalCastConfiguration.clipboardInlineLimit,
              ClipboardPasteboard.isValidInline(
                kind: payload.kind, text: payload.text, rtf: payload.rtf,
                html: payload.html, png: payload.png
              ) else { return false }
        switch payload.kind {
        case .text:
            return ClipboardPasteboard.textDigest(text: payload.text ?? "", rtf: payload.rtf, html: payload.html) == payload.digest
        case .image:
            return ClipboardPasteboard.digest(kind: .image, chunks: [payload.png ?? Data()]) == payload.digest
        case .files:
            return false
        }
    }

    private static func isValidBulk(_ bulk: ClipboardBulkOffer, for payload: ClipboardUpdatePayload) -> Bool {
        guard payload.text == nil, payload.rtf == nil, payload.html == nil, payload.png == nil,
              bulk.token.count == 32, bulk.totalBytes >= 0,
              bulk.totalBytes <= LocalCastConfiguration.clipboardMaxTransferBytes else { return false }
        if payload.kind == .files {
            if let files = bulk.files {
                guard !files.isEmpty,
                      files.count <= LocalCastConfiguration.clipboardMaxFiles,
                      files.allSatisfy({ ClipboardBulkFraming.sanitizeFileName($0.name) != nil }),
                      ClipboardBulkTransfer.declaredTotal(of: files) == bulk.totalBytes else { return false }
                return true
            }
            guard payload.dropPoint != nil,
                  let manifestDigest = bulk.manifestDigest, manifestDigest.count == 32,
                  let count = bulk.entryCount, (1...LocalCastConfiguration.clipboardMaxFiles).contains(count) else {
                return false
            }
            return true
        }
        return bulk.files == nil && bulk.manifestDigest == nil && bulk.totalBytes > 0
    }

    private func applyFileOffer(_ offer: ClipboardBulkOffer, digest: Data) {
        guard let stubs = offer.files, !stubs.isEmpty,
              stubs.count <= LocalCastConfiguration.clipboardMaxFiles,
              stubs.allSatisfy({ ClipboardBulkFraming.sanitizeFileName($0.name) != nil }) else { return }

        promiseDelegate?.invalidate()
        let delegate = ClipboardFilePromiseDelegate(stubs: stubs) { [weak self] completion in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.isSyncEnabled(),
                      self.isBulkSyncAllowed?() == true, let fetchFiles = self.fetchFilesForPaste else {
                    completion(.failure(ClipboardBulkError.cancelled))
                    return
                }
                fetchFiles(offer, completion)
            }
        }
        promiseDelegate = delegate
        let count = ClipboardPasteboard.applyPromises(delegate.makeProviders(), to: pasteboard)
        recordApplied(changeCount: count, digest: digest)
        logger.info("📋 Placed \(stubs.count) promised file(s) on the pasteboard")
    }

    private func recordApplied(changeCount: Int, digest: Data) {
        lastChangeCount = max(lastChangeCount, changeCount)
        lastAppliedDigest = digest
        lastAppliedAt = Date()
    }
}
