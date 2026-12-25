import AppKit
import Foundation

/// Wire representation for remote `NSCursor` shape synchronization.
/// Keeps pointer motion 100% local (0 ms latency) while matching host cursor
/// feedback (I-beam, resize arrows, hand, crosshair, custom app cursors).
///
/// Wire format (`LocalCastPacket.PacketType.cursorShape`):
/// - `0x00`: Cache hit `[0x00][cursorID: UInt32 BE]` (5 bytes)
/// - `0x01`: Definition `[0x01][cursorID: UInt32 BE][pixelW: UInt16 BE][pixelH: UInt16 BE]`
///           `[hotX100: Int16 BE][hotY100: Int16 BE][scaleX100: UInt16 BE][pngLen: UInt16 BE][png...]`
/// - `0x02`: Reset to default system arrow `[0x02]` (1 byte)
enum CursorShapeMessage: Equatable, Sendable {
    static let cacheHitKind: UInt8 = 0x00
    static let definitionKind: UInt8 = 0x01
    static let resetKind: UInt8 = 0x02
    static let definitionHeaderSize = 17
    static let maxPixelDimension = 256
    static let maxPNGBytes = 32_768

    struct Definition: Equatable, Sendable {
        let cursorID: UInt32
        let pixelWidth: Int
        let pixelHeight: Int
        let hotSpotX: Double
        let hotSpotY: Double
        let scale: Double
        let pngData: Data
    }

    case cacheHit(cursorID: UInt32)
    case definition(Definition)
    case reset

    func serialize() -> Data {
        switch self {
        case .cacheHit(let id):
            var data = Data(capacity: 5)
            data.append(Self.cacheHitKind)
            appendU32(&data, id)
            return data

        case .definition(let def):
            let w = UInt16(clamping: min(max(def.pixelWidth, 1), Self.maxPixelDimension))
            let h = UInt16(clamping: min(max(def.pixelHeight, 1), Self.maxPixelDimension))
            let hx = Int16(clamping: Int((def.hotSpotX * 100.0).rounded()))
            let hy = Int16(clamping: Int((def.hotSpotY * 100.0).rounded()))
            let scaleX100 = UInt16(clamping: Int((min(max(def.scale, 0.5), 4.0) * 100.0).rounded()))
            let pngLen = UInt16(clamping: min(def.pngData.count, Self.maxPNGBytes))
            var data = Data(capacity: Self.definitionHeaderSize + Int(pngLen))
            data.append(Self.definitionKind)
            appendU32(&data, def.cursorID)
            appendU16(&data, w)
            appendU16(&data, h)
            appendI16(&data, hx)
            appendI16(&data, hy)
            appendU16(&data, scaleX100)
            appendU16(&data, pngLen)
            data.append(def.pngData.prefix(Int(pngLen)))
            return data

        case .reset:
            return Data([Self.resetKind])
        }
    }

    static func deserialize(_ data: Data) -> CursorShapeMessage? {
        guard !data.isEmpty else { return nil }
        let base = data.startIndex
        switch data[base] {
        case cacheHitKind:
            guard data.count == 5 else { return nil }
            let id = readU32(data, offset: 1)
            return .cacheHit(cursorID: id)

        case resetKind:
            guard data.count == 1 else { return nil }
            return .reset

        case definitionKind:
            guard data.count >= definitionHeaderSize else { return nil }
            let id = readU32(data, offset: 1)
            let w = Int(readU16(data, offset: 5))
            let h = Int(readU16(data, offset: 7))
            let hx = Double(readI16(data, offset: 9)) / 100.0
            let hy = Double(readI16(data, offset: 11)) / 100.0
            let scaleX100 = Int(readU16(data, offset: 13))
            let pngLen = Int(readU16(data, offset: 15))
            guard (1...maxPixelDimension).contains(w),
                  (1...maxPixelDimension).contains(h),
                  (50...400).contains(scaleX100),
                  pngLen > 0, pngLen <= maxPNGBytes,
                  data.count == definitionHeaderSize + pngLen else { return nil }
            let scale = Double(scaleX100) / 100.0
            let pointW = Double(w) / scale
            let pointH = Double(h) / scale
            let clampedHotX = min(max(hx, 0), pointW)
            let clampedHotY = min(max(hy, 0), pointH)
            let png = Data(data[(base + definitionHeaderSize)..<(base + definitionHeaderSize + pngLen)])
            return .definition(Definition(
                cursorID: id,
                pixelWidth: w,
                pixelHeight: h,
                hotSpotX: clampedHotX,
                hotSpotY: clampedHotY,
                scale: scale,
                pngData: png
            ))

        default:
            return nil
        }
    }

    /// Deterministic 32-bit FNV-1a hash combining cursor pixels, hotspot, and scale.
    static func cursorHash(bytes: Data, hotSpotX: Double, hotSpotY: Double, scale: Double) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        func mix(_ byte: UInt8) {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        bytes.withUnsafeBytes { raw in
            for byte in raw { mix(byte) }
        }
        let hx = Int16(clamping: Int((hotSpotX * 100.0).rounded()))
        let hy = Int16(clamping: Int((hotSpotY * 100.0).rounded()))
        let sc = UInt16(clamping: Int((scale * 100.0).rounded()))
        withUnsafeBytes(of: hx.bigEndian) { for b in $0 { mix(b) } }
        withUnsafeBytes(of: hy.bigEndian) { for b in $0 { mix(b) } }
        withUnsafeBytes(of: sc.bigEndian) { for b in $0 { mix(b) } }
        return hash == 0 ? 1 : hash
    }

    private func appendU32(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(truncatingIfNeeded: v >> 24))
        data.append(UInt8(truncatingIfNeeded: v >> 16))
        data.append(UInt8(truncatingIfNeeded: v >> 8))
        data.append(UInt8(truncatingIfNeeded: v))
    }

    private func appendU16(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(truncatingIfNeeded: v >> 8))
        data.append(UInt8(truncatingIfNeeded: v))
    }

    private func appendI16(_ data: inout Data, _ v: Int16) {
        appendU16(&data, UInt16(bitPattern: v))
    }

    private static func readU32(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24) | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8) | UInt32(data[i + 3])
    }

    private static func readU16(_ data: Data, offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    private static func readI16(_ data: Data, offset: Int) -> Int16 {
        Int16(bitPattern: readU16(data, offset: offset))
    }
}

/// Bounded LRU cursor cache shared by host (tracking which IDs the viewer has
/// received) and viewer (resolving 5-byte cache-hit IDs into `NSCursor` objects).
struct CursorShapeCache<Value> {
    let capacity: Int
    private var values: [UInt32: Value] = [:]
    private var order: [UInt32] = [] // Oldest first, MRU last

    init(capacity: Int = 32) {
        self.capacity = max(1, capacity)
    }

    var count: Int { values.count }

    mutating func get(_ id: UInt32) -> Value? {
        guard let value = values[id] else { return nil }
        touch(id)
        return value
    }

    func contains(_ id: UInt32) -> Bool {
        values[id] != nil
    }

    mutating func put(_ id: UInt32, value: Value) {
        if values[id] != nil {
            values[id] = value
            touch(id)
            return
        }
        if order.count >= capacity {
            let evicted = order.removeFirst()
            values.removeValue(forKey: evicted)
        }
        values[id] = value
        order.append(id)
    }

    mutating func clear() {
        values.removeAll()
        order.removeAll()
    }

    private mutating func touch(_ id: UInt32) {
        if let idx = order.firstIndex(of: id) {
            order.remove(at: idx)
            order.append(id)
        }
    }
}

/// Polls `NSCursor.currentSystem` on the host while an authenticated viewer is
/// connected with `captureCursor == false`, emitting compact LRU-cached
/// `CursorShapeMessage` updates only when the cursor shape actually changes.
final class HostCursorMonitor {
    private let send: (CursorShapeMessage) -> Void
    private var timer: DispatchSourceTimer?
    private var sentCache = CursorShapeCache<Bool>(capacity: 32)
    private var lastCursorID: UInt32?
    private var isRunning = false

    init(send: @escaping (CursorShapeMessage) -> Void) {
        self.send = send
    }

    deinit {
        stop()
    }

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true
            self.sentCache.clear()
            self.lastCursorID = nil
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(5))
            timer.setEventHandler { [weak self] in
                self?.pollOnce()
            }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        let stopBlock = { [weak self] in
            guard let self else { return }
            self.isRunning = false
            self.timer?.cancel()
            self.timer = nil
            self.sentCache.clear()
            self.lastCursorID = nil
        }
        if Thread.isMainThread {
            stopBlock()
        } else {
            DispatchQueue.main.async(execute: stopBlock)
        }
    }

    func resetForNewViewer() {
        DispatchQueue.main.async { [weak self] in
            self?.sentCache.clear()
            self?.lastCursorID = nil
            self?.pollOnce()
        }
    }

    private func pollOnce() {
        guard isRunning, let cursor = NSCursor.currentSystem else { return }
        guard let snapshot = Self.snapshotCursor(cursor) else { return }
        guard snapshot.cursorID != lastCursorID else { return }
        lastCursorID = snapshot.cursorID

        if sentCache.get(snapshot.cursorID) != nil {
            send(.cacheHit(cursorID: snapshot.cursorID))
            return
        }
        guard let png = snapshot.makePNG(), png.count <= CursorShapeMessage.maxPNGBytes else { return }
        sentCache.put(snapshot.cursorID, value: true)
        send(.definition(CursorShapeMessage.Definition(
            cursorID: snapshot.cursorID,
            pixelWidth: snapshot.pixelWidth,
            pixelHeight: snapshot.pixelHeight,
            hotSpotX: snapshot.hotSpot.x,
            hotSpotY: snapshot.hotSpot.y,
            scale: snapshot.scale,
            pngData: png
        )))
    }

    private struct CursorSnapshot {
        let cursorID: UInt32
        let pixelWidth: Int
        let pixelHeight: Int
        let hotSpot: NSPoint
        let scale: Double
        let bitmapRep: NSBitmapImageRep

        func makePNG() -> Data? {
            bitmapRep.representation(using: .png, properties: [:])
        }
    }

    private static func snapshotCursor(_ cursor: NSCursor) -> CursorSnapshot? {
        let image = cursor.image
        let pointSize = image.size
        guard pointSize.width > 0, pointSize.height > 0 else { return nil }
        var rect = NSRect(origin: .zero, size: pointSize)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        let pixelWidth = min(cgImage.width, CursorShapeMessage.maxPixelDimension)
        let pixelHeight = min(cgImage.height, CursorShapeMessage.maxPixelDimension)
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        let scale = max(1.0, min(4.0, Double(pixelWidth) / Double(pointSize.width)))
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let bitmapData = rep.bitmapData else { return nil }
        let byteCount = rep.bytesPerRow * rep.pixelsHigh
        guard byteCount > 0, byteCount <= 256 * 256 * 4 else { return nil }
        let rawPixels = Data(bytesNoCopy: bitmapData, count: byteCount, deallocator: .none)
        let id = CursorShapeMessage.cursorHash(
            bytes: rawPixels,
            hotSpotX: cursor.hotSpot.x,
            hotSpotY: cursor.hotSpot.y,
            scale: scale
        )
        return CursorSnapshot(
            cursorID: id,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            hotSpot: cursor.hotSpot,
            scale: scale,
            bitmapRep: rep
        )
    }

    /// Reconstruct an `NSCursor` on the viewer side from a decoded definition.
    static func makeCursor(from definition: CursorShapeMessage.Definition) -> NSCursor? {
        guard let image = NSImage(data: definition.pngData) else { return nil }
        let pointSize = NSSize(
            width: Double(definition.pixelWidth) / definition.scale,
            height: Double(definition.pixelHeight) / definition.scale
        )
        guard pointSize.width > 0, pointSize.height > 0 else { return nil }
        image.size = pointSize
        let hotSpot = NSPoint(x: definition.hotSpotX, y: definition.hotSpotY)
        return NSCursor(image: image, hotSpot: hotSpot)
    }
}
