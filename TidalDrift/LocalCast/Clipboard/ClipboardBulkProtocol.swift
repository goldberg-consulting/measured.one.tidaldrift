import Foundation
import CryptoKit

/// Wire protocol for the clipboard bulk channel (TCP, `LocalCastConfiguration.clipboardPort`).
///
/// Every frame travels as `[UInt32 big-endian length][sealed bytes]`. On a
/// keyed session the sealed bytes are `SessionCrypto.encrypt` output under the
/// HKDF clipboard subkey; on a keyless session they carry the plaintext flag.
/// The first plaintext byte is the frame type tag. Chunk frames prepend a
/// 4-byte per-transfer sequence number so frames from one transfer cannot be
/// spliced into another under the same session key.

enum ClipboardBulkFrameType: UInt8 {
    case hello = 1     // JSON ClipboardBulkHello
    case helloAck = 2  // JSON ClipboardBulkManifest (fetch direction)
    case chunk = 3     // 4-byte BE sequence + content bytes
    case trailer = 4   // JSON ClipboardBulkTrailer
    case done = 5      // Receiver confirms a verified push so the pusher can close
}

/// First frame on every connection. `push` supplies its own manifest;
/// `fetch` presents a token and receives the manifest in the hello-ack.
struct ClipboardBulkHello: Codable {
    enum Operation: String, Codable {
        case push
        case fetch
    }

    let op: Operation
    let token: Data
    let manifest: ClipboardBulkManifest?
    /// Optional receiver chunk-size capability (bytes) advertised on fetch.
    var maxChunkSize: Int?
}

struct ClipboardBulkManifest: Codable {
    let updateId: UUID
    let kind: ClipboardContentKind
    let totalBytes: Int64
    let files: [ClipboardFileStub]?

    /// Canonical SHA-256 binding file/folder names, relative paths, directory
    /// flags, sizes, and ordering for manifests delivered over TCP.
    static func filesDigest(_ stubs: [ClipboardFileStub]) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("manifest-v2".utf8))
        for stub in stubs {
            let entry = "\(stub.relativePath ?? stub.name)\u{0}\(stub.isDirectory == true ? "D" : "F")\u{0}\(stub.size)\n"
            hasher.update(data: Data(entry.utf8))
        }
        return Data(hasher.finalize())
    }

    /// Ensure received bytes are attributed to exactly the offered files.
    func matches(_ offer: ClipboardBulkOffer, kind expectedKind: ClipboardContentKind) -> Bool {
        guard kind == expectedKind, totalBytes == offer.totalBytes else { return false }
        if offer.files != nil {
            return files == offer.files
        }
        if let expectedDigest = offer.manifestDigest, let expectedCount = offer.entryCount, let files {
            return files.count == expectedCount
                && expectedCount > 0
                && expectedCount <= LocalCastConfiguration.clipboardMaxFiles
                && SessionCrypto.constantTimeEquals(Self.filesDigest(files), expectedDigest)
        }
        return files == nil
    }
}

struct ClipboardBulkTrailer: Codable {
    let sha256: Data
}

/// Large text rides the bulk channel as JSON so the RTF rendition survives.
struct ClipboardTextContent: Codable {
    let text: String
    let rtf: Data?
    var html: Data? = nil
}

/// What a completed inbound transfer delivers.
enum ClipboardBulkReceived {
    case data(kind: ClipboardContentKind, data: Data)
    /// Files staged in a cache directory, in manifest order.
    case files([URL])
}

/// Outbound content a transfer streams.
enum ClipboardBulkContent {
    case data(kind: ClipboardContentKind, data: Data)
    case files([URL])

    var totalBytes: Int64 {
        switch self {
        case .data(_, let data):
            return Int64(data.count)
        case .files(let urls):
            return urls.reduce(Int64(0)) {
                $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
    }
}

enum ClipboardBulkError: Error, LocalizedError {
    case connectionFailed
    case badFrame
    case frameTooLarge
    case sealRejected
    case tokenRejected
    case manifestMismatch
    case digestMismatch
    case limitExceeded
    case timedOut
    case cancelled
    // Deliberately carries no file name: this description reaches the logs,
    // and file names are user content (potentially PHI/PII).
    case fileUnreadable

    var errorDescription: String? {
        switch self {
        case .connectionFailed: return "Could not reach the other Mac"
        case .badFrame: return "Malformed clipboard transfer frame"
        case .frameTooLarge: return "Clipboard transfer frame exceeds the size cap"
        case .sealRejected: return "Clipboard transfer frame failed decryption"
        case .tokenRejected: return "Clipboard transfer token was not accepted"
        case .manifestMismatch: return "Clipboard transfer content did not match its offer"
        case .digestMismatch: return "Clipboard transfer failed integrity verification"
        case .limitExceeded: return "Clipboard content exceeds the transfer limit"
        case .timedOut: return "Clipboard transfer timed out"
        case .cancelled: return "Clipboard transfer was cancelled"
        case .fileUnreadable: return "Could not read one of the copied files"
        }
    }
}

enum ClipboardBulkFraming {
    /// Legacy chunk size used when talking to older peers that cap frames at 320 KiB.
    static let legacyChunkSize = 256 * 1024

    /// Plaintext bytes per chunk frame (before the sequence prefix): 1 MiB for 10 GbE.
    static let chunkSize = 1024 * 1024

    /// Hard cap on an incoming frame length: 1 MiB chunk + sequence prefix + type
    /// tag + seal overhead (flag, 12-byte nonce, 16-byte tag), with 256 KiB margin
    /// for JSON frames carrying up to a 512-entry file/folder manifest.
    static let maxFrameLength = chunkSize + 256 * 1024

    /// Seal a frame body. Keyed sessions must encrypt; keyless sessions wrap
    /// plaintext.
    static func seal(_ plaintext: Data, key: SymmetricKey?) -> Data? {
        if let key {
            return SessionCrypto.encrypt(plaintext, using: key)
        }
        return SessionCrypto.wrapPlaintext(plaintext)
    }

    /// Open a sealed frame body. On a keyed session a plaintext-flagged frame
    /// is rejected outright (downgrade defense, mirroring UDPTransport); on a
    /// keyless session an encrypted frame is unreadable and equally rejected.
    static func unseal(_ sealed: Data, key: SymmetricKey?) -> Data? {
        if let key {
            guard sealed.first == SessionCrypto.encryptedFlag else { return nil }
            return SessionCrypto.decrypt(sealed, using: key)
        }
        guard sealed.first == SessionCrypto.plaintextFlag else { return nil }
        return SessionCrypto.unwrapPlaintext(sealed)
    }

    /// Seal an already-assembled `[type][body]` plaintext buffer directly into
    /// a length-prefixed wire frame with a single output allocation.
    static func sealPrefixedFrame(_ plaintext: Data, key: SymmetricKey?) -> Data? {
        guard plaintext.count <= maxFrameLength - 29 else { return nil }
        if let key {
            guard let box = try? AES.GCM.seal(plaintext, using: key) else { return nil }
            let sealedCount = 1 + 12 + box.ciphertext.count + box.tag.count
            var frame = Data(capacity: 4 + sealedCount)
            var length = UInt32(sealedCount).bigEndian
            withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
            frame.append(SessionCrypto.encryptedFlag)
            box.nonce.withUnsafeBytes { frame.append(contentsOf: $0) }
            frame.append(box.ciphertext)
            frame.append(box.tag)
            return frame
        }
        let sealedCount = 1 + plaintext.count
        var frame = Data(capacity: 4 + sealedCount)
        var length = UInt32(sealedCount).bigEndian
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(SessionCrypto.plaintextFlag)
        frame.append(plaintext)
        return frame
    }

    /// Build one length-prefixed wire frame: type tag + body, sealed.
    static func encodeFrame(type: ClipboardBulkFrameType, body: Data, key: SymmetricKey?) -> Data? {
        guard body.count <= maxFrameLength - 30 else { return nil }
        var plaintext = Data(capacity: 1 + body.count)
        plaintext.append(type.rawValue)
        plaintext.append(body)
        return sealPrefixedFrame(plaintext, key: key)
    }

    /// Build one length-prefixed chunk frame directly from a content slice,
    /// avoiding intermediate chunk-body and sealed-buffer copies.
    static func encodeChunkFrame(sequence: UInt32, content: Data, key: SymmetricKey?) -> Data? {
        guard content.count <= chunkSize else { return nil }
        var plaintext = Data(capacity: 5 + content.count)
        plaintext.append(ClipboardBulkFrameType.chunk.rawValue)
        var seq = sequence.bigEndian
        withUnsafeBytes(of: &seq) { plaintext.append(contentsOf: $0) }
        plaintext.append(content)
        return sealPrefixedFrame(plaintext, key: key)
    }

    /// Parse an unsealed frame into its type tag and body.
    static func decodeFrame(_ plaintext: Data) -> (type: ClipboardBulkFrameType, body: Data)? {
        guard let first = plaintext.first, let type = ClipboardBulkFrameType(rawValue: first) else { return nil }
        return (type, plaintext.dropFirst())
    }

    /// Chunk body: 4-byte big-endian sequence number + content slice.
    static func encodeChunkBody(sequence: UInt32, content: Data) -> Data {
        var body = Data(capacity: 4 + content.count)
        var seq = sequence.bigEndian
        withUnsafeBytes(of: &seq) { body.append(contentsOf: $0) }
        body.append(content)
        return body
    }

    static func decodeChunkBody(_ body: Data) -> (sequence: UInt32, content: Data)? {
        guard body.count > 4, body.count <= chunkSize + 4 else { return nil }
        // The body is a slice starting one byte into the decrypted frame (the
        // type tag), so it is never 4-byte aligned; a plain load(as:) traps.
        let seq = body.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.bigEndian
        return (seq, body.dropFirst(4))
    }

    /// Sanitize a file name received from the network: last path component
    /// only, no traversal, no hidden files. Deliberately avoids
    /// `URL(fileURLWithPath:)`, which resolves ".." and "" against the current
    /// working directory and would return its name instead of rejecting.
    static func sanitizeFileName(_ raw: String) -> String? {
        guard !raw.utf8.contains(0), !raw.contains("\\"),
              let last = raw.split(separator: "/").last else { return nil }
        let name = String(last)
        if name.isEmpty || name == "." || name == ".." { return nil }
        if name.hasPrefix(".") || name.utf8.count > 255 { return nil }
        return name
    }

    /// A destination URL that does not collide with an existing file:
    /// "name.ext", then "name 2.ext", "name 3.ext", and so on.
    static func collisionFreeURL(for name: String, in directory: URL) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = directory.appendingPathComponent(name)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = directory.appendingPathComponent(numbered)
            counter += 1
        }
        return candidate
    }
}
