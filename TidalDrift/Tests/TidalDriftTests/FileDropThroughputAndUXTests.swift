import AppKit
import ApplicationServices
import CryptoKit
import Network
import XCTest
@testable import TidalDrift

final class FileDropThroughputAndUXTests: XCTestCase {
    private let fm = FileManager.default

    private func makeTempRoot(_ prefix: String = "file-drop-ux-tests") throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    // MARK: - 1. Staging directory cleanup

    @MainActor
    func test_stagingCleanup_removesTargetedDropStagingOnSuccessAndError() async throws {
        let root = try makeTempRoot()
        let clipboardRoot = root.appendingPathComponent("TidalDriftClipboard", isDirectory: true)

        for shouldFail in [false, true] {
            let staging = clipboardRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let stagedFile = staging.appendingPathComponent("sample.bin")
            try Data("payload".utf8).write(to: stagedFile)

            let board = MemoryClipboard()
            let engine = ClipboardSyncEngine(pasteboard: board, isSyncEnabled: { true })
            engine.isBulkSyncAllowed = { true }
            engine.prepareFileDrop = { _ in
                return { urls in
                    XCTAssertEqual(urls, [stagedFile])
                    XCTAssertTrue(FileManager.default.fileExists(atPath: stagedFile.path))
                    if shouldFail { throw RemoteFileDrop.DropError.destinationChanged }
                    return urls
                }
            }
            engine.fetchFilesForDrop = { _, completion in
                completion(.success([stagedFile]))
            }
            let done = expectation(description: "drop completed (fail=\(shouldFail))")
            var actionResult: ClipboardActionResult?
            engine.sendActionResult = { result in
                if actionResult == nil {
                    actionResult = result
                    done.fulfill()
                }
            }
            engine.start()
            defer { engine.stop() }

            let offer = ClipboardBulkOffer(
                token: Data(repeating: 3, count: 32),
                totalBytes: 7,
                files: [ClipboardFileStub(name: "sample.bin", size: 7)]
            )
            let payload = ClipboardUpdatePayload(
                updateId: UUID(), kind: .files, text: nil, rtf: nil, png: nil,
                bulk: offer, digest: Data(repeating: 4, count: 32),
                eagerFiles: true, dropPoint: ClipboardDropPoint(x: 0.5, y: 0.5)
            )
            engine.handleRemoteUpdate(payload)
            await fulfillment(of: [done], timeout: 3)

            XCTAssertEqual(actionResult?.success, !shouldFail)
            XCTAssertFalse(fm.fileExists(atPath: staging.path), "staging folder must be removed (fail=\(shouldFail))")
        }
    }

    @MainActor
    func test_stagingCleanup_removesStagingWhenEngineStopsMidFetch() async throws {
        let root = try makeTempRoot()
        let staging = root
            .appendingPathComponent("TidalDriftClipboard", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let stagedFile = staging.appendingPathComponent("late.bin")
        try Data("late".utf8).write(to: stagedFile)

        let board = MemoryClipboard()
        let engine = ClipboardSyncEngine(pasteboard: board, isSyncEnabled: { true })
        engine.isBulkSyncAllowed = { true }
        engine.prepareFileDrop = { _ in { $0 } }
        var finishFetch: ((Result<[URL], Error>) -> Void)?
        engine.fetchFilesForDrop = { _, completion in finishFetch = completion }
        engine.start()

        let offer = ClipboardBulkOffer(
            token: Data(repeating: 5, count: 32),
            totalBytes: 4,
            files: [ClipboardFileStub(name: "late.bin", size: 4)]
        )
        engine.handleRemoteUpdate(ClipboardUpdatePayload(
            updateId: UUID(), kind: .files, text: nil, rtf: nil, png: nil,
            bulk: offer, digest: Data(repeating: 6, count: 32),
            eagerFiles: true, dropPoint: ClipboardDropPoint(x: 0.5, y: 0.5)
        ))
        engine.stop()
        finishFetch?(.success([stagedFile]))
        for _ in 0..<200 where fm.fileExists(atPath: staging.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(fm.fileExists(atPath: staging.path))
    }

    func test_stagingCleanup_ignoresPathsOutsideTidalDriftClipboardAndSweepsStale() throws {
        let root = try makeTempRoot()
        let unrelated = root.appendingPathComponent("KeepMe", isDirectory: true)
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: true)
        let file = unrelated.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: file)

        ClipboardStagingCleanup.removeStagingDirectory(for: [file])
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path), "must never delete directories outside TidalDriftClipboard")

        let clipboardRoot = root.appendingPathComponent("TidalDriftClipboard", isDirectory: true)
        let staleDir = clipboardRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let freshDir = clipboardRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staleDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: freshDir, withIntermediateDirectories: true)
        try fm.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3600)],
            ofItemAtPath: staleDir.path
        )

        let sweptOld = ClipboardStagingCleanup.sweepStaleDirectories(in: clipboardRoot, olderThan: 600)
        XCTAssertEqual(sweptOld, 1)
        XCTAssertFalse(fm.fileExists(atPath: staleDir.path))
        XCTAssertTrue(fm.fileExists(atPath: freshDir.path))

        let sweptAll = ClipboardStagingCleanup.sweepStaleDirectories(in: clipboardRoot, olderThan: nil)
        XCTAssertEqual(sweptAll, 1)
        XCTAssertFalse(fm.fileExists(atPath: freshDir.path))
    }

    // MARK: - 2. dropStatus auto-clear

    @MainActor
    func test_dropStatus_autoClearsSuccessAndErrorButKeepsInProgress() async throws {
        let device = DiscoveredDevice(name: "Host", hostname: "host.local", ipAddress: "192.168.1.50")
        let session = ClientSession(device: device)
        defer { session.setDropStatus(nil) }
        session.dropStatusSuccessClearDelay = 0.05
        session.dropStatusErrorClearDelay = 5.0

        session.setDropStatus("Dropping files… 50%", kind: .inProgress, progress: 0.5)
        XCTAssertNil(session.dropStatusClearTask, "in-progress status must not schedule auto-clear")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(session.dropStatus, "Dropping files… 50%")
        XCTAssertEqual(session.dropProgress, 0.5)

        session.setDropStatus("Delivered 2 files.", kind: .success)
        XCTAssertEqual(session.dropStatus, "Delivered 2 files.")
        XCTAssertNil(session.dropProgress)
        let successClearTask = try XCTUnwrap(session.dropStatusClearTask)
        await successClearTask.value
        XCTAssertNil(session.dropStatus)
        XCTAssertNil(session.dropStatusClearTask)

        session.setDropStatus("Drop failed.", kind: .error)
        XCTAssertEqual(session.dropStatus, "Drop failed.")
        let longErrorClearTask = try XCTUnwrap(session.dropStatusClearTask)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(session.dropStatus, "Drop failed.", "error banner should stay visible before its delay")

        session.dropStatusErrorClearDelay = 0.05
        session.setDropStatus("Drop failed again.", kind: .error)
        XCTAssertTrue(longErrorClearTask.isCancelled)
        XCTAssertEqual(session.dropStatus, "Drop failed again.")
        let errorClearTask = try XCTUnwrap(session.dropStatusClearTask)
        await errorClearTask.value
        XCTAssertNil(session.dropStatus)
        XCTAssertNil(session.dropStatusClearTask)
    }

    // MARK: - 3. Clipboard-change isolation during in-flight drops

    @MainActor
    func test_hostClipboardChangeDuringInFlightDropDoesNotAbortDrop() async throws {
        let board = MemoryClipboard()
        board.setString("initial host copy", forType: .string)
        let engine = ClipboardSyncEngine(pasteboard: board, isSyncEnabled: { true })
        engine.isBulkSyncAllowed = { true }

        var finishFetch: ((Result<[URL], Error>) -> Void)?
        var deliveredURLs: [URL] = []
        engine.prepareFileDrop = { _ in
            return { urls in
                deliveredURLs = urls
                return urls
            }
        }
        engine.fetchFilesForDrop = { _, completion in
            finishFetch = completion
        }

        let completed = expectation(description: "Targeted drop succeeds despite host clipboard changes")
        var result: ClipboardActionResult?
        engine.sendActionResult = { incoming in
            if result == nil {
                result = incoming
                completed.fulfill()
            }
        }
        engine.start()
        defer { engine.stop() }

        let sender = UUID()
        let offer = ClipboardBulkOffer(
            token: Data(repeating: 9, count: 32),
            totalBytes: 12,
            files: [ClipboardFileStub(name: "movie.mov", size: 12)]
        )
        let dropPayload = ClipboardUpdatePayload(
            updateId: UUID(), kind: .files, text: nil, rtf: nil, png: nil,
            bulk: offer, digest: Data(repeating: 1, count: 32),
            eagerFiles: true, dropPoint: ClipboardDropPoint(x: 0.4, y: 0.6),
            senderID: sender, revision: 1
        )
        engine.handleRemoteUpdate(dropPayload)
        XCTAssertNotNil(finishFetch)

        // Mutate the host clipboard locally and run the poll timer while drop is in flight.
        board.clearContents()
        board.setString("host user copied something mid-drop", forType: .string)
        engine.checkPasteboard()

        // Also receive an unrelated regular remote clipboard update mid-drop.
        let textUpdate = ClipboardUpdatePayload(
            updateId: UUID(), kind: .text, text: "peer text", rtf: nil, png: nil,
            bulk: nil, digest: ClipboardPasteboard.textDigest(text: "peer text", rtf: nil, html: nil),
            senderID: sender, revision: 2
        )
        engine.handleRemoteUpdate(textUpdate)
        XCTAssertEqual(board.string(forType: .string), "peer text")

        let staged = URL(fileURLWithPath: "/tmp/isolated-movie.mov")
        finishFetch?(.success([staged]))
        await fulfillment(of: [completed], timeout: 2)

        XCTAssertEqual(result?.success, true)
        XCTAssertEqual(deliveredURLs, [staged])
        XCTAssertEqual(board.string(forType: .string), "peer text")
    }

    @MainActor
    func test_clientClipboardChangeDuringInFlightDropDoesNotCancelDrop() throws {
        let root = try makeTempRoot()
        let file = root.appendingPathComponent("clip.bin")
        try Data("0123456789".utf8).write(to: file)

        let local = MemoryClipboard()
        let dropBoard = MemoryClipboard()
        dropBoard.writeObjects([file as NSURL])

        let engine = ClipboardSyncEngine(pasteboard: local, isSyncEnabled: { true })
        engine.isBulkSyncAllowed = { true }
        var sentPayloads: [ClipboardUpdatePayload] = []
        var dropCancelCalls = 0
        var statuses: [(String, ClipboardActionStatusKind)] = []
        engine.sendUpdate = { sentPayloads.append($0) }
        engine.publishDropOutbound = { _ in }
        engine.cancelDropOutbound = { dropCancelCalls += 1 }
        engine.actionStatusChanged = { statuses.append(($0, $1)) }
        engine.start()
        defer { engine.stop() }

        XCTAssertTrue(engine.receiveDrop(from: dropBoard, at: ClipboardDropPoint(x: 0.5, y: 0.5)))
        let dropID = try XCTUnwrap(sentPayloads.first?.updateId)
        let baselineCancels = dropCancelCalls

        // Local copy on client + remote update from host while drop is still in flight.
        local.clearContents()
        local.setString("copied on client mid-drop", forType: .string)
        engine.checkPasteboard()
        engine.handleRemoteUpdate(ClipboardUpdatePayload(
            updateId: UUID(), kind: .text, text: "host clipboard text", rtf: nil, png: nil,
            bulk: nil, digest: ClipboardPasteboard.textDigest(text: "host clipboard text", rtf: nil, html: nil)
        ))

        XCTAssertEqual(dropCancelCalls, baselineCancels, "clipboard changes must not cancel an in-flight drop")

        engine.handleActionResult(ClipboardActionResult(updateId: dropID, success: true, message: "Delivered 1 file."))
        XCTAssertEqual(statuses.last?.0, "Delivered 1 file.")
        XCTAssertEqual(statuses.last?.1, .success)
    }

    // MARK: - 4. RemoteFileDrop Desktop & folder support

    func test_desktopObstructionCheck() {
        let point = CGPoint(x: 200, y: 200)
        let covering = RemoteFileDrop.WindowSnapshot(id: 1, ownerPID: 50, bounds: CGRect(x: 100, y: 100, width: 300, height: 300), alpha: 1, layer: 0)
        let transparent = RemoteFileDrop.WindowSnapshot(id: 2, ownerPID: 50, bounds: CGRect(x: 100, y: 100, width: 300, height: 300), alpha: 0, layer: 0)
        let desktopLayer = RemoteFileDrop.WindowSnapshot(id: 3, ownerPID: 10, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000), alpha: 1, layer: -2_147_483_623)
        let elsewhere = RemoteFileDrop.WindowSnapshot(id: 4, ownerPID: 50, bounds: CGRect(x: 600, y: 600, width: 100, height: 100), alpha: 1, layer: 0)

        XCTAssertTrue(RemoteFileDrop.isDesktopUnobstructed(at: point, windows: [transparent, desktopLayer, elsewhere]))
        XCTAssertFalse(RemoteFileDrop.isDesktopUnobstructed(at: point, windows: [elsewhere, covering]))
    }

    func test_resolve_desktopEmptySpaceFolderIconAndRejections() throws {
        let root = try makeTempRoot()
        let desktop = root.appendingPathComponent("Desktop", isDirectory: true)
        let subFolder = desktop.appendingPathComponent("Projects", isDirectory: true)
        let desktopFile = desktop.appendingPathComponent("readme.txt")
        try fm.createDirectory(at: subFolder, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: desktopFile)

        // 1. Unobstructed Desktop empty space -> resolves to desktopURL
        let resolvedDesktop = try RemoteFileDrop.resolve(snapshot: .init(
            isFinder: true,
            ancestry: [
                .init(role: kAXScrollAreaRole as String, documentURL: nil, itemURL: nil),
                .init(role: kAXApplicationRole as String, documentURL: nil, itemURL: nil)
            ],
            isUnobstructedDesktop: true,
            desktopURL: desktop
        ))
        XCTAssertEqual(resolvedDesktop.directoryURL, desktop.resolvingSymlinksInPath())

        // 2. Folder icon on unobstructed Desktop -> resolves to that folder
        let resolvedSubfolder = try RemoteFileDrop.resolve(snapshot: .init(
            isFinder: true,
            ancestry: [
                .init(role: kAXGroupRole as String, documentURL: nil, itemURL: subFolder),
                .init(role: kAXScrollAreaRole as String, documentURL: nil, itemURL: nil)
            ],
            isUnobstructedDesktop: true,
            desktopURL: desktop
        ))
        XCTAssertEqual(resolvedSubfolder.directoryURL, subFolder.resolvingSymlinksInPath())

        // 3. File icon on Desktop -> rejected without silently falling back to Desktop
        XCTAssertThrowsError(try RemoteFileDrop.resolve(snapshot: .init(
            isFinder: true,
            ancestry: [
                .init(role: kAXGroupRole as String, documentURL: nil, itemURL: desktopFile),
                .init(role: kAXScrollAreaRole as String, documentURL: nil, itemURL: nil)
            ],
            isUnobstructedDesktop: true,
            desktopURL: desktop
        )))

        // 4. Obstructed Desktop -> rejected
        XCTAssertThrowsError(try RemoteFileDrop.resolve(snapshot: .init(
            isFinder: true,
            ancestry: [
                .init(role: kAXScrollAreaRole as String, documentURL: nil, itemURL: nil)
            ],
            isUnobstructedDesktop: false,
            desktopURL: desktop
        )))

        // 5. Finder menu bar / bare AXApplication (no AXScrollArea) -> rejected
        XCTAssertThrowsError(try RemoteFileDrop.resolve(snapshot: .init(
            isFinder: true,
            ancestry: [
                .init(role: kAXMenuBarRole as String, documentURL: nil, itemURL: nil),
                .init(role: kAXApplicationRole as String, documentURL: nil, itemURL: nil)
            ],
            isUnobstructedDesktop: true,
            desktopURL: desktop
        )))
    }

    func test_deliver_folderTreeClonesSafelyAndRejectsNestedSymlink() throws {
        let root = try makeTempRoot()
        let targetDir = root.appendingPathComponent("Target", isDirectory: true)
        let stagedFolder = root.appendingPathComponent("Assets", isDirectory: true)
        let nestedDir = stagedFolder.appendingPathComponent("Sub", isDirectory: true)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: stagedFolder.appendingPathComponent("a.txt"))
        try Data("beta".utf8).write(to: nestedDir.appendingPathComponent("b.txt"))

        let dest = try RemoteFileDrop.resolve(snapshot: .init(
            isFinder: true,
            ancestry: [.init(role: kAXWindowRole as String, documentURL: targetDir, itemURL: nil)]
        ))

        let first = try RemoteFileDrop.deliver([stagedFolder], to: dest, allowDirectories: true)
        XCTAssertEqual(first.first?.lastPathComponent, "Assets")
        XCTAssertEqual(try Data(contentsOf: targetDir.appendingPathComponent("Assets/a.txt")), Data("alpha".utf8))
        XCTAssertEqual(try Data(contentsOf: targetDir.appendingPathComponent("Assets/Sub/b.txt")), Data("beta".utf8))
        XCTAssertTrue(fm.fileExists(atPath: stagedFolder.path), "staging cleanup remains owned by caller")

        // Second delivery collides safely with suffix without overwriting.
        let second = try RemoteFileDrop.deliver([stagedFolder], to: dest, allowDirectories: true)
        XCTAssertEqual(second.first?.lastPathComponent, "Assets (1)")

        // Nested symlink inside a staged folder must be rejected with zero temp artifacts.
        let badFolder = root.appendingPathComponent("BadFolder", isDirectory: true)
        try fm.createDirectory(at: badFolder, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: badFolder.appendingPathComponent("escape"),
            withDestinationURL: root
        )
        XCTAssertThrowsError(try RemoteFileDrop.deliver([badFolder], to: dest, allowDirectories: true))
        let targetNames = try fm.contentsOfDirectory(atPath: targetDir.path)
        XCTAssertFalse(targetNames.contains { $0.hasPrefix(".localcast-") })
        XCTAssertFalse(targetNames.contains("BadFolder"))
    }

    @MainActor
    func test_dropScanner_scansFolderAndRejectsSymlinksAndCompactOfferMatches() throws {
        let root = try makeTempRoot()
        let folder = root.appendingPathComponent("Bundle", isDirectory: true)
        let nested = folder.appendingPathComponent("Inner", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: nested.appendingPathComponent("file.txt"))

        let entries = try XCTUnwrap(ClipboardDropScanner.scan([folder], allowDirectories: true))
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.map(\.stub.relativePath), ["Bundle", "Bundle/Inner", "Bundle/Inner/file.txt"])
        XCTAssertEqual(entries[0].stub.isDirectory, true)
        XCTAssertEqual(entries[2].stub.size, 5)

        // Compact UDP offer binds TCP manifest via manifestDigest + entryCount.
        let stubs = entries.map(\.stub)
        let token = Data(repeating: 0xAA, count: 32)
        let offer = ClipboardBulkOffer(
            token: token,
            totalBytes: 5,
            files: nil,
            manifestDigest: ClipboardBulkManifest.filesDigest(stubs),
            entryCount: stubs.count
        )
        let manifest = ClipboardBulkManifest(updateId: UUID(), kind: .files, totalBytes: 5, files: stubs)
        XCTAssertTrue(manifest.matches(offer, kind: .files))

        var tampered = stubs
        tampered[2] = ClipboardFileStub(name: "evil.txt", size: 5, relativePath: "Bundle/Inner/evil.txt")
        let tamperedManifest = ClipboardBulkManifest(updateId: UUID(), kind: .files, totalBytes: 5, files: tampered)
        XCTAssertFalse(tamperedManifest.matches(offer, kind: .files))

        let payload = ClipboardUpdatePayload(
            updateId: UUID(), kind: .files, text: nil, rtf: nil, png: nil,
            bulk: offer, digest: ClipboardBulkManifest.filesDigest(stubs),
            eagerFiles: true, dropPoint: ClipboardDropPoint(x: 0.5, y: 0.5)
        )
        XCTAssertTrue(ClipboardSyncEngine.isValid(payload))

        // Symlink inside folder must cause scanner to reject the drop.
        try fm.createSymbolicLink(at: nested.appendingPathComponent("link"), withDestinationURL: root)
        XCTAssertNil(ClipboardDropScanner.scan([folder], allowDirectories: true))

        // Traversal paths rejected by sanitizeRelativePath.
        XCTAssertNil(ClipboardDropScanner.sanitizeRelativePath("../escape.txt"))
        XCTAssertNil(ClipboardDropScanner.sanitizeRelativePath("Folder/../escape.txt"))
        XCTAssertNil(ClipboardDropScanner.sanitizeRelativePath(".hidden/file.txt"))
        XCTAssertNil(ClipboardDropScanner.sanitizeRelativePath("Folder/a\\b.txt"))
    }

    // MARK: - 5. macOS UX fixes (Dock Info.plist + DeviceCardView batching)

    func test_infoPlist_declaresDocumentTypesForDockDrops() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        // Tests/TidalDriftTests/FileDropThroughputAndUXTests.swift -> TidalDrift/Info.plist
        let infoPlistURL = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: infoPlistURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let docTypes = try XCTUnwrap(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        XCTAssertFalse(docTypes.isEmpty)
        let first = try XCTUnwrap(docTypes.first)
        XCTAssertEqual(first["LSHandlerRank"] as? String, "Alternate")
        let contentTypes = try XCTUnwrap(first["LSItemContentTypes"] as? [String])
        XCTAssertTrue(contentTypes.contains("public.item"))
        XCTAssertTrue(contentTypes.contains("public.folder"))
    }

    func test_deviceCardMultiFileDrop_enqueuesOneSingleBatchInOrder() throws {
        let root = try makeTempRoot()
        let urls = (0..<4).map { root.appendingPathComponent("doc-\($0).txt") }
        for url in urls { try Data("x".utf8).write(to: url) }

        var providers = urls.map { NSItemProvider(object: $0 as NSURL) }
        providers.append(NSItemProvider(object: "plain string" as NSString))

        let received = expectation(description: "Single batched drop callback")
        received.expectedFulfillmentCount = 1
        received.assertForOverFulfill = true
        var batched: [URL] = []

        let accepted = DeviceCardView.collectDroppedFileURLs(from: providers) { collected in
            batched = collected
            received.fulfill()
        }
        XCTAssertTrue(accepted)
        wait(for: [received], timeout: 3)
        XCTAssertEqual(batched.map(\.standardizedFileURL), urls.map(\.standardizedFileURL))

        // Non-file providers only must be rejected.
        let nonFileAccepted = DeviceCardView.collectDroppedFileURLs(
            from: [NSItemProvider(object: "not a file" as NSString)]
        ) { _ in
            XCTFail("Should not invoke completion for non-file providers")
        }
        XCTAssertFalse(nonFileAccepted)
    }

    // MARK: - 6. 10 GbE pipelining & TCP tuning

    func test_tcpParameters_enablesNoDelayAndKeepalive() throws {
        let params = TransferTCPParameters.make()
        XCTAssertEqual(params.serviceClass, .responsiveData)
        let tcp = try XCTUnwrap(params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        XCTAssertTrue(tcp.noDelay)
        XCTAssertTrue(tcp.enableKeepalive)
    }

    func test_deadlineWatchdog_firesOnExpiryAndSkipsCompletedOps() async throws {
        let queue = DispatchQueue(label: "test.watchdog")
        let watchdog = TCPDeadlineWatchdog(queue: queue)
        let expired = expectation(description: "watchdog fires")
        queue.suspend()
        let completedID = watchdog.register(timeoutSeconds: 0.04) {
            XCTFail("completed op must not fire")
        }
        watchdog.complete(completedID)
        _ = watchdog.register(timeoutSeconds: 0.06) {
            expired.fulfill()
        }
        queue.resume()
        await fulfillment(of: [expired], timeout: 5)
        watchdog.invalidate()
    }

    func test_diskChannels_streamAcrossBackpressure() async throws {
        let producer = DiskProducerAsyncConsumer(capacity: 2)
        let queue = DispatchQueue(label: "test.disk.producer")
        queue.async {
            for index in 0..<8 {
                guard producer.push(Data([UInt8(index)])) else { return }
            }
            producer.finish()
        }
        var collected: [UInt8] = []
        while let item = try await producer.next() {
            collected.append(contentsOf: item)
        }
        XCTAssertEqual(collected, Array(0..<8))
    }

    func test_tidalTransfer_pipelinedMultiChunkTCPLoopback() async throws {
        try requireLoopbackSockets()
        let root = try makeTempRoot()
        let fileA = root.appendingPathComponent("big-a.bin")
        let fileB = root.appendingPathComponent("big-b.bin")
        // > 5 chunks (> 5 MiB) to exercise the 4-chunk pipelined send/receive window.
        let bytesA = Data((0..<(3 * TidalTransferBatch.chunkBytes + 123)).map { UInt8($0 & 0xFF) })
        let bytesB = Data((0..<(2 * TidalTransferBatch.chunkBytes + 456)).map { UInt8(($0 &* 7) & 0xFF) })
        try bytesA.write(to: fileA)
        try bytesB.write(to: fileB)
        let plan = try TidalTransferBatch.plan([fileA, fileB])
        let destination = root.appendingPathComponent("dest", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        let params = TidalTransferChannel.tcpParameters()
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "test.ttb2.pipelined")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            let channel = TidalTransferChannel(connection)
            Task {
                defer { channel.cancel() }
                do {
                    guard try await channel.read(4) == TidalTransferChannel.magic else { return }
                    _ = try await channel.receive(authorize: { _, _, _ in destination }, progress: { _, _ in })
                } catch {
                    XCTFail("Receiver failed: \(error)")
                }
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }

        let port = try await waitForListenerPort(listener)
        let client = TidalTransferChannel(NWConnection(host: "127.0.0.1", port: port, using: TidalTransferChannel.tcpParameters()))
        defer { client.cancel() }
        try await client.connect()
        try await client.send(plan: plan, verify: { _ in true }, status: { _, _ in })

        let batches = try fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
        let batchDir = try XCTUnwrap(batches.first)
        XCTAssertEqual(try Data(contentsOf: batchDir.appendingPathComponent("big-a.bin")), bytesA)
        XCTAssertEqual(try Data(contentsOf: batchDir.appendingPathComponent("big-b.bin")), bytesB)
    }

    func test_clipboardBulk_pipelined1MiBFolderAndMultiChunkTCPLoopback() async throws {
        try requireLoopbackSockets()
        let root = try makeTempRoot()
        let folder = root.appendingPathComponent("DropFolder", isDirectory: true)
        let sub = folder.appendingPathComponent("Nested", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        // > 2.5 MiB so 1 MiB chunking spans 3 pipelined chunks.
        let largeBytes = Data((0..<(2 * ClipboardBulkFraming.chunkSize + 512_000)).map { UInt8(($0 &* 13) & 0xFF) })
        let smallBytes = Data("nested small file".utf8)
        try largeBytes.write(to: folder.appendingPathComponent("large.bin"))
        try smallBytes.write(to: sub.appendingPathComponent("note.txt"))

        let entries = try XCTUnwrap(ClipboardDropScanner.scan([folder], allowDirectories: true))
        let stubs = entries.map(\.stub)
        let regularURLs = entries.filter { $0.stub.isDirectory != true }.map(\.url)
        let total = stubs.reduce(Int64(0)) { $0 + $1.size }
        let manifest = ClipboardBulkManifest(updateId: UUID(), kind: .files, totalBytes: total, files: stubs)
        let key = SessionCrypto.deriveClipboardKey(from: SessionCrypto.generateSessionKey())
        let cacheDir = root.appendingPathComponent("TidalDriftClipboard", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let params = TransferTCPParameters.make()
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let serverQueue = DispatchQueue(label: "test.clipboard.bulk.server")
        let clientQueue = DispatchQueue(label: "test.clipboard.bulk.client")

        let received = expectation(description: "server received folder tree")
        let receivedBox = LockedValue<[URL]>([])

        listener.newConnectionHandler = { connection in
            let stream = ClipboardBulkStream(connection: connection, key: key, queue: serverQueue)
            Task {
                defer { stream.cancel() }
                do {
                    try await stream.awaitReady(timeout: 5)
                    let result = try await ClipboardBulkTransfer.receive(
                        manifest: manifest,
                        over: stream,
                        cacheDirectory: cacheDir
                    )
                    if case .files(let urls) = result {
                        receivedBox.set(urls)
                    }
                    try await stream.writeFrame(type: .done, body: Data())
                    received.fulfill()
                } catch {
                    XCTFail("Bulk receive failed: \(error)")
                }
            }
        }
        listener.start(queue: serverQueue)
        defer { listener.cancel() }

        let port = try await waitForListenerPort(listener)
        let connection = NWConnection(host: "127.0.0.1", port: port, using: TransferTCPParameters.make())
        let clientStream = ClipboardBulkStream(connection: connection, key: key, queue: clientQueue)
        defer { clientStream.cancel() }
        try await clientStream.awaitReady(timeout: 5)

        let progressCount = AtomicCounter()
        try await ClipboardBulkTransfer.send(
            .files(regularURLs),
            over: clientStream,
            chunkSize: ClipboardBulkFraming.chunkSize
        ) { _, _ in
            progressCount.increment()
        }
        let doneFrame = try await clientStream.readFrame()
        XCTAssertEqual(doneFrame?.type, .done)
        await fulfillment(of: [received], timeout: 5)

        let receivedURLs = receivedBox.get()
        XCTAssertGreaterThan(progressCount.value, 0)
        XCTAssertEqual(receivedURLs.count, 1)
        let stagedRoot = try XCTUnwrap(receivedURLs.first)
        XCTAssertEqual(stagedRoot.lastPathComponent, "DropFolder")
        XCTAssertEqual(try Data(contentsOf: stagedRoot.appendingPathComponent("large.bin")), largeBytes)
        XCTAssertEqual(try Data(contentsOf: stagedRoot.appendingPathComponent("Nested/note.txt")), smallBytes)
    }

    // MARK: - Helpers

    private func requireLoopbackSockets() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0, errno == EPERM || errno == EACCES {
            throw XCTSkip("TCP sockets unavailable in this sandbox.")
        }
        if fd >= 0 { Darwin.close(fd) }
    }

    private func waitForListenerPort(_ listener: NWListener) async throws -> NWEndpoint.Port {
        for _ in 0..<200 {
            if case .ready = listener.state, let port = listener.port, port.rawValue > 0 {
                return port
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw XCTSkip("Loopback listener did not become ready.")
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class LockedValue<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    func set(_ value: T) { lock.withLock { storage = value } }
    func get() -> T { lock.withLock { storage } }
}
