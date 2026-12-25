import Darwin
import Foundation
import Network
import CryptoKit
import OSLog

/// One framed, sealed TCP stream of the clipboard bulk protocol.
/// Wraps `PipelinedTCPConnection` with async frame reads and pipelined writes,
/// enforcing the frame-length cap and the seal rules (keyed sessions reject plaintext).
final class ClipboardBulkStream: @unchecked Sendable {
    private let transport: PipelinedTCPConnection
    private let key: SymmetricKey?

    init(connection: NWConnection, key: SymmetricKey?, queue: DispatchQueue) {
        self.transport = PipelinedTCPConnection(connection: connection, queue: queue, maxInFlight: 4)
        self.key = key
    }

    func cancel() {
        transport.cancel()
    }

    /// Wait until the connection is ready, or throw.
    func awaitReady(timeout: TimeInterval) async throws {
        try await transport.awaitReady(
            timeout: timeout,
            timeoutError: ClipboardBulkError.timedOut,
            failureError: ClipboardBulkError.connectionFailed
        )
    }

    func writeFrame(
        type: ClipboardBulkFrameType,
        body: Data,
        timeout: TimeInterval = LocalCastConfiguration.clipboardIdleTimeout
    ) async throws {
        guard let frame = ClipboardBulkFraming.encodeFrame(type: type, body: body, key: key) else {
            throw ClipboardBulkError.sealRejected
        }
        try await transport.write(
            frame,
            timeout: timeout,
            timeoutError: ClipboardBulkError.timedOut,
            mapError: { _ in ClipboardBulkError.connectionFailed }
        )
    }

    func writeChunkPipelined(
        sequence: UInt32,
        content: Data,
        timeout: TimeInterval = LocalCastConfiguration.clipboardIdleTimeout
    ) async throws {
        guard let frame = ClipboardBulkFraming.encodeChunkFrame(sequence: sequence, content: content, key: key) else {
            throw ClipboardBulkError.sealRejected
        }
        try await transport.writePipelined(
            frame,
            timeout: timeout,
            timeoutError: ClipboardBulkError.timedOut,
            mapError: { _ in ClipboardBulkError.connectionFailed }
        )
    }

    func writePrefixedPlaintextPipelined(
        _ plaintext: Data,
        timeout: TimeInterval = LocalCastConfiguration.clipboardIdleTimeout
    ) async throws {
        guard let frame = ClipboardBulkFraming.sealPrefixedFrame(plaintext, key: key) else {
            throw ClipboardBulkError.sealRejected
        }
        try await transport.writePipelined(
            frame,
            timeout: timeout,
            timeoutError: ClipboardBulkError.timedOut,
            mapError: { _ in ClipboardBulkError.connectionFailed }
        )
    }

    func flush() async throws {
        try await transport.flush()
    }

    /// Read one frame. Returns nil on orderly remote close before any bytes.
    func readFrame(
        timeout: TimeInterval = LocalCastConfiguration.clipboardIdleTimeout
    ) async throws -> (type: ClipboardBulkFrameType, body: Data)? {
        guard let header = try await transport.readExactly(
            4,
            timeout: timeout,
            eofAllowed: true,
            timeoutError: ClipboardBulkError.timedOut,
            eofError: ClipboardBulkError.badFrame,
            mapError: { _ in ClipboardBulkError.connectionFailed }
        ) else { return nil }

        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.bigEndian
        guard length > 0, Int(length) <= ClipboardBulkFraming.maxFrameLength else {
            throw ClipboardBulkError.frameTooLarge
        }
        guard let sealed = try await transport.readExactly(
            Int(length),
            timeout: timeout,
            eofAllowed: false,
            timeoutError: ClipboardBulkError.timedOut,
            eofError: ClipboardBulkError.badFrame,
            mapError: { _ in ClipboardBulkError.connectionFailed }
        ) else {
            throw ClipboardBulkError.badFrame
        }
        guard let plaintext = ClipboardBulkFraming.unseal(sealed, key: key) else {
            throw ClipboardBulkError.sealRejected
        }
        guard let frame = ClipboardBulkFraming.decodeFrame(plaintext) else {
            throw ClipboardBulkError.badFrame
        }
        return frame
    }
}

// MARK: - Content streaming

enum ClipboardBulkTransfer {
    private static let chunkHeaderBytes = 5 // 1-byte type tag + 4-byte BE sequence

    /// Stream `content` as chunk frames followed by a trailer. Chunks never
    /// span file boundaries, so the receiver can attribute every byte to the
    /// current manifest entry.
    static func send(
        _ content: ClipboardBulkContent,
        over stream: ClipboardBulkStream,
        chunkSize: Int = ClipboardBulkFraming.chunkSize,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        let effectiveChunk = max(1, min(chunkSize, ClipboardBulkFraming.chunkSize))
        let totalBytes = content.totalBytes
        var hasher = SHA256()
        var sentBytes: Int64 = 0
        var lastReport = -Double.infinity

        func reportProgress(force: Bool = false) {
            guard let progress else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if force || now - lastReport >= 0.1 {
                lastReport = now
                progress(sentBytes, totalBytes)
            }
        }

        switch content {
        case .data(_, let data):
            var sequence: UInt32 = 0
            var offset = 0
            while offset < data.count {
                try Task.checkCancellation()
                let end = min(offset + effectiveChunk, data.count)
                let slice = data[offset..<end]
                hasher.update(data: slice)
                try await stream.writeChunkPipelined(sequence: sequence, content: slice)
                sequence &+= 1
                sentBytes += Int64(slice.count)
                reportProgress()
                offset = end
            }
        case .files(let urls):
            let channel = DiskProducerAsyncConsumer(capacity: 4)
            let ioQueue = DispatchQueue(label: "com.tidaldrift.clipboard.disk.read", qos: .userInitiated)
            ioQueue.async {
                produceFileFrames(urls: urls, chunkSize: effectiveChunk, into: channel)
            }
            defer { channel.cancel() }

            while let plaintext = try await channel.next() {
                try Task.checkCancellation()
                let payload = plaintext.dropFirst(chunkHeaderBytes)
                hasher.update(data: payload)
                try await stream.writePrefixedPlaintextPipelined(plaintext)
                sentBytes += Int64(payload.count)
                reportProgress()
            }
        }

        try await stream.flush()
        reportProgress(force: true)

        let trailer = ClipboardBulkTrailer(sha256: Data(hasher.finalize()))
        try await stream.writeFrame(type: .trailer, body: try JSONEncoder().encode(trailer))
    }

    private static func produceFileFrames(urls: [URL], chunkSize: Int, into channel: DiskProducerAsyncConsumer) {
        var sequence: UInt32 = 0
        do {
            for url in urls {
                let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw ClipboardBulkError.fileUnreadable }
                defer { close(fd) }
                _ = fcntl(fd, F_RDAHEAD, 1)

                while true {
                    var plaintext = Data(count: chunkHeaderBytes + chunkSize)
                    let bytesRead = readChunk(from: fd, into: &plaintext, maxBytes: chunkSize)
                    if bytesRead < 0 {
                        throw ClipboardBulkError.fileUnreadable
                    }
                    if bytesRead == 0 { break }

                    plaintext.count = chunkHeaderBytes + bytesRead
                    plaintext[0] = ClipboardBulkFrameType.chunk.rawValue
                    var seqBE = sequence.bigEndian
                    withUnsafeBytes(of: &seqBE) { seqBytes in
                        for index in 0..<4 { plaintext[1 + index] = seqBytes[index] }
                    }
                    sequence &+= 1
                    guard channel.push(plaintext) else { return }
                }
            }
            channel.finish()
        } catch {
            channel.finish(error: error)
        }
    }

    private static func readChunk(from fd: Int32, into buffer: inout Data, maxBytes: Int) -> Int {
        var total = 0
        while total < maxBytes {
            let count = buffer.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: chunkHeaderBytes + total), maxBytes - total)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return -1
            }
            if count == 0 { break }
            total += count
        }
        return total
    }

    /// Receive chunk frames per `manifest` until the trailer, verifying the
    /// monotonic sequence, byte accounting, and content digest.
    static func receive(
        manifest: ClipboardBulkManifest,
        over stream: ClipboardBulkStream,
        cacheDirectory: URL?
    ) async throws -> ClipboardBulkReceived {
        guard manifest.totalBytes >= 0,
              manifest.totalBytes <= LocalCastConfiguration.clipboardMaxTransferBytes,
              (manifest.files?.count ?? 0) <= LocalCastConfiguration.clipboardMaxFiles else {
            throw ClipboardBulkError.limitExceeded
        }

        guard (manifest.kind == .files) == (manifest.files != nil),
              manifest.kind != .files || manifest.files?.isEmpty == false else {
            throw ClipboardBulkError.manifestMismatch
        }

        if let stubs = manifest.files {
            guard manifest.kind == .files, let cacheDirectory else { throw ClipboardBulkError.manifestMismatch }
            return try await receiveFiles(stubs: stubs, manifest: manifest, over: stream, cacheDirectory: cacheDirectory)
        }

        var hasher = SHA256()
        var expectedSequence: UInt32 = 0
        var receivedBytes: Int64 = 0
        var data = Data()
        data.reserveCapacity(Int(manifest.totalBytes))
        while receivedBytes < manifest.totalBytes {
            try Task.checkCancellation()
            guard let frame = try await stream.readFrame(), frame.type == .chunk,
                  let chunk = ClipboardBulkFraming.decodeChunkBody(frame.body),
                  chunk.sequence == expectedSequence,
                  receivedBytes + Int64(chunk.content.count) <= manifest.totalBytes else {
                throw ClipboardBulkError.badFrame
            }
            expectedSequence &+= 1
            hasher.update(data: chunk.content)
            data.append(chunk.content)
            receivedBytes += Int64(chunk.content.count)
        }

        try await verifyTrailer(stream: stream, hasher: hasher)
        return .data(kind: manifest.kind, data: data)
    }

    /// Sum of the per-file sizes a peer declared, or nil if any size is
    /// negative, over the transfer cap, or the sum overflows.
    static func declaredTotal(of stubs: [ClipboardFileStub]) -> Int64? {
        var total: Int64 = 0
        for stub in stubs {
            guard stub.size >= 0, stub.size <= LocalCastConfiguration.clipboardMaxTransferBytes else { return nil }
            if stub.isDirectory == true, stub.size != 0 { return nil }
            let (sum, overflow) = total.addingReportingOverflow(stub.size)
            guard !overflow, sum <= LocalCastConfiguration.clipboardMaxTransferBytes else { return nil }
            total = sum
        }
        return total
    }

    private struct ValidatedEntry: Sendable {
        let components: [String]
        let isDirectory: Bool
        let size: Int64
    }

    private static func validateTreeStubs(_ stubs: [ClipboardFileStub]) throws -> [ValidatedEntry] {
        var seenCanonical: Set<String> = []
        var createdDirs: Set<String> = []
        var validated: [ValidatedEntry] = []
        validated.reserveCapacity(stubs.count)

        for stub in stubs {
            let rawPath = stub.relativePath ?? stub.name
            guard let parts = ClipboardDropScanner.sanitizeRelativePath(rawPath) else {
                throw ClipboardBulkError.manifestMismatch
            }
            let joined = parts.joined(separator: "/")
            let canonical = joined
                .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                .precomposedStringWithCanonicalMapping
            guard seenCanonical.insert(canonical).inserted else {
                throw ClipboardBulkError.manifestMismatch
            }
            if parts.count > 1 {
                let parent = parts.dropLast().joined(separator: "/")
                guard createdDirs.contains(parent) else {
                    throw ClipboardBulkError.manifestMismatch
                }
            }
            let isDir = stub.isDirectory == true
            if isDir {
                guard stub.size == 0 else { throw ClipboardBulkError.manifestMismatch }
                createdDirs.insert(joined)
            }
            validated.append(ValidatedEntry(components: parts, isDirectory: isDir, size: stub.size))
        }
        return validated
    }

    private static func receiveFiles(
        stubs: [ClipboardFileStub],
        manifest: ClipboardBulkManifest,
        over stream: ClipboardBulkStream,
        cacheDirectory: URL
    ) async throws -> ClipboardBulkReceived {
        guard let declaredTotal = Self.declaredTotal(of: stubs),
              declaredTotal == manifest.totalBytes,
              declaredTotal <= LocalCastConfiguration.clipboardMaxTransferBytes else {
            throw ClipboardBulkError.limitExceeded
        }

        let isTree = stubs.contains { $0.relativePath != nil || $0.isDirectory == true }
        let validatedEntries: [ValidatedEntry]?
        if isTree {
            validatedEntries = try validateTreeStubs(stubs)
        } else {
            for stub in stubs where ClipboardBulkFraming.sanitizeFileName(stub.name) == nil {
                throw ClipboardBulkError.manifestMismatch
            }
            validatedEntries = nil
        }

        let staging = cacheDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var failed = true
        defer { if failed { try? FileManager.default.removeItem(at: staging) } }

        let channel = AsyncProducerDiskConsumer(capacity: 4)
        let ioQueue = DispatchQueue(label: "com.tidaldrift.clipboard.disk.write", qos: .userInitiated)
        let writerTask = Task<Result<[URL], Error>, Never> {
            await withCheckedContinuation { cont in
                ioQueue.async {
                    let outcome: Result<[URL], Error>
                    if let validatedEntries {
                        outcome = writeStagedTree(entries: validatedEntries, into: staging, channel: channel)
                    } else {
                        outcome = writeStagedFlatFiles(stubs: stubs, into: staging, channel: channel)
                    }
                    cont.resume(returning: outcome)
                }
            }
        }

        let (hasher, readError) = await streamChunks(for: stubs, over: stream, into: channel)

        let writeResult = await writerTask.value
        if let readError { throw readError }
        let urls = try writeResult.get()

        try await verifyTrailer(stream: stream, hasher: hasher)
        failed = false
        return .files(urls)
    }

    private static func streamChunks(
        for stubs: [ClipboardFileStub],
        over stream: ClipboardBulkStream,
        into channel: AsyncProducerDiskConsumer
    ) async -> (SHA256, Error?) {
        var hasher = SHA256()
        var expectedSequence: UInt32 = 0
        do {
            for stub in stubs where stub.isDirectory != true {
                var remaining = stub.size
                while remaining > 0 {
                    try Task.checkCancellation()
                    guard let frame = try await stream.readFrame(), frame.type == .chunk,
                          let chunk = ClipboardBulkFraming.decodeChunkBody(frame.body),
                          chunk.sequence == expectedSequence,
                          Int64(chunk.content.count) <= remaining else {
                        throw ClipboardBulkError.badFrame
                    }
                    expectedSequence &+= 1
                    hasher.update(data: chunk.content)
                    try await channel.push(chunk.content)
                    remaining -= Int64(chunk.content.count)
                }
            }
            channel.finish()
            return (hasher, nil)
        } catch {
            channel.finish(error: error)
            return (hasher, error)
        }
    }

    private static func writeStagedFlatFiles(
        stubs: [ClipboardFileStub],
        into staging: URL,
        channel: AsyncProducerDiskConsumer
    ) -> Result<[URL], Error> {
        var urls: [URL] = []
        urls.reserveCapacity(stubs.count)
        do {
            for stub in stubs {
                guard let safeName = ClipboardBulkFraming.sanitizeFileName(stub.name) else {
                    throw ClipboardBulkError.manifestMismatch
                }
                let destination = ClipboardBulkFraming.collisionFreeURL(for: safeName, in: staging)
                let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw ClipboardBulkError.fileUnreadable }
                var needsClose = true
                defer { if needsClose { close(fd) } }
                try drainFileBytes(size: stub.size, into: fd, from: channel)
                needsClose = false
                guard close(fd) == 0 else { throw ClipboardBulkError.fileUnreadable }
                urls.append(destination)
            }
            return .success(urls)
        } catch {
            channel.fail(error)
            return .failure(error)
        }
    }

    private static func writeStagedTree(
        entries: [ValidatedEntry],
        into staging: URL,
        channel: AsyncProducerDiskConsumer
    ) -> Result<[URL], Error> {
        let rootFD = open(staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            channel.fail(ClipboardBulkError.fileUnreadable)
            return .failure(ClipboardBulkError.fileUnreadable)
        }
        defer { close(rootFD) }

        var topLevelURLs: [URL] = []
        do {
            for entry in entries {
                let relative = entry.components.joined(separator: "/")
                if entry.isDirectory {
                    let parentFD = entry.components.count == 1 ? dup(rootFD) :
                        openat(
                            rootFD,
                            entry.components.dropLast().joined(separator: "/"),
                            O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
                        )
                    guard parentFD >= 0 else { throw ClipboardBulkError.fileUnreadable }
                    defer { close(parentFD) }
                    guard let leaf = entry.components.last,
                          mkdirat(parentFD, leaf, 0o700) == 0 else {
                        throw ClipboardBulkError.fileUnreadable
                    }
                } else {
                    let fd = openat(rootFD, relative, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
                    guard fd >= 0 else { throw ClipboardBulkError.fileUnreadable }
                    var needsClose = true
                    defer { if needsClose { close(fd) } }
                    try drainFileBytes(size: entry.size, into: fd, from: channel)
                    needsClose = false
                    guard close(fd) == 0 else { throw ClipboardBulkError.fileUnreadable }
                }

                if entry.components.count == 1 {
                    topLevelURLs.append(staging.appendingPathComponent(entry.components[0], isDirectory: entry.isDirectory))
                }
            }
            return .success(topLevelURLs)
        } catch {
            channel.fail(error)
            return .failure(error)
        }
    }

    private static func drainFileBytes(size: Int64, into fd: Int32, from channel: AsyncProducerDiskConsumer) throws {
        var remaining = size
        while remaining > 0 {
            switch channel.pop() {
            case .success(let chunk?):
                guard Int64(chunk.count) <= remaining else { throw ClipboardBulkError.badFrame }
                try writeAll(chunk, to: fd)
                remaining -= Int64(chunk.count)
            case .success(nil):
                throw ClipboardBulkError.badFrame
            case .failure(let error):
                throw error
            }
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ClipboardBulkError.fileUnreadable
                }
                guard written > 0 else { throw ClipboardBulkError.fileUnreadable }
                offset += written
            }
        }
    }

    private static func verifyTrailer(stream: ClipboardBulkStream, hasher: SHA256) async throws {
        guard let frame = try await stream.readFrame(), frame.type == .trailer,
              let trailer = try? JSONDecoder().decode(ClipboardBulkTrailer.self, from: frame.body) else {
            throw ClipboardBulkError.badFrame
        }
        let digest = Data(hasher.finalize())
        guard SessionCrypto.constantTimeEquals(digest, trailer.sha256) else {
            throw ClipboardBulkError.digestMismatch
        }
    }
}
