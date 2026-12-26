import Foundation

enum RFBError: LocalizedError, Equatable {
    case invalidServerBanner
    case unsupportedVersion(String)
    case serverRejected(String)
    case usernameRequiredForARD
    case passwordRequiredForVNC
    case unsupportedSecurityTypes([UInt8])
    case authenticationFailed(String?)
    case protocolViolation(String)
    case unsupportedEncoding(Int32)
    case decompressionFailed(String)
    case invalidDimensions(Int, Int)

    var errorDescription: String? {
        switch self {
        case .invalidServerBanner:
            return "The host did not respond with a valid Screen Sharing (RFB) banner."
        case .unsupportedVersion(let ver):
            return "Unsupported RFB protocol version: \(ver)."
        case .serverRejected(let reason):
            return reason.isEmpty ? "The Screen Sharing host rejected the connection." : reason
        case .usernameRequiredForARD:
            return "This Mac requires a macOS username and password for Screen Sharing."
        case .passwordRequiredForVNC:
            return "This host requires a VNC password for Screen Sharing."
        case .unsupportedSecurityTypes(let types):
            let list = types.map(String.init).joined(separator: ", ")
            return "Host offered unsupported Screen Sharing security types (\(list))."
        case .authenticationFailed(let reason):
            if let reason, !reason.isEmpty {
                return "Authentication failed: \(reason)"
            }
            return "Screen Sharing authentication failed. Check your username and password."
        case .protocolViolation(let detail):
            return "Screen Sharing protocol error: \(detail)"
        case .unsupportedEncoding(let code):
            return "Host sent unsupported RFB encoding \(code)."
        case .decompressionFailed(let detail):
            return "Failed to decompress Screen Sharing frame: \(detail)"
        case .invalidDimensions(let w, let h):
            return "Invalid remote display dimensions (\(w)×\(h))."
        }
    }
}

enum RFBVersion: Equatable {
    case v3_3
    case v3_7
    case v3_8

    var clientBanner: Data {
        switch self {
        case .v3_3: return Data("RFB 003.003\n".utf8)
        case .v3_7: return Data("RFB 003.007\n".utf8)
        case .v3_8: return Data("RFB 003.008\n".utf8)
        }
    }

    var sendsSecurityResultForNone: Bool {
        self == .v3_8
    }

    var sendsReasonOnFailure: Bool {
        self == .v3_8
    }

    /// Parses a 12-byte RFB server version banner (e.g. `RFB 003.008\n` or macOS `RFB 003.889\n`).
    static func parseServerBanner(_ data: Data) throws -> RFBVersion {
        guard data.count == 12,
              let banner = String(data: data, encoding: .ascii),
              banner.hasPrefix("RFB "),
              banner.hasSuffix("\n") else {
            throw RFBError.invalidServerBanner
        }
        let versionPart = banner.dropFirst(4).dropLast(1)
        let components = versionPart.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 2,
              components[0].count == 3,
              components[1].count == 3,
              let major = Int(components[0]),
              let minor = Int(components[1]) else {
            throw RFBError.invalidServerBanner
        }
        guard major == 3 else {
            throw RFBError.unsupportedVersion(String(versionPart))
        }
        if minor >= 8 { return .v3_8 }
        if minor == 7 { return .v3_7 }
        return .v3_3
    }
}

enum RFBSecurityType: UInt8, Equatable {
    case invalid = 0
    case none = 1
    case vncAuth = 2
    case appleRemoteDesktop = 30
}

enum RFBSecuritySelection {
    /// Chooses the best supported security type from the server's offered list given user credentials.
    static func choose(
        offered: [UInt8],
        username: String,
        password: String
    ) -> Result<RFBSecurityType, RFBError> {
        let hasUser = !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasPass = !password.isEmpty
        let offersARD = offered.contains(RFBSecurityType.appleRemoteDesktop.rawValue)
        let offersVNC = offered.contains(RFBSecurityType.vncAuth.rawValue)
        let offersNone = offered.contains(RFBSecurityType.none.rawValue)

        // When user provided a username and server offers macOS ARD DH (30), prefer ARD.
        if hasUser && offersARD {
            return .success(.appleRemoteDesktop)
        }
        // When password-only was provided and server offers classic VncAuth (2), prefer VncAuth.
        if !hasUser && hasPass && offersVNC {
            return .success(.vncAuth)
        }
        // If server only offers VncAuth (e.g. TigerVNC on Linux/Pi) and user filled both fields, use password.
        if offersVNC && hasPass {
            return .success(.vncAuth)
        }
        // If server offers None (1) and no auth is needed (or user left credentials blank).
        if offersNone {
            return .success(.none)
        }
        // If server offers ARD (30) but username was omitted, explain clearly.
        if offersARD {
            return .failure(.usernameRequiredForARD)
        }
        // If server offers VncAuth (2) but password was omitted.
        if offersVNC {
            return .failure(.passwordRequiredForVNC)
        }
        return .failure(.unsupportedSecurityTypes(offered))
    }
}

enum RFBEncoding: Int32, Equatable {
    case raw = 0
    case copyRect = 1
    case zlib = 6
    case zrle = 16
    case desktopSize = -223
}

struct RFBPixelFormat: Equatable {
    let bitsPerPixel: UInt8
    let depth: UInt8
    let bigEndian: Bool
    let trueColour: Bool
    let redMax: UInt16
    let greenMax: UInt16
    let blueMax: UInt16
    let redShift: UInt8
    let greenShift: UInt8
    let blueShift: UInt8

    /// Preferred 32-bit little-endian BGRX pixel format matching CoreGraphics `byteOrder32Little | noneSkipFirst`.
    static let bgra32LittleEndian = RFBPixelFormat(
        bitsPerPixel: 32,
        depth: 24,
        bigEndian: false,
        trueColour: true,
        redMax: 255,
        greenMax: 255,
        blueMax: 255,
        redShift: 16,
        greenShift: 8,
        blueShift: 0
    )

    var bytesPerPixel: Int {
        max(1, Int(bitsPerPixel) / 8)
    }

    var isCanonicalBGRA32: Bool {
        bitsPerPixel == 32 &&
        !bigEndian &&
        trueColour &&
        redMax == 255 && greenMax == 255 && blueMax == 255 &&
        redShift == 16 && greenShift == 8 && blueShift == 0
    }

    /// RFC 6143 §7.7.6 CPIXEL compact size for ZRLE encoding.
    var cPixelLayout: (bytes: Int, usesHighThreeBytes: Bool) {
        guard trueColour, bitsPerPixel == 32, depth <= 24 else {
            return (bytesPerPixel, false)
        }
        let rgbMask: UInt32 =
            (UInt32(redMax) << UInt32(redShift)) |
            (UInt32(greenMax) << UInt32(greenShift)) |
            (UInt32(blueMax) << UInt32(blueShift))
        if (rgbMask & 0xFF00_0000) == 0 {
            return (3, false)
        }
        if (rgbMask & 0x0000_00FF) == 0 {
            return (3, true)
        }
        return (4, false)
    }

    var bytesPerCPixel: Int { cPixelLayout.bytes }

    init(
        bitsPerPixel: UInt8,
        depth: UInt8,
        bigEndian: Bool,
        trueColour: Bool,
        redMax: UInt16,
        greenMax: UInt16,
        blueMax: UInt16,
        redShift: UInt8,
        greenShift: UInt8,
        blueShift: UInt8
    ) {
        self.bitsPerPixel = bitsPerPixel
        self.depth = depth
        self.bigEndian = bigEndian
        self.trueColour = trueColour
        self.redMax = redMax
        self.greenMax = greenMax
        self.blueMax = blueMax
        self.redShift = redShift
        self.greenShift = greenShift
        self.blueShift = blueShift
    }

    init?(wireData data: Data) {
        guard data.count == 16 else { return nil }
        let base = data.startIndex
        let bpp = data[base]
        guard bpp == 8 || bpp == 16 || bpp == 32 else { return nil }
        self.bitsPerPixel = bpp
        self.depth = data[base + 1]
        self.bigEndian = data[base + 2] != 0
        self.trueColour = data[base + 3] != 0
        self.redMax = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
        self.greenMax = (UInt16(data[base + 6]) << 8) | UInt16(data[base + 7])
        self.blueMax = (UInt16(data[base + 8]) << 8) | UInt16(data[base + 9])
        self.redShift = data[base + 10]
        self.greenShift = data[base + 11]
        self.blueShift = data[base + 12]
    }

    var wireData: Data {
        var d = Data(capacity: 16)
        d.append(bitsPerPixel)
        d.append(depth)
        d.append(bigEndian ? 1 : 0)
        d.append(trueColour ? 1 : 0)
        d.append(UInt8(redMax >> 8))
        d.append(UInt8(redMax & 0xFF))
        d.append(UInt8(greenMax >> 8))
        d.append(UInt8(greenMax & 0xFF))
        d.append(UInt8(blueMax >> 8))
        d.append(UInt8(blueMax & 0xFF))
        d.append(redShift)
        d.append(greenShift)
        d.append(blueShift)
        d.append(contentsOf: [0, 0, 0])
        return d
    }

    @inline(__always)
    func unpackToBGRA(_ value: UInt32) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
        let rRaw = (value >> UInt32(redShift)) & UInt32(redMax)
        let gRaw = (value >> UInt32(greenShift)) & UInt32(greenMax)
        let bRaw = (value >> UInt32(blueShift)) & UInt32(blueMax)
        let r = redMax == 255 ? UInt8(rRaw) : (redMax > 0 ? UInt8((rRaw * 255) / UInt32(redMax)) : 0)
        let g = greenMax == 255 ? UInt8(gRaw) : (greenMax > 0 ? UInt8((gRaw * 255) / UInt32(greenMax)) : 0)
        let b = blueMax == 255 ? UInt8(bRaw) : (blueMax > 0 ? UInt8((bRaw * 255) / UInt32(blueMax)) : 0)
        return (b, g, r, 0xFF)
    }

    @inline(__always)
    func decodePixelToBGRA(_ bytes: UnsafeRawBufferPointer, offset: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
        let val: UInt32
        switch bitsPerPixel {
        case 32:
            if bigEndian {
                val = (UInt32(bytes[offset]) << 24) |
                      (UInt32(bytes[offset + 1]) << 16) |
                      (UInt32(bytes[offset + 2]) << 8) |
                      UInt32(bytes[offset + 3])
            } else {
                val = UInt32(bytes[offset]) |
                      (UInt32(bytes[offset + 1]) << 8) |
                      (UInt32(bytes[offset + 2]) << 16) |
                      (UInt32(bytes[offset + 3]) << 24)
            }
        case 16:
            if bigEndian {
                val = (UInt32(bytes[offset]) << 8) | UInt32(bytes[offset + 1])
            } else {
                val = UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
            }
        default:
            val = UInt32(bytes[offset])
        }
        return unpackToBGRA(val)
    }

    @inline(__always)
    func decodeCPixelToBGRA(_ bytes: UnsafeRawBufferPointer, offset: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
        let layout = cPixelLayout
        if layout.bytes == 3 {
            let b0 = UInt32(bytes[offset])
            let b1 = UInt32(bytes[offset + 1])
            let b2 = UInt32(bytes[offset + 2])
            let val: UInt32
            if bigEndian {
                if layout.usesHighThreeBytes {
                    val = (b0 << 24) | (b1 << 16) | (b2 << 8)
                } else {
                    val = (b0 << 16) | (b1 << 8) | b2
                }
            } else {
                if layout.usesHighThreeBytes {
                    val = (b0 << 8) | (b1 << 16) | (b2 << 24)
                } else {
                    val = b0 | (b1 << 8) | (b2 << 16)
                }
            }
            return unpackToBGRA(val)
        }
        return decodePixelToBGRA(bytes, offset: offset)
    }
}

struct RFBServerInit: Equatable {
    let width: UInt16
    let height: UInt16
    let pixelFormat: RFBPixelFormat
    let desktopName: String
}

struct RFBRectHeader: Equatable {
    let x: UInt16
    let y: UInt16
    let width: UInt16
    let height: UInt16
    let encoding: Int32

    static func parse(_ data: Data) -> RFBRectHeader? {
        guard data.count == 12 else { return nil }
        let base = data.startIndex
        let x = (UInt16(data[base]) << 8) | UInt16(data[base + 1])
        let y = (UInt16(data[base + 2]) << 8) | UInt16(data[base + 3])
        let w = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
        let h = (UInt16(data[base + 6]) << 8) | UInt16(data[base + 7])
        let encU32 = (UInt32(data[base + 8]) << 24) |
                     (UInt32(data[base + 9]) << 16) |
                     (UInt32(data[base + 10]) << 8) |
                     UInt32(data[base + 11])
        return RFBRectHeader(x: x, y: y, width: w, height: h, encoding: Int32(bitPattern: encU32))
    }
}

enum RFBWire {
    static func readUInt16BE(_ data: Data, at offset: Int = 0) -> UInt16 {
        let base = data.startIndex + offset
        return (UInt16(data[base]) << 8) | UInt16(data[base + 1])
    }

    static func readUInt32BE(_ data: Data, at offset: Int = 0) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24) |
               (UInt32(data[base + 1]) << 16) |
               (UInt32(data[base + 2]) << 8) |
               UInt32(data[base + 3])
    }

    static func clientInit(shared: Bool = true) -> Data {
        Data([shared ? 1 : 0])
    }

    static func setPixelFormat(_ format: RFBPixelFormat) -> Data {
        var d = Data([0, 0, 0, 0])
        d.append(format.wireData)
        return d
    }

    static func setEncodings(_ encodings: [RFBEncoding]) -> Data {
        var d = Data(capacity: 4 + encodings.count * 4)
        d.append(2) // message-type
        d.append(0) // padding
        let count = UInt16(encodings.count)
        d.append(UInt8(count >> 8))
        d.append(UInt8(count & 0xFF))
        for enc in encodings {
            let raw = UInt32(bitPattern: enc.rawValue)
            d.append(UInt8((raw >> 24) & 0xFF))
            d.append(UInt8((raw >> 16) & 0xFF))
            d.append(UInt8((raw >> 8) & 0xFF))
            d.append(UInt8(raw & 0xFF))
        }
        return d
    }

    static func framebufferUpdateRequest(
        incremental: Bool,
        x: UInt16,
        y: UInt16,
        width: UInt16,
        height: UInt16
    ) -> Data {
        var d = Data(capacity: 10)
        d.append(3)
        d.append(incremental ? 1 : 0)
        d.append(UInt8(x >> 8))
        d.append(UInt8(x & 0xFF))
        d.append(UInt8(y >> 8))
        d.append(UInt8(y & 0xFF))
        d.append(UInt8(width >> 8))
        d.append(UInt8(width & 0xFF))
        d.append(UInt8(height >> 8))
        d.append(UInt8(height & 0xFF))
        return d
    }

    static func keyEvent(down: Bool, keysym: UInt32) -> Data {
        var d = Data(capacity: 8)
        d.append(4)
        d.append(down ? 1 : 0)
        d.append(0)
        d.append(0)
        d.append(UInt8((keysym >> 24) & 0xFF))
        d.append(UInt8((keysym >> 16) & 0xFF))
        d.append(UInt8((keysym >> 8) & 0xFF))
        d.append(UInt8(keysym & 0xFF))
        return d
    }

    static func pointerEvent(buttonMask: UInt8, x: UInt16, y: UInt16) -> Data {
        var d = Data(capacity: 6)
        d.append(5)
        d.append(buttonMask)
        d.append(UInt8(x >> 8))
        d.append(UInt8(x & 0xFF))
        d.append(UInt8(y >> 8))
        d.append(UInt8(y & 0xFF))
        return d
    }
}
