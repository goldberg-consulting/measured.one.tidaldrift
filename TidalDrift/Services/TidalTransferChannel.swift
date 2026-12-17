import Foundation
import Network
import CryptoKit

protocol TidalTransferLink: Sendable {
    func connect() async throws
    func cancel()
    func write(_ data: Data) async throws
    func read(_ count: Int, seconds: Int) async throws -> Data
}

/// One bounded TCP stream. The magic is outside v1 TidalDrop's legal header
/// lengths, so an older receiver closes before any names or payload are sent.
final class TidalTransferChannel: Sendable {
    static let magic = Data("TTB2".utf8)
    enum Reply: UInt8 { case ready = 1, accepted, saved, unavailable, declined, failed }
    struct Failure: LocalizedError {
        let text: String
        init(_ text: String) { self.text = text }
        var errorDescription: String? { text }
    }

    struct Unconfirmed: LocalizedError {
        var errorDescription: String? { "The saved copy wasn’t confirmed. Check the receiving Mac before sending again." }
    }

    private let link: any TidalTransferLink
    init(_ connection: NWConnection) { link = TidalTransferTCP(connection) }
    init(link: any TidalTransferLink) { self.link = link }
    func connect() async throws { try await link.connect() }
    func cancel() { link.cancel() }
    func write(_ data: Data) async throws { try await link.write(data) }
    func read(_ count: Int, seconds: Int = 60) async throws -> Data {
        try await link.read(count, seconds: seconds)
    }

    func reply(_ value: Reply) async throws { try await write(Data([value.rawValue])) }

    static func check(_ message: Data, expecting expected: Reply) throws {
        switch message.first.flatMap(Reply.init(rawValue:)) {
        case expected: return
        case .unavailable: throw Failure("Open Tidal Transfer on the other Mac and enable receiving. It can accept one batch at a time.")
        case .declined: throw Failure("The other Mac didn’t accept the batch.")
        default: throw Failure("The other Mac couldn’t finish the transfer.")
        }
    }

    static func length(_ count: Int) -> Data {
        withUnsafeBytes(of: UInt32(count).bigEndian) { Data($0) }
    }

    func senderStream() async throws -> TidalTransferSecureStream {
        try await write(Self.magic)
        do {
            try Self.check(await read(1, seconds: 8), expecting: .ready)
        } catch let error as Failure where error.text == "The other Mac closed the connection." {
            throw Failure("Update TidalDrift on the other Mac. Both Macs must support encrypted batches.")
        }
        let handshake = TidalTransferHandshake()
        try await write(handshake.commitment)
        let receiver = try await read(32, seconds: 8)
        try await write(handshake.publicKey)
        return try TidalTransferSecureStream(channel: self, keys: handshake.asSender(receiver: receiver))
    }

    func receiverStream() async throws -> TidalTransferSecureStream {
        try await reply(.ready)
        let commitment = try await read(32, seconds: 8)
        let handshake = TidalTransferHandshake()
        try await write(handshake.publicKey)
        let sender = try await read(32, seconds: 8)
        let keys = try handshake.asReceiver(sender: sender, commitment: commitment)
        return TidalTransferSecureStream(channel: self, keys: keys)
    }

    /// Only the encrypted count and total are offered before confirmation.
    /// Neither a forged acceptance nor a discovered device name grants trust.
    static func summary(count: Int, total: Int64) -> Data {
        length(count) + withUnsafeBytes(of: total.bigEndian) { Data($0) }
    }

    func send(plan: TidalTransferBatch.Plan, verify: @escaping @Sendable (String) async -> Bool,
              status: @escaping @Sendable (String, Double?) async -> Void) async throws {
        let stream = try await senderStream()
        try await stream.write(Self.summary(count: plan.count, total: plan.total), as: .summary)
        await status("Compare codes on both Macs…", nil)
        let _: Bool = try await stream.approve { code in
            guard await verify(code) else { return nil }
            await status("Waiting for approval · \(code)", nil)
            return true
        }
        try Task.checkCancellation()
        await status("Sending the encrypted file list…", nil)
        try await stream.write(Self.length(plan.manifest.count), as: .length)
        try await stream.write(plan.manifest, as: .manifest)
        try await stream.expect(.ready, as: .ready)
        var digest = SHA256()
        digest.update(data: plan.manifest)
        var sent: Int64 = 0
        var lastUpdate = -Double.infinity
        try await TidalTransferBatch.send(plan, write: { chunk in
            digest.update(data: chunk)
            try await stream.write(chunk, as: .content)
            sent += Int64(chunk.count)
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastUpdate >= 0.12 {
                lastUpdate = now
                await status("Sending…", Double(sent) / Double(max(1, plan.total)))
            }
        }, progress: { _ in })
        try Task.checkCancellation()
        await status("Waiting for the saved copy…", nil)
        try Task.checkCancellation()
        // Once END1 is attempted the receiver might publish the complete batch.
        do {
            try await stream.write(Data("END1".utf8) + Data(digest.finalize()), as: .commit)
            try await stream.expect(.saved, as: .receipt, seconds: 600)
        } catch { throw Unconfirmed() }
    }

    /// Called after the listener has consumed the magic and reserved one receive slot.
    func receive(authorize: @escaping @Sendable (Int, Int64, String) async -> URL?,
                 progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> URL {
        let stream = try await receiverStream()
        let summary = try await stream.read(12, as: .summary, seconds: 8)
        let count = summary.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
        let total = summary.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self).bigEndian }
        guard (1...TidalTransferBatch.maxEntries).contains(count), (0...TidalTransferBatch.maxTotalBytes).contains(total)
        else { throw Failure("Invalid batch size.") }
        let folder: URL = try await stream.approve { code in
            await authorize(count, total, code)
        }
        try Task.checkCancellation()
        let size = try await stream.read(4, as: .length, seconds: 95).withUnsafeBytes {
            Int($0.loadUnaligned(as: UInt32.self).bigEndian)
        }
        let manifest = try await stream.read(size, as: .manifest)
        let offer = try TidalTransferBatch.inspect(manifest)
        guard offer.count == count, offer.total == total else {
            try await stream.reply(.failed, as: .ready)
            throw Failure("The file list didn’t match the approved batch.")
        }
        try Task.checkCancellation()
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Batch.receive checks free space with fstatfs on the pinned target.
        // URL's optional “important usage” estimate may be zero on writable
        // volumes even when the full batch and metadata fit.
        var digest = SHA256()
        digest.update(data: manifest)
        try await stream.reply(.ready, as: .ready)
        let result = try await TidalTransferBatch.receive(manifest: manifest, into: folder, read: { needed in
            let next = try await stream.read(needed, as: .content)
            digest.update(data: next)
            return next
        }, progress: { progress($0, offer.total) }, verifyEnd: {
            let expected = Data("END1".utf8) + Data(digest.finalize())
            guard try await stream.read(expected.count, as: .commit) == expected else {
                try await stream.reply(.failed, as: .receipt)
                throw Failure("The batch didn’t pass its integrity check.")
            }
        })
        // Once published, the receiver owns a complete copy even if the sender
        // disconnects just before this acknowledgement reaches it.
        try? await stream.reply(.saved, as: .receipt)
        return result
    }
}

private final class TidalTransferTCP: TidalTransferLink {
    typealias Failure = TidalTransferChannel.Failure
    let connection: NWConnection
    init(_ connection: NWConnection) { self.connection = connection }
    func cancel() { connection.cancel() }

    private func bounded<T: Sendable>(_ seconds: Int, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await body()
                } onCancel: { self.cancel() }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw Failure("The other Mac didn’t respond in time.")
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }

    func connect() async throws {
        try await bounded(6) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let once = AtomicFlag()
                self.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if once.compareAndSwap(expected: false, desired: true) { cont.resume() }
                    case .failed, .waiting, .cancelled:
                        if once.compareAndSwap(expected: false, desired: true) {
                            cont.resume(throwing: Failure("Couldn’t reach Tidal Transfer on that Mac."))
                        }
                    default: break
                    }
                }
                self.connection.start(queue: DispatchQueue(label: "com.tidaldrift.transfer.peer", qos: .userInitiated))
            }
        }
    }

    func write(_ data: Data) async throws {
        try await bounded(60) {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.connection.send(content: data, completion: .contentProcessed { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                })
            }
        }
    }

    func read(_ count: Int, seconds: Int = 60) async throws -> Data {
        guard count > 0, count <= TidalTransferBatch.maxManifestBytes + TidalTransferCipher.tagBytes else { throw Failure("Invalid batch length.") }
        // A single deadline covers even a peer that only sends one byte at a time.
        return try await bounded(seconds) {
            var buffer = Data()
            while buffer.count < count {
                let needed = count - buffer.count
                let part: Data = try await withCheckedThrowingContinuation { cont in
                    self.connection.receive(minimumIncompleteLength: needed, maximumLength: needed) { data, _, _, error in
                        if let error {
                            cont.resume(throwing: error)
                        } else if let data, !data.isEmpty {
                            cont.resume(returning: data)
                        } else {
                            cont.resume(throwing: Failure("The other Mac closed the connection."))
                        }
                    }
                }
                if part.count == count { return part }
                buffer.append(part)
            }
            return buffer
        }
    }
}
