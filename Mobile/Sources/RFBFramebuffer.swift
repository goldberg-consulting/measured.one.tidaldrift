import Foundation
import CoreGraphics
import CoreImage
import zlib

/// Persistent streaming zlib inflater for RFB Zlib (6) and ZRLE (16) encodings.
/// RFC 6143 requires keeping a single zlib stream open across rectangles for the connection lifetime.
final class RFBZlibInflater {
    private var stream = z_stream()
    private var initialized = false
    private static let maxOutputBytes = 64 * 1024 * 1024

    init() throws {
        let rc = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else {
            throw RFBError.decompressionFailed("inflateInit failed (\(rc))")
        }
        initialized = true
    }

    deinit {
        if initialized {
            inflateEnd(&stream)
        }
    }

    /// Decompresses one RFB Zlib/ZRLE chunk without resetting dictionary state.
    func inflate(chunk: Data, expectedLength: Int? = nil) throws -> Data {
        guard initialized else {
            throw RFBError.decompressionFailed("zlib stream not initialized")
        }
        if chunk.isEmpty { return Data() }

        let initialCapacity = max(expectedLength ?? (chunk.count * 4), 4096)
        var output = Data()
        output.reserveCapacity(min(initialCapacity, Self.maxOutputBytes))
        let scratchSize = 32_768
        var scratch = [UInt8](repeating: 0, count: scratchSize)

        try chunk.withUnsafeBytes { rawIn in
            guard let baseIn = rawIn.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: baseIn)
            stream.avail_in = uInt(chunk.count)

            while true {
                var produced = 0
                let rc: Int32 = scratch.withUnsafeMutableBytes { rawOut in
                    let baseOut = rawOut.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = baseOut
                    stream.avail_out = uInt(scratchSize)
                    let status = zlib.inflate(&stream, Z_SYNC_FLUSH)
                    produced = scratchSize - Int(stream.avail_out)
                    return status
                }

                if produced > 0 {
                    if output.count + produced > Self.maxOutputBytes {
                        throw RFBError.decompressionFailed("decompressed frame exceeded safety limit")
                    }
                    output.append(contentsOf: scratch[0..<produced])
                }

                if rc == Z_OK {
                    if stream.avail_in == 0 && produced < scratchSize {
                        break
                    }
                    continue
                } else if rc == Z_STREAM_END || rc == Z_BUF_ERROR {
                    break
                } else {
                    throw RFBError.decompressionFailed("zlib inflate error \(rc)")
                }
            }
        }

        if let expectedLength, output.count < expectedLength {
            throw RFBError.decompressionFailed("expected \(expectedLength) bytes, got \(output.count)")
        }
        return output
    }
}

/// Canonical 32-bit BGRA (`[B, G, R, 0xFF]`) remote framebuffer with decoders for
/// Raw (0), CopyRect (1), Zlib (6), ZRLE (16), and DesktopSize (-223).
final class RFBFramebuffer {
    static let maxDimension = 8192

    private(set) var width: Int = 0
    private(set) var height: Int = 0
    var pixelFormat: RFBPixelFormat
    private(set) var pixels: [UInt8] = []
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    init(width: Int, height: Int, pixelFormat: RFBPixelFormat = .bgra32LittleEndian) throws {
        self.pixelFormat = pixelFormat
        try resize(width: width, height: height)
    }

    func resize(width newWidth: Int, height newHeight: Int) throws {
        guard newWidth > 0, newHeight > 0,
              newWidth <= Self.maxDimension, newHeight <= Self.maxDimension else {
            throw RFBError.invalidDimensions(newWidth, newHeight)
        }
        self.width = newWidth
        self.height = newHeight
        self.pixels = [UInt8](repeating: 0, count: newWidth * newHeight * 4)
        // Initialize alpha channel to opaque 0xFF.
        for i in stride(from: 3, to: pixels.count, by: 4) {
            pixels[i] = 0xFF
        }
    }

    private func validateRect(_ rect: RFBRectHeader) throws -> (x: Int, y: Int, w: Int, h: Int) {
        let x = Int(rect.x)
        let y = Int(rect.y)
        let w = Int(rect.width)
        let h = Int(rect.height)
        guard x >= 0, y >= 0, x + w <= width, y + h <= height else {
            throw RFBError.protocolViolation("Rectangle (\(x),\(y),\(w)×\(h)) out of bounds (\(width)×\(height))")
        }
        return (x, y, w, h)
    }

    /// Blits a Raw (0) rectangle into the canonical BGRA framebuffer.
    func applyRaw(rect: RFBRectHeader, data: Data) throws {
        let (rx, ry, rw, rh) = try validateRect(rect)
        guard rw > 0, rh > 0 else { return }
        let bpp = pixelFormat.bytesPerPixel
        let expectedBytes = rw * rh * bpp
        guard data.count >= expectedBytes else {
            throw RFBError.protocolViolation("Raw rectangle truncated: need \(expectedBytes), got \(data.count)")
        }

        if pixelFormat.isCanonicalBGRA32 {
            data.withUnsafeBytes { srcRaw in
                let src = srcRaw.bindMemory(to: UInt8.self).baseAddress!
                pixels.withUnsafeMutableBytes { dstRaw in
                    let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress!
                    let rowBytes = rw * 4
                    for row in 0..<rh {
                        let dstOffset = ((ry + row) * width + rx) * 4
                        let srcOffset = row * rowBytes
                        memcpy(dst + dstOffset, src + srcOffset, rowBytes)
                        // Force opaque alpha byte on every pixel.
                        var aIdx = dstOffset + 3
                        let end = dstOffset + rowBytes
                        while aIdx < end {
                            dst[aIdx] = 0xFF
                            aIdx += 4
                        }
                    }
                }
            }
            return
        }

        data.withUnsafeBytes { srcRaw in
            var srcOffset = 0
            for row in 0..<rh {
                var dstOffset = ((ry + row) * width + rx) * 4
                for _ in 0..<rw {
                    let (b, g, r, a) = pixelFormat.decodePixelToBGRA(srcRaw, offset: srcOffset)
                    pixels[dstOffset] = b
                    pixels[dstOffset + 1] = g
                    pixels[dstOffset + 2] = r
                    pixels[dstOffset + 3] = a
                    srcOffset += bpp
                    dstOffset += 4
                }
            }
        }
    }

    /// Copies a rectangle within the framebuffer (CopyRect encoding = 1), safe for overlapping regions.
    func applyCopyRect(rect: RFBRectHeader, srcX: Int, srcY: Int) throws {
        let (dx, dy, rw, rh) = try validateRect(rect)
        guard rw > 0, rh > 0 else { return }
        guard srcX >= 0, srcY >= 0, srcX + rw <= width, srcY + rh <= height else {
            throw RFBError.protocolViolation("CopyRect source (\(srcX),\(srcY),\(rw)×\(rh)) out of bounds")
        }
        let rowBytes = rw * 4
        var snapshot = [UInt8](repeating: 0, count: rh * rowBytes)
        pixels.withUnsafeBytes { srcRaw in
            let src = srcRaw.bindMemory(to: UInt8.self).baseAddress!
            snapshot.withUnsafeMutableBytes { tmpRaw in
                let tmp = tmpRaw.bindMemory(to: UInt8.self).baseAddress!
                for row in 0..<rh {
                    let sOff = ((srcY + row) * width + srcX) * 4
                    memcpy(tmp + row * rowBytes, src + sOff, rowBytes)
                }
            }
        }
        snapshot.withUnsafeBytes { tmpRaw in
            let tmp = tmpRaw.bindMemory(to: UInt8.self).baseAddress!
            pixels.withUnsafeMutableBytes { dstRaw in
                let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress!
                for row in 0..<rh {
                    let dOff = ((dy + row) * width + dx) * 4
                    memcpy(dst + dOff, tmp + row * rowBytes, rowBytes)
                }
            }
        }
    }

    /// Decodes a Zlib (6) rectangle via the persistent connection inflater.
    func applyZlib(rect: RFBRectHeader, compressed: Data, inflater: RFBZlibInflater) throws {
        let (_, _, rw, rh) = try validateRect(rect)
        let expected = rw * rh * pixelFormat.bytesPerPixel
        let raw = try inflater.inflate(chunk: compressed, expectedLength: expected)
        try applyRaw(rect: rect, data: raw)
    }

    /// Decodes a ZRLE (16) rectangle (RFC 6143 §7.7.6) across 64×64 clipped tiles.
    func applyZRLE(rect: RFBRectHeader, compressed: Data, inflater: RFBZlibInflater) throws {
        let (rx, ry, rw, rh) = try validateRect(rect)
        guard rw > 0, rh > 0 else { return }
        let data = try inflater.inflate(chunk: compressed)
        let cpBytes = pixelFormat.bytesPerCPixel

        try data.withUnsafeBytes { raw in
            var cursor = 0
            let total = raw.count

            @inline(__always)
            func readByte() throws -> UInt8 {
                guard cursor < total else {
                    throw RFBError.protocolViolation("Unexpected end of ZRLE stream")
                }
                let b = raw[cursor]
                cursor += 1
                return b
            }

            @inline(__always)
            func readCPixel() throws -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
                guard cursor + cpBytes <= total else {
                    throw RFBError.protocolViolation("Unexpected end of ZRLE CPIXEL")
                }
                let px = pixelFormat.decodeCPixelToBGRA(raw, offset: cursor)
                cursor += cpBytes
                return px
            }

            @inline(__always)
            func readRunLength() throws -> Int {
                var run = 1
                while true {
                    let b = try readByte()
                    run += Int(b)
                    if b != 255 { break }
                }
                return run
            }

            @inline(__always)
            func writePixel(tileX: Int, tileY: Int, tileW: Int, index: Int, color: (b: UInt8, g: UInt8, r: UInt8, a: UInt8)) {
                let px = tileX + (index % tileW)
                let py = tileY + (index / tileW)
                let off = (py * width + px) * 4
                pixels[off] = color.b
                pixels[off + 1] = color.g
                pixels[off + 2] = color.r
                pixels[off + 3] = color.a
            }

            var ty = ry
            while ty < ry + rh {
                let tileH = min(64, ry + rh - ty)
                var tx = rx
                while tx < rx + rw {
                    let tileW = min(64, rx + rw - tx)
                    let tilePixels = tileW * tileH
                    let subencoding = try readByte()

                    switch subencoding {
                    case 0:
                        // Raw tile
                        for row in 0..<tileH {
                            var dstOff = ((ty + row) * width + tx) * 4
                            for _ in 0..<tileW {
                                let c = try readCPixel()
                                pixels[dstOff] = c.b
                                pixels[dstOff + 1] = c.g
                                pixels[dstOff + 2] = c.r
                                pixels[dstOff + 3] = c.a
                                dstOff += 4
                            }
                        }

                    case 1:
                        // Solid tile
                        let c = try readCPixel()
                        for row in 0..<tileH {
                            var dstOff = ((ty + row) * width + tx) * 4
                            for _ in 0..<tileW {
                                pixels[dstOff] = c.b
                                pixels[dstOff + 1] = c.g
                                pixels[dstOff + 2] = c.r
                                pixels[dstOff + 3] = c.a
                                dstOff += 4
                            }
                        }

                    case 2...16:
                        // Packed palette
                        let paletteSize = Int(subencoding)
                        var palette: [(b: UInt8, g: UInt8, r: UInt8, a: UInt8)] = []
                        palette.reserveCapacity(paletteSize)
                        for _ in 0..<paletteSize {
                            palette.append(try readCPixel())
                        }
                        let bitsPerIndex: Int
                        if paletteSize == 2 { bitsPerIndex = 1 }
                        else if paletteSize <= 4 { bitsPerIndex = 2 }
                        else { bitsPerIndex = 4 }
                        let mask = (1 << bitsPerIndex) - 1

                        for row in 0..<tileH {
                            var dstOff = ((ty + row) * width + tx) * 4
                            var currentByte: UInt8 = 0
                            var bitsRemaining = 0
                            for _ in 0..<tileW {
                                if bitsRemaining == 0 {
                                    currentByte = try readByte()
                                    bitsRemaining = 8
                                }
                                bitsRemaining -= bitsPerIndex
                                let idx = Int((currentByte >> bitsRemaining) & UInt8(mask))
                                guard idx < paletteSize else {
                                    throw RFBError.protocolViolation("ZRLE packed palette index out of range")
                                }
                                let c = palette[idx]
                                pixels[dstOff] = c.b
                                pixels[dstOff + 1] = c.g
                                pixels[dstOff + 2] = c.r
                                pixels[dstOff + 3] = c.a
                                dstOff += 4
                            }
                        }

                    case 128:
                        // Plain RLE
                        var written = 0
                        while written < tilePixels {
                            let c = try readCPixel()
                            let run = try readRunLength()
                            guard written + run <= tilePixels else {
                                throw RFBError.protocolViolation("ZRLE plain RLE overflow")
                            }
                            for _ in 0..<run {
                                writePixel(tileX: tx, tileY: ty, tileW: tileW, index: written, color: c)
                                written += 1
                            }
                        }

                    case 130...255:
                        // Palette RLE
                        let paletteSize = Int(subencoding - 128)
                        var palette: [(b: UInt8, g: UInt8, r: UInt8, a: UInt8)] = []
                        palette.reserveCapacity(paletteSize)
                        for _ in 0..<paletteSize {
                            palette.append(try readCPixel())
                        }
                        var written = 0
                        while written < tilePixels {
                            let entry = try readByte()
                            let idx = Int(entry & 0x7F)
                            guard idx < paletteSize else {
                                throw RFBError.protocolViolation("ZRLE palette RLE index out of range")
                            }
                            let run = (entry & 0x80) != 0 ? try readRunLength() : 1
                            guard written + run <= tilePixels else {
                                throw RFBError.protocolViolation("ZRLE palette RLE overflow")
                            }
                            let c = palette[idx]
                            for _ in 0..<run {
                                writePixel(tileX: tx, tileY: ty, tileW: tileW, index: written, color: c)
                                written += 1
                            }
                        }

                    default:
                        throw RFBError.protocolViolation("Invalid ZRLE tile subencoding \(subencoding)")
                    }

                    tx += 64
                }
                ty += 64
            }
        }
    }

    /// Creates an immutable `CGImage` snapshot of the current BGRA framebuffer (safe off the main thread).
    func makeCGImage() -> CGImage? {
        guard width > 0, height > 0, pixels.count == width * height * 4 else { return nil }
        let snapshot = Data(pixels)
        guard let provider = CGDataProvider(data: snapshot as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// Creates an immutable `CIImage` snapshot off the main thread for `MTKView` rendering.
    func makeCIImage() -> CIImage? {
        guard let cgImage = makeCGImage() else { return nil }
        return CIImage(cgImage: cgImage)
    }
}
