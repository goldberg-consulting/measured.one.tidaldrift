import CryptoKit
import Foundation

/// TTB2 uses a fresh key agreement for every batch. The sender commits to its
/// public key before the receiver reveals its own. This prevents either side
/// from choosing a last-minute key to force a particular comparison code.
struct TidalTransferHandshake {
    typealias Failure = TidalTransferChannel.Failure
    private let key = Curve25519.KeyAgreement.PrivateKey()
    var publicKey: Data { key.publicKey.rawRepresentation }
    var commitment: Data { Self.commit(publicKey) }

    private static func commit(_ key: Data) -> Data {
        Data(SHA256.hash(data: TidalTransferChannel.magic + key))
    }

    func asSender(receiver: Data) throws -> Keys {
        try derive(peer: receiver, isSender: true)
    }

    func asReceiver(sender: Data, commitment: Data) throws -> Keys {
        guard Self.commit(sender) == commitment else { throw Failure("The transfer verification failed.") }
        return try derive(peer: sender, isSender: false)
    }

    struct Keys {
        let code: String
        let outbound: SymmetricKey
        let inbound: SymmetricKey
    }

    private func derive(peer: Data, isSender: Bool) throws -> Keys {
        let peerKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        let shared = try key.sharedSecretFromKeyAgreement(with: peerKey)
        let transcript = TidalTransferChannel.magic + (isSender ? publicKey + peer : peer + publicKey)
        func expand(_ label: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: transcript, sharedInfo: Data(label.utf8), outputByteCount: 32
            )
        }
        let sender = expand("sender")
        let receiver = expand("receiver")
        // Separate material for the short authentication string. Both users
        // must confirm it independently before the manifest leaves the sender.
        let number = expand("comparison").withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian } % 100_000_000
        let code = String(format: "%04d %04d", Int(number / 10_000), Int(number % 10_000))
        return Keys(code: code, outbound: isSender ? sender : receiver, inbound: isSender ? receiver : sender)
    }
}

/// One cipher per direction. The plaintext length and operation are fixed by
/// the current protocol step. The implicit counter authenticates record order.
struct TidalTransferCipher {
    enum Kind: UInt8 { case summary = 1, approval, length, manifest, ready, content, commit, receipt }
    static let tagBytes = 16
    private let key: SymmetricKey
    private var sequence: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    private mutating func nextNonce() throws -> AES.GCM.Nonce {
        guard sequence < UInt64.max else { throw TidalTransferChannel.Failure("Transfer record limit reached.") }
        let current = sequence
        sequence += 1
        var bytes = [UInt8](repeating: 0, count: 12)
        withUnsafeBytes(of: current.bigEndian) { seqBytes in
            for index in 0..<8 { bytes[4 + index] = seqBytes[index] }
        }
        return try AES.GCM.Nonce(data: bytes)
    }

    mutating func seal(_ data: Data, as kind: Kind) throws -> Data {
        let nonce = try nextNonce()
        let box = try AES.GCM.seal(data, using: key, nonce: nonce, authenticating: Data([kind.rawValue]))
        var record = Data(capacity: box.ciphertext.count + Self.tagBytes)
        record.append(box.ciphertext)
        record.append(box.tag)
        return record
    }

    mutating func open(_ record: Data, as kind: Kind) throws -> Data {
        guard record.count > Self.tagBytes else { throw TidalTransferChannel.Failure("Invalid transfer record.") }
        let box = try AES.GCM.SealedBox(nonce: nextNonce(), ciphertext: record.dropLast(Self.tagBytes),
                                        tag: record.suffix(Self.tagBytes))
        return try AES.GCM.open(box, using: key, authenticating: Data([kind.rawValue]))
    }
}

/// The raw channel only carries the fixed-size negotiation and sealed records.
/// File names, file contents and terminal receipts always use the sealed path.
actor TidalTransferSecureStream {
    typealias Kind = TidalTransferCipher.Kind
    typealias Reply = TidalTransferChannel.Reply
    typealias Failure = TidalTransferChannel.Failure
    private let channel: TidalTransferChannel
    private var outbound: TidalTransferCipher
    private var inbound: TidalTransferCipher
    nonisolated let code: String

    init(channel: TidalTransferChannel, keys: TidalTransferHandshake.Keys) {
        self.channel = channel
        code = keys.code
        outbound = TidalTransferCipher(key: keys.outbound)
        inbound = TidalTransferCipher(key: keys.inbound)
    }

    func write(_ bytes: Data, as kind: Kind) async throws {
        try await channel.write(outbound.seal(bytes, as: kind))
    }

    func writePipelined(_ bytes: Data, as kind: Kind) async throws {
        let sealed = try outbound.seal(bytes, as: kind)
        try await channel.writePipelined(sealed)
    }

    func flush() async throws {
        try await channel.flush()
    }

    func read(_ count: Int, as kind: Kind, seconds: Int = 60) async throws -> Data {
        guard (1...TidalTransferBatch.maxManifestBytes).contains(count) else { throw Failure("Invalid batch length.") }
        let record = try await channel.read(count + TidalTransferCipher.tagBytes, seconds: seconds)
        do { return try inbound.open(record, as: kind) } catch { throw Failure("The transfer didn’t pass the security check.") }
    }

    func reply(_ value: Reply, as kind: Kind) async throws {
        try await write(Data([value.rawValue]), as: kind)
    }

    func expect(_ expected: Reply, as kind: Kind, seconds: Int = 60) async throws {
        let message = try await read(1, as: kind, seconds: seconds)
        try TidalTransferChannel.check(message, expecting: expected)
    }

    /// Race the local prompt against a peer decline or disconnect. Either
    /// refusal dismisses both prompts without waiting for the expiry timer.
    nonisolated func approve<T: Sendable>(_ decide: @escaping @Sendable (String) async -> T?) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                guard let decision = await decide(self.code) else {
                    try Task.checkCancellation()
                    try await self.reply(.declined, as: .approval)
                    throw Failure("Transfer cancelled. The code wasn’t confirmed.")
                }
                try Task.checkCancellation()
                try await self.reply(.accepted, as: .approval)
                return decision
            }
            group.addTask {
                try await self.expect(.accepted, as: .approval, seconds: 95)
                return nil
            }
            var approved: T?
            for try await value in group {
                if let value { approved = value }
            }
            guard let approved else { throw CancellationError() }
            return approved
        }
    }
}
