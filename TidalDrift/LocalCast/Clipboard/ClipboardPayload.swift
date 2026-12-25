import AppKit
import CryptoKit

/// Content kinds that sync across a LocalCast session.
enum ClipboardContentKind: String, Codable {
    case text
    case image
    case files
}

/// Wire payload for `PacketType.clipboardUpdate`, sent by either side when its
/// pasteboard changes. Inline content and the bulk offer are mutually
/// exclusive: small text and images travel in the packet itself; files and
/// large payloads set `bulk` and move over the TCP channel.
struct ClipboardUpdatePayload: Codable {
    let updateId: UUID
    let kind: ClipboardContentKind
    let text: String?
    let rtf: Data?
    var html: Data? = nil
    let png: Data?
    let bulk: ClipboardBulkOffer?
    /// SHA-256 of the canonical content, so the receiver can skip an apply
    /// that would recreate what its pasteboard already holds.
    let digest: Data
    /// Explicit drop: download files immediately instead of waiting for Paste.
    /// Optional for compatibility with older peers.
    var eagerFiles: Bool? = nil
    /// Explicit paste is performed only after these representations are ready.
    var pasteModifiers: UInt64? = nil
    /// A file drop's location in the streamed image, with a top-left origin.
    var dropPoint: ClipboardDropPoint? = nil
    /// Ordering is scoped to this sender's engine lifetime. Older peers omit
    /// both fields; retries retain the original revision and update ID.
    var senderID: UUID? = nil
    var revision: UInt64? = nil

    var isAction: Bool { pasteModifiers != nil || dropPoint != nil }
}

struct ClipboardDropPoint: Codable, Equatable {
    let x: Double
    let y: Double

    var isValid: Bool { x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y) }
}

struct ClipboardActionResult: Codable {
    let updateId: UUID
    let success: Bool
    let message: String
}

/// Announces content too large for the inline path. The receiver fetches it
/// over TCP by presenting the token.
struct ClipboardBulkOffer: Codable {
    let token: Data
    let totalBytes: Int64
    let files: [ClipboardFileStub]?
    /// Present when the full file/folder manifest travels over TCP rather than
    /// inline in the UDP offer (e.g. folders or >64 entries).
    var manifestDigest: Data?
    var entryCount: Int?
}

struct ClipboardFileStub: Codable, Equatable, Sendable {
    let name: String
    let size: Int64
    var relativePath: String?
    var isDirectory: Bool?
}

/// An immutable capture of the local pasteboard, taken on the main thread.
struct ClipboardSnapshot {
    let kind: ClipboardContentKind
    let text: String?
    let rtf: Data?
    var html: Data?
    let png: Data?
    let fileURLs: [URL]
    var dropEntries: [ClipboardDropEntry]?
    let digest: Data

    /// Total bytes the bulk channel would move for this snapshot.
    var totalContentBytes: Int64 {
        switch kind {
        case .files:
            if let dropEntries {
                return dropEntries.reduce(Int64(0)) { $0 + $1.stub.size }
            }
            return fileURLs.reduce(Int64(0)) { $0 + (fileSize($1) ?? 0) }
        case .image:
            return Int64(png?.count ?? 0)
        case .text:
            return Int64((text?.utf8.count ?? 0) + (rtf?.count ?? 0) + (html?.count ?? 0))
        }
    }

    var fileStubs: [ClipboardFileStub] {
        if let dropEntries {
            return dropEntries.map(\.stub)
        }
        return fileURLs.map { ClipboardFileStub(name: $0.lastPathComponent, size: fileSize($0) ?? 0) }
    }

    var regularFileURLs: [URL] {
        if let dropEntries {
            return dropEntries.filter { $0.stub.isDirectory != true }.map(\.url)
        }
        return fileURLs
    }

    private func fileSize(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    }
}

/// Operations the sync engine needs from its local clipboard. A private
/// NSPasteboard still requires a running system pasteboard service.
protocol ClipboardBoard: AnyObject {
    var types: [NSPasteboard.PasteboardType]? { get }
    var changeCount: Int { get }
    var clipboardFileURLs: [URL] { get }
    func string(forType type: NSPasteboard.PasteboardType) -> String?
    func data(forType type: NSPasteboard.PasteboardType) -> Data?
    @discardableResult func clearContents() -> Int
    @discardableResult func setData(_ data: Data?, forType type: NSPasteboard.PasteboardType) -> Bool
    @discardableResult func setString(_ string: String, forType type: NSPasteboard.PasteboardType) -> Bool
    @discardableResult func writeObjects(_ objects: [NSPasteboardWriting]) -> Bool
}

extension NSPasteboard: ClipboardBoard {
    var clipboardFileURLs: [URL] {
        readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
}

/// Pasteboard capture and apply. All entry points must run on the main thread;
/// NSPasteboard is not safe from arbitrary queues.
enum ClipboardPasteboard {
    /// Password managers mark copies with these types (nspasteboard.org
    /// conventions) so clipboard utilities leave them alone. Transient covers
    /// auto-generated ephemera as well.
    private static let excludedTypes: [NSPasteboard.PasteboardType] = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
    ]

    /// Capture the pasteboard's current content, or nil when it is empty,
    /// marked confidential, or holds nothing we sync. Priority is files, then
    /// image, then text: Finder puts both file URLs and a name string on the
    /// pasteboard, and the files must win.
    static func capture(from pasteboard: ClipboardBoard) -> ClipboardSnapshot? {
        let types = pasteboard.types ?? []
        guard !types.contains(where: excludedTypes.contains) else { return nil }

        let urls = pasteboard.clipboardFileURLs
        if !urls.isEmpty {
            // Treat a file selection as a unit. Sending only its regular files,
            // or falling through to Finder's filename text for a folder, makes
            // an explicit Paste silently insert the wrong content.
            guard urls.allSatisfy({ url in
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
                return values.isRegularFile == true && values.isSymbolicLink != true
            }) else { return nil }
            return ClipboardSnapshot(
                kind: .files, text: nil, rtf: nil, png: nil,
                fileURLs: urls, digest: filesDigest(urls)
            )
        }

        if let png = pasteboard.data(forType: .png) ?? pngFromTIFF(pasteboard.data(forType: .tiff)) {
            return ClipboardSnapshot(
                kind: .image, text: nil, rtf: nil, png: png,
                fileURLs: [], digest: digest(kind: .image, chunks: [png])
            )
        }

        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            let rtf = pasteboard.data(forType: .rtf)
            let html = pasteboard.data(forType: .html)
            return ClipboardSnapshot(
                kind: .text, text: text, rtf: rtf, html: html, png: nil,
                fileURLs: [], digest: textDigest(text: text, rtf: rtf, html: html)
            )
        }

        return nil
    }

    /// Capture a targeted LocalCast file/folder drop (with `dropPoint != nil`).
    /// Falls back to standard capture for text/image drops; for file URLs,
    /// optionally scans non-symlink directories up to LAN limits.
    static func captureTargetedDrop(from source: ClipboardBoard, allowDirectories: Bool) -> ClipboardSnapshot? {
        let types = source.types ?? []
        guard !types.contains(where: excludedTypes.contains) else { return nil }

        let urls = source.clipboardFileURLs
        guard !urls.isEmpty else {
            return capture(from: source)
        }

        let hasDirectory = urls.contains { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).map {
                $0.isDirectory == true && $0.isSymbolicLink != true
            } == true
        }
        if !hasDirectory {
            return capture(from: source)
        }
        guard allowDirectories, let entries = ClipboardDropScanner.scan(urls, allowDirectories: true) else {
            return nil
        }
        let manifestDigest = ClipboardBulkManifest.filesDigest(entries.map(\.stub))
        return ClipboardSnapshot(
            kind: .files,
            text: nil,
            rtf: nil,
            png: nil,
            fileURLs: urls,
            dropEntries: entries,
            digest: manifestDigest
        )
    }

    /// Write remote text or image content to the pasteboard. Returns the
    /// change count from `clearContents()`, which the caller records for echo
    /// suppression; a read-back after the writes would race a concurrent user
    /// copy and could swallow it.
    @discardableResult
    static func applyInline(kind: ClipboardContentKind, text: String?, rtf: Data?, html: Data? = nil, png: Data?, to pasteboard: ClipboardBoard) -> Int {
        // Validate before clearing so a malformed remote update cannot erase
        // a valid local clipboard. Image metadata inspection does not decode pixels.
        guard isValidInline(kind: kind, text: text, rtf: rtf, html: html, png: png) else {
            return pasteboard.changeCount
        }
        let changeCount = pasteboard.clearContents()
        switch kind {
        case .text:
            if let text { pasteboard.setString(text, forType: .string) }
            if let rtf { pasteboard.setData(rtf, forType: .rtf) }
            if let html { pasteboard.setData(html, forType: .html) }
        case .image:
            // The PNG came off the wire. Check its declared dimensions from
            // the header before anything decodes it: a few hundred bytes can
            // declare a 65535x65535 canvas, and the TIFF conversion below
            // would try to allocate the whole thing.
            if let png, let pixels = pngPixelCount(png), pixels <= maxImagePixels {
                pasteboard.setData(png, forType: .png)
                // Older apps read only TIFF; write both representations.
                if let tiff = NSImage(data: png)?.tiffRepresentation {
                    pasteboard.setData(tiff, forType: .tiff)
                }
            }
        case .files:
            break
        }
        return changeCount
    }

    /// Put file promise providers on the pasteboard. Returns the change count
    /// from `clearContents()`.
    @discardableResult
    static func applyPromises(_ providers: [NSFilePromiseProvider], to pasteboard: ClipboardBoard) -> Int {
        let changeCount = pasteboard.clearContents()
        pasteboard.writeObjects(providers)
        return changeCount
    }

    /// Validate the mutually exclusive inline representations before applying them.
    static func isValidInline(kind: ClipboardContentKind, text: String?, rtf: Data?, html: Data? = nil, png: Data?) -> Bool {
        switch kind {
        case .text:
            return text != nil && png == nil
        case .image:
            guard text == nil, rtf == nil, html == nil, let png,
                  let pixels = pngPixelCount(png) else { return false }
            return pixels <= maxImagePixels
        case .files:
            return false
        }
    }

    /// Preserve the legacy text/RTF digest when HTML is absent for older peers.
    static func textDigest(text: String, rtf: Data?, html: Data?) -> Data {
        digest(kind: .text, chunks: [Data(text.utf8), rtf ?? Data(), html ?? Data()])
    }

    /// Digest for text and image content: kind tag plus content bytes.
    static func digest(kind: ClipboardContentKind, chunks: [Data]) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(kind.rawValue.utf8))
        for chunk in chunks { hasher.update(data: chunk) }
        return Data(hasher.finalize())
    }

    /// Digest for file content, over sorted name:size pairs. Content bytes are
    /// deliberately excluded: hashing a 100 MB copy on every poll tick is not
    /// acceptable, and echo suppression for files leans on the change count.
    static func filesDigest(_ urls: [URL]) -> Data {
        let entries = urls
            .map { url -> String in
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                return "\(url.lastPathComponent):\(size)"
            }
            .sorted()
            .joined(separator: "|")
        return digest(kind: .files, chunks: [Data(entries.utf8)])
    }

    /// Largest image accepted from a peer, in pixels (8192 x 8192).
    static let maxImagePixels = 64 * 1024 * 1024

    /// Pixel count declared by the image header, read via ImageIO metadata
    /// without decoding the bitmap. Nil if the data is not a parseable image.
    static func pngPixelCount(_ data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return overflow ? Int.max : pixels
    }

    private static func pngFromTIFF(_ tiff: Data?) -> Data? {
        guard let tiff, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}
