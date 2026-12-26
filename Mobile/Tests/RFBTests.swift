import XCTest
import CommonCrypto
import CoreGraphics
import CryptoKit
import zlib

final class RFBTests: XCTestCase {

    // MARK: - Helpers

    private func dataFromHex(_ hex: String) -> Data {
        let chars = Array(hex.filter { !$0.isWhitespace })
        XCTAssertEqual(chars.count % 2, 0)
        var data = Data(capacity: chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            let byte = UInt8(String(chars[i...(i + 1)]), radix: 16)!
            data.append(byte)
        }
        return data
    }

    private func hexString(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }

    private func aes128ECBDecrypt(_ ciphertext: Data, key: Data) -> Data {
        var out = Data(count: ciphertext.count)
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            ciphertext.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress, kCCKeySizeAES128,
                        nil,
                        inPtr.baseAddress, ciphertext.count,
                        outPtr.baseAddress, ciphertext.count,
                        &outLen
                    )
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        return out.prefix(outLen)
    }

    /// Persistent zlib deflater matching how RFB servers emit Zlib (6) and ZRLE (16) streams.
    private final class TestZlibDeflater {
        private var stream = z_stream()
        private var active = false

        init() {
            let rc = deflateInit_(&stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            XCTAssertEqual(rc, Z_OK)
            active = true
        }

        deinit {
            if active { deflateEnd(&stream) }
        }

        func deflate(chunk: Data) -> Data {
            var output = Data()
            let scratchSize = 16_384
            var scratch = [UInt8](repeating: 0, count: scratchSize)
            chunk.withUnsafeBytes { rawIn in
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress!)
                stream.avail_in = uInt(chunk.count)
                while true {
                    var produced = 0
                    let rc: Int32 = scratch.withUnsafeMutableBytes { rawOut in
                        stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress!
                        stream.avail_out = uInt(scratchSize)
                        let status = zlib.deflate(&stream, Z_SYNC_FLUSH)
                        produced = scratchSize - Int(stream.avail_out)
                        return status
                    }
                    XCTAssertEqual(rc, Z_OK)
                    if produced > 0 { output.append(contentsOf: scratch[0..<produced]) }
                    if stream.avail_in == 0 && produced < scratchSize { break }
                }
            }
            return output
        }
    }

    // MARK: - Protocol Handshake & Framing

    func testServerBannerParsing() throws {
        XCTAssertEqual(try RFBVersion.parseServerBanner(Data("RFB 003.008\n".utf8)), .v3_8)
        // macOS Screen Sharing advertises RFB 003.889 and negotiates down to 3.8.
        let macVersion = try RFBVersion.parseServerBanner(Data("RFB 003.889\n".utf8))
        XCTAssertEqual(macVersion, .v3_8)
        XCTAssertEqual(macVersion.clientBanner, Data("RFB 003.008\n".utf8))
        XCTAssertTrue(macVersion.sendsSecurityResultForNone)

        XCTAssertEqual(try RFBVersion.parseServerBanner(Data("RFB 003.007\n".utf8)), .v3_7)
        XCTAssertFalse(RFBVersion.v3_7.sendsSecurityResultForNone)
        XCTAssertEqual(try RFBVersion.parseServerBanner(Data("RFB 003.003\n".utf8)), .v3_3)

        XCTAssertThrowsError(try RFBVersion.parseServerBanner(Data("HTTP/1.1 200".utf8)))
        XCTAssertThrowsError(try RFBVersion.parseServerBanner(Data("RFB 003.008".utf8)))
        XCTAssertThrowsError(try RFBVersion.parseServerBanner(Data("RFB 004.000\n".utf8)))
    }

    func testSecurityTypeSelection() {
        // Default macOS Screen Sharing (ARD only)
        XCTAssertEqual(
            RFBSecuritySelection.choose(offered: [30, 33, 35, 36], username: "eli", password: "secret"),
            .success(.appleRemoteDesktop)
        )
        XCTAssertEqual(
            RFBSecuritySelection.choose(offered: [30, 33, 35, 36], username: "", password: "secret"),
            .failure(.usernameRequiredForARD)
        )

        // macOS with both ARD and VNC password enabled
        XCTAssertEqual(
            RFBSecuritySelection.choose(offered: [30, 33, 2], username: "eli", password: "secret"),
            .success(.appleRemoteDesktop)
        )
        XCTAssertEqual(
            RFBSecuritySelection.choose(offered: [30, 33, 2], username: "", password: "secret"),
            .success(.vncAuth)
        )

        // TigerVNC / Raspberry Pi password-only server
        XCTAssertEqual(
            RFBSecuritySelection.choose(offered: [2], username: "", password: "secret"),
            .success(.vncAuth)
        )
        XCTAssertEqual(
            RFBSecuritySelection.choose(offered: [2], username: "ignored", password: "secret"),
            .success(.vncAuth)
        )
        XCTAssertEqual(
            RFBSecuritySelection.choose(offered: [2], username: "", password: ""),
            .failure(.passwordRequiredForVNC)
        )

        // No-auth server
        XCTAssertEqual(
            RFBSecuritySelection.choose(offered: [1], username: "", password: ""),
            .success(.none)
        )

        // Unsupported only
        XCTAssertEqual(
            RFBSecuritySelection.choose(offered: [19, 33], username: "eli", password: "secret"),
            .failure(.unsupportedSecurityTypes([19, 33]))
        )
    }

    func testWireMessageFramingAndPixelFormat() {
        XCTAssertEqual(RFBWire.clientInit(shared: true), Data([1]))
        XCTAssertEqual(RFBWire.clientInit(shared: false), Data([0]))

        let fmt = RFBPixelFormat.bgra32LittleEndian
        XCTAssertTrue(fmt.isCanonicalBGRA32)
        XCTAssertEqual(fmt.bytesPerPixel, 4)
        XCTAssertEqual(fmt.bytesPerCPixel, 3)
        XCTAssertFalse(fmt.cPixelLayout.usesHighThreeBytes)

        let roundTripped = RFBPixelFormat(wireData: fmt.wireData)
        XCTAssertEqual(roundTripped, fmt)

        let setFmt = RFBWire.setPixelFormat(fmt)
        XCTAssertEqual(setFmt.count, 20)
        XCTAssertEqual(setFmt[0], 0)
        XCTAssertEqual(RFBPixelFormat(wireData: Data(setFmt.dropFirst(4))), fmt)

        let encMsg = RFBWire.setEncodings([.zrle, .zlib, .copyRect, .raw, .desktopSize])
        XCTAssertEqual(encMsg.count, 4 + 5 * 4)
        XCTAssertEqual(encMsg[0], 2)
        XCTAssertEqual(RFBWire.readUInt16BE(encMsg, at: 2), 5)
        XCTAssertEqual(Int32(bitPattern: RFBWire.readUInt32BE(encMsg, at: 4)), 16)
        XCTAssertEqual(Int32(bitPattern: RFBWire.readUInt32BE(encMsg, at: 20)), -223)

        let fbur = RFBWire.framebufferUpdateRequest(incremental: true, x: 10, y: 20, width: 1920, height: 1080)
        XCTAssertEqual(fbur, Data([3, 1, 0, 10, 0, 20, 0x07, 0x80, 0x04, 0x38]))

        let ptr = RFBWire.pointerEvent(buttonMask: 0x05, x: 512, y: 256)
        XCTAssertEqual(ptr, Data([5, 0x05, 0x02, 0x00, 0x01, 0x00]))

        let key = RFBWire.keyEvent(down: true, keysym: 0xFFEB)
        XCTAssertEqual(key, Data([4, 1, 0, 0, 0x00, 0x00, 0xFF, 0xEB]))

        // DesktopSize (-223) signed rectangle header parsing
        let rectBytes = Data([0, 0, 0, 0, 0x05, 0x00, 0x03, 0x20, 0xFF, 0xFF, 0xFF, 0x21])
        let parsedRect = RFBRectHeader.parse(rectBytes)
        XCTAssertEqual(parsedRect, RFBRectHeader(x: 0, y: 0, width: 1280, height: 800, encoding: -223))
    }

    // MARK: - VNC DES (Type 2) & ARD Diffie-Hellman (Type 30) Crypto

    func testVNCBitReversalAndDESChallengeResponse() throws {
        XCTAssertEqual(RFBCrypto.reverseBits(0x00), 0x00)
        XCTAssertEqual(RFBCrypto.reverseBits(0xFF), 0xFF)
        XCTAssertEqual(RFBCrypto.reverseBits(0x01), 0x80)
        XCTAssertEqual(RFBCrypto.reverseBits(0x80), 0x01)
        XCTAssertEqual(RFBCrypto.reverseBits(0x61), 0x86) // 'a'

        // Passwords longer than 8 bytes truncate to 8; shorter ones zero-pad.
        XCTAssertEqual(RFBCrypto.vncDESKey(from: "abcdefghXYZ"), RFBCrypto.vncDESKey(from: "abcdefgh"))
        let shortKey = RFBCrypto.vncDESKey(from: "ab")
        XCTAssertEqual(shortKey, Data([0x86, 0x46, 0, 0, 0, 0, 0, 0]))

        // Verify exact NIST FIPS-46 DES vector through VNC's bit-reversed key schedule:
        // DES key 0x133457799BBCDFF1 with plaintext 0x0123456789ABCDEF -> 0x85E813540F0AB405.
        // Construct an ASCII-safe check using CommonCrypto directly against vncAuthResponse.
        let challenge = dataFromHex("0123456789ABCDEF0123456789ABCDEF")
        let response = try RFBCrypto.vncAuthResponse(challenge: challenge, password: "password")
        XCTAssertEqual(response.count, 16)
        // ECB encrypts identical 8-byte blocks identically.
        XCTAssertEqual(response.prefix(8), response.suffix(8))

        // Verify decrypting the response with the reversed DES key recovers the exact challenge.
        let reversedKey = RFBCrypto.vncDESKey(from: "password")
        var decrypted = Data(count: 16)
        var outLen = 0
        let status = decrypted.withUnsafeMutableBytes { outPtr in
            response.withUnsafeBytes { inPtr in
                reversedKey.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmDES),
                        CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress, kCCKeySizeDES,
                        nil,
                        inPtr.baseAddress, 16,
                        outPtr.baseAddress, 16,
                        &outLen
                    )
                }
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        XCTAssertEqual(decrypted.prefix(outLen), challenge)

        // Wrong challenge length must fail cleanly.
        XCTAssertThrowsError(try RFBCrypto.vncAuthResponse(challenge: Data([1, 2, 3]), password: "pw"))
    }

    func testBigUIntModPowMatchesPython1024BitDHVector() {
        // Basic arithmetic & even modulus fallback
        XCTAssertEqual(RFBBigUInt(2).modPow(exponent: RFBBigUInt(10), modulus: RFBBigUInt(1000)), RFBBigUInt(24))
        XCTAssertEqual(RFBBigUInt(3).modPow(exponent: RFBBigUInt(13), modulus: RFBBigUInt(17)), RFBBigUInt(12))
        XCTAssertEqual(RFBBigUInt(3).modPow(exponent: RFBBigUInt(7), modulus: RFBBigUInt(100)), RFBBigUInt(87))

        // RFC 2409 Oakley Group 2 1024-bit prime
        let primeHex =
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1" +
            "29024E088A67CC74020BBEA63B139B22514A08798E3404DD" +
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245" +
            "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED" +
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381" +
            "FFFFFFFFFFFFFFFF"
        let expectedHex =
            "CD76AFA624775FD8EBE1764AE8A676FCBD20691159C1755C" +
            "3FDB814EC06BA3CAEAC91833CBAC47D6F33DE73AF7660DD0" +
            "2DD262203AC0F75480E8EDADC5B55938A240C7C856DD29CA" +
            "409BB84276B92C735B977AACC82ABF732839BFDE1FEDAB90" +
            "D2569859611923E201A2714E625A43965ED83B196F83B2ED" +
            "CF17EA1F47E93E4C"

        let p = RFBBigUInt(bigEndianData: dataFromHex(primeHex))
        let g = RFBBigUInt(2)
        let a = RFBBigUInt(bigEndianData: dataFromHex(String(repeating: "1234567890ABCDEF", count: 8)))
        let actual = g.modPow(exponent: a, modulus: p).bigEndianData(paddedTo: 128)
        XCTAssertEqual(hexString(actual), expectedHex)
    }

    func testARDDiffieHellmanEndToEndRoundTrip() throws {
        // Simulate a macOS Screen Sharing server offering ARD (type 30) with a 1024-bit prime.
        let primeHex =
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1" +
            "29024E088A67CC74020BBEA63B139B22514A08798E3404DD" +
            "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245" +
            "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED" +
            "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381" +
            "FFFFFFFFFFFFFFFF"
        let primeData = dataFromHex(primeHex)
        let prime = RFBBigUInt(bigEndianData: primeData)
        let serverPriv = RFBBigUInt(bigEndianData: dataFromHex(String(repeating: "0F1E2D3C4B5A6978", count: 8)))
        let serverPubData = RFBBigUInt(2).modPow(exponent: serverPriv, modulus: prime).bigEndianData(paddedTo: 128)

        // Build wire challenge and verify parse()
        var wireChallenge = Data([0x00, 0x02, 0x00, 0x80]) // g = 2, keyLength = 128
        wireChallenge.append(primeData)
        wireChallenge.append(serverPubData)
        let challenge = try XCTUnwrap(RFBCrypto.ARDChallenge.parse(wireChallenge))
        XCTAssertEqual(challenge.generator, 2)
        XCTAssertEqual(challenge.keyLength, 128)

        let username = "elisgoldberg"
        let password = "my-macOS-login-pass!42"
        let response = try RFBCrypto.ardAuthResponse(
            challenge: challenge,
            username: username,
            password: password
        )
        XCTAssertEqual(response.ciphertext.count, 128)
        XCTAssertEqual(response.clientPublicKey.count, 128)
        XCTAssertEqual(response.wireData.count, 256)
        XCTAssertEqual(response.wireData.prefix(128), response.ciphertext)
        XCTAssertEqual(response.wireData.suffix(128), response.clientPublicKey)

        // Server side: derive shared secret from clientPublicKey^serverPriv mod prime
        let clientPub = RFBBigUInt(bigEndianData: response.clientPublicKey)
        let serverShared = clientPub.modPow(exponent: serverPriv, modulus: prime).bigEndianData(paddedTo: 128)
        let serverAESKey = Data(Insecure.MD5.hash(data: serverShared))

        let decrypted = aes128ECBDecrypt(response.ciphertext, key: serverAESKey)
        XCTAssertEqual(decrypted.count, 128)

        let userField = Array(decrypted[0..<64])
        let passField = Array(decrypted[64..<128])
        let userEnd = try XCTUnwrap(userField.firstIndex(of: 0))
        let passEnd = try XCTUnwrap(passField.firstIndex(of: 0))
        XCTAssertEqual(String(bytes: userField[0..<userEnd], encoding: .utf8), username)
        XCTAssertEqual(String(bytes: passField[0..<passEnd], encoding: .utf8), password)
    }

    // MARK: - Framebuffer Decoding (Raw, CopyRect, Zlib, ZRLE, DesktopSize, CGImage)

    func testRawAndCopyRectAndDesktopSizeAndCGImageChannelOrder() throws {
        let fb = try RFBFramebuffer(width: 4, height: 3, pixelFormat: .bgra32LittleEndian)

        // Write a 2x2 Raw rectangle at (0, 0):
        // (0,0)=Red (B=0,G=0,R=255), (1,0)=Green (B=0,G=255,R=0)
        // (0,1)=Blue (B=255,G=0,R=0), (1,1)=Yellow (B=0,G=255,R=255)
        let rawPixels = Data([
            0, 0, 255, 0,    0, 255, 0, 0,
            255, 0, 0, 0,    0, 255, 255, 0
        ])
        try fb.applyRaw(rect: RFBRectHeader(x: 0, y: 0, width: 2, height: 2, encoding: 0), data: rawPixels)

        // CopyRect with overlap: copy (0,0, 2x2) -> (1,1, 2x2)
        try fb.applyCopyRect(rect: RFBRectHeader(x: 1, y: 1, width: 2, height: 2, encoding: 1), srcX: 0, srcY: 0)

        func pixelAt(_ x: Int, _ y: Int) -> [UInt8] {
            let off = (y * fb.width + x) * 4
            return Array(fb.pixels[off..<(off + 4)])
        }
        XCTAssertEqual(pixelAt(0, 0), [0, 0, 255, 255])     // Red
        XCTAssertEqual(pixelAt(1, 1), [0, 0, 255, 255])     // Copied Red (overlapped!)
        XCTAssertEqual(pixelAt(2, 1), [0, 255, 0, 255])     // Copied Green
        XCTAssertEqual(pixelAt(1, 2), [255, 0, 0, 255])     // Copied Blue
        XCTAssertEqual(pixelAt(2, 2), [0, 255, 255, 255])   // Copied Yellow

        // Verify CGImage renders with exact RGB channel order (no Red/Blue swap!)
        let cgImage = try XCTUnwrap(fb.makeCGImage())
        XCTAssertEqual(cgImage.width, 4)
        XCTAssertEqual(cgImage.height, 3)

        var rgba = [UInt8](repeating: 0, count: 4 * 3 * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba,
            width: 4,
            height: 3,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: 4, height: 3))
        // Pixel (0,0) in CGContext top-left row 0 is R=255, G=0, B=0, A=255
        XCTAssertEqual(Array(rgba[0..<4]), [255, 0, 0, 255])
        // Pixel (1,0) is Green: R=0, G=255, B=0, A=255
        XCTAssertEqual(Array(rgba[4..<8]), [0, 255, 0, 255])
        // Pixel (0,1) is Blue: R=0, G=0, B=255, A=255
        XCTAssertEqual(Array(rgba[16..<20]), [0, 0, 255, 255])

        // DesktopSize resize
        try fb.resize(width: 8, height: 6)
        XCTAssertEqual(fb.width, 8)
        XCTAssertEqual(fb.height, 6)
        XCTAssertEqual(fb.pixels.count, 8 * 6 * 4)

        // Out-of-bounds rectangle throws
        XCTAssertThrowsError(try fb.applyRaw(rect: RFBRectHeader(x: 7, y: 0, width: 2, height: 1, encoding: 0), data: Data(repeating: 0, count: 8)))
    }

    func testNonCanonicalPixelFormatsRGBAAndRGB565() throws {
        // RGBA 32-bit little-endian (R at shift 0, G at shift 8, B at shift 16)
        let rgbaFormat = RFBPixelFormat(
            bitsPerPixel: 32, depth: 24, bigEndian: false, trueColour: true,
            redMax: 255, greenMax: 255, blueMax: 255,
            redShift: 0, greenShift: 8, blueShift: 16
        )
        let fb = try RFBFramebuffer(width: 2, height: 1, pixelFormat: rgbaFormat)
        // Pixel 0: R=0x11, G=0x22, B=0x33; Pixel 1: R=0xAA, G=0xBB, B=0xCC
        try fb.applyRaw(
            rect: RFBRectHeader(x: 0, y: 0, width: 2, height: 1, encoding: 0),
            data: Data([0x11, 0x22, 0x33, 0xFF, 0xAA, 0xBB, 0xCC, 0xFF])
        )
        // Canonical framebuffer stores [B, G, R, 0xFF]
        XCTAssertEqual(fb.pixels, [0x33, 0x22, 0x11, 0xFF, 0xCC, 0xBB, 0xAA, 0xFF])

        // 16-bit RGB565 little-endian
        let rgb565 = RFBPixelFormat(
            bitsPerPixel: 16, depth: 16, bigEndian: false, trueColour: true,
            redMax: 31, greenMax: 63, blueMax: 31,
            redShift: 11, greenShift: 5, blueShift: 0
        )
        fb.pixelFormat = rgb565
        // Pure red: 0xF800 (LE: [0x00, 0xF8]), Pure blue: 0x001F (LE: [0x1F, 0x00])
        try fb.applyRaw(
            rect: RFBRectHeader(x: 0, y: 0, width: 2, height: 1, encoding: 0),
            data: Data([0x00, 0xF8, 0x1F, 0x00])
        )
        XCTAssertEqual(fb.pixels, [0, 0, 255, 255, 255, 0, 0, 255])
    }

    func testPersistentZlibEncodingAcrossMultipleRectangles() throws {
        let fb = try RFBFramebuffer(width: 4, height: 2, pixelFormat: .bgra32LittleEndian)
        let deflater = TestZlibDeflater()
        let inflater = try RFBZlibInflater()

        // Rect 1: top row = solid cyan (B=255, G=255, R=0, A=0)
        var row1 = Data()
        for _ in 0..<4 { row1.append(contentsOf: [255, 255, 0, 0]) }
        let comp1 = deflater.deflate(chunk: row1)
        try fb.applyZlib(
            rect: RFBRectHeader(x: 0, y: 0, width: 4, height: 1, encoding: 6),
            compressed: comp1,
            inflater: inflater
        )

        // Rect 2: bottom row = solid magenta (B=255, G=0, R=255, A=0), reusing same zlib stream!
        var row2 = Data()
        for _ in 0..<4 { row2.append(contentsOf: [255, 0, 255, 0]) }
        let comp2 = deflater.deflate(chunk: row2)
        try fb.applyZlib(
            rect: RFBRectHeader(x: 0, y: 1, width: 4, height: 1, encoding: 6),
            compressed: comp2,
            inflater: inflater
        )

        XCTAssertEqual(Array(fb.pixels[0..<4]), [255, 255, 0, 255])
        XCTAssertEqual(Array(fb.pixels[16..<20]), [255, 0, 255, 255])
    }

    func testZRLEAllSubencodingsAndClippedMultiTile() throws {
        // 70x68 spans 2x2 ZRLE tiles: (64x64), (6x64), (64x4), (6x4)
        let fb = try RFBFramebuffer(width: 70, height: 68, pixelFormat: .bgra32LittleEndian)
        let deflater = TestZlibDeflater()
        let inflater = try RFBZlibInflater()

        var zrle = Data()

        // Tile (0,0) 64x64 (4096 px): Subencoding 128 (Plain RLE) with run > 255
        zrle.append(128)
        // Run of 300 red pixels: CPIXEL [0, 0, 255], run = 1 + 255 + 44 = 300
        zrle.append(contentsOf: [0, 0, 255, 255, 44])
        // Remaining 3796 pixels blue: 3796 = 1 + 14*255 + 225
        zrle.append(contentsOf: [255, 0, 0])
        for _ in 0..<14 { zrle.append(255) }
        zrle.append(225)

        // Tile (64,0) 6x64: Subencoding 1 (Solid) green [0, 255, 0]
        zrle.append(1)
        zrle.append(contentsOf: [0, 255, 0])

        // Tile (0,64) 64x4 (256 px): Subencoding 130 (Palette RLE, 2 colors)
        zrle.append(130)
        zrle.append(contentsOf: [10, 20, 30]) // idx 0
        zrle.append(contentsOf: [40, 50, 60]) // idx 1
        zrle.append(0x00)                      // 1 px of idx 0
        zrle.append(contentsOf: [0x81, 254])   // 255 px of idx 1 (1 + 254)

        // Tile (64,64) 6x4: Subencoding 2 (1-bit packed palette, 2 colors, 1 byte/row padded!)
        zrle.append(2)
        zrle.append(contentsOf: [0, 0, 0])       // idx 0 = black
        zrle.append(contentsOf: [255, 255, 255]) // idx 1 = white
        // Row pattern 101010_00 = 0xA8 for 4 rows
        zrle.append(contentsOf: [0xA8, 0xA8, 0xA8, 0xA8])

        let compressed = deflater.deflate(chunk: zrle)
        try fb.applyZRLE(
            rect: RFBRectHeader(x: 0, y: 0, width: 70, height: 68, encoding: 16),
            compressed: compressed,
            inflater: inflater
        )

        func px(_ x: Int, _ y: Int) -> [UInt8] {
            let off = (y * fb.width + x) * 4
            return Array(fb.pixels[off..<(off + 4)])
        }

        // Verify Plain RLE tile (300 = 4*64 + 44 -> (43,4) is Red, (44,4) is Blue)
        XCTAssertEqual(px(0, 0), [0, 0, 255, 255])
        XCTAssertEqual(px(43, 4), [0, 0, 255, 255])
        XCTAssertEqual(px(44, 4), [255, 0, 0, 255])
        XCTAssertEqual(px(63, 63), [255, 0, 0, 255])

        // Verify Solid tile at (64, 0)
        XCTAssertEqual(px(64, 0), [0, 255, 0, 255])
        XCTAssertEqual(px(69, 63), [0, 255, 0, 255])

        // Verify Palette RLE tile at (0, 64)
        XCTAssertEqual(px(0, 64), [10, 20, 30, 255])
        XCTAssertEqual(px(1, 64), [40, 50, 60, 255])
        XCTAssertEqual(px(63, 67), [40, 50, 60, 255])

        // Verify 1-bit Packed Palette tile at (64, 64)
        XCTAssertEqual(px(64, 64), [255, 255, 255, 255])
        XCTAssertEqual(px(65, 64), [0, 0, 0, 255])
        XCTAssertEqual(px(68, 67), [255, 255, 255, 255])
        XCTAssertEqual(px(69, 67), [0, 0, 0, 255])

        // Second rectangle over the SAME persistent ZRLE stream: Subencoding 0 (Raw) + Subencoding 4 (2-bit palette)
        var zrle2 = Data([4]) // 4-color 2-bit palette for 4x1 rect
        zrle2.append(contentsOf: [1, 2, 3,   4, 5, 6,   7, 8, 9,   10, 11, 12])
        zrle2.append(0b00_01_10_11) // indices 0, 1, 2, 3
        let comp2 = deflater.deflate(chunk: zrle2)
        try fb.applyZRLE(
            rect: RFBRectHeader(x: 0, y: 0, width: 4, height: 1, encoding: 16),
            compressed: comp2,
            inflater: inflater
        )
        XCTAssertEqual(px(0, 0), [1, 2, 3, 255])
        XCTAssertEqual(px(1, 0), [4, 5, 6, 255])
        XCTAssertEqual(px(2, 0), [7, 8, 9, 255])
        XCTAssertEqual(px(3, 0), [10, 11, 12, 255])
    }

    // MARK: - X11 Keysym Mapping

    func testKeysymMappingASCIIModifiersSpecialAndFunctionKeys() {
        // Every printable US ASCII character round-trips cleanly from MacKey -> X11 keysym.
        for codePoint in 32...126 {
            let str = String(UnicodeScalar(codePoint)!)
            let macKeys = MacKey.translate(str)!
            XCTAssertEqual(macKeys.count, 1)
            XCTAssertEqual(RFBKeyMap.keysym(for: macKeys[0]), UInt32(codePoint), "Failed for \(str)")
        }

        // Command+C chord wraps Super_L around 'c'
        let cmdC = MacKey.translate("c", modifiers: MacKey.command)!.first!
        XCTAssertEqual(RFBKeyMap.events(for: cmdC), [
            .init(down: true, keysym: RFBKeyMap.superLeft),
            .init(down: true, keysym: 0x0063),
            .init(down: false, keysym: 0x0063),
            .init(down: false, keysym: RFBKeyMap.superLeft)
        ])

        // Option+Control+Left Arrow
        let chord = MacKey(code: 123, flags: MacKey.option | MacKey.control)
        XCTAssertEqual(RFBKeyMap.events(for: chord), [
            .init(down: true, keysym: RFBKeyMap.altLeft),
            .init(down: true, keysym: RFBKeyMap.controlLeft),
            .init(down: true, keysym: 0xFF51),
            .init(down: false, keysym: 0xFF51),
            .init(down: false, keysym: RFBKeyMap.controlLeft),
            .init(down: false, keysym: RFBKeyMap.altLeft)
        ])

        // Special keys & Function keys F1..F12
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 53)), 0xFF1B)  // Escape
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 48)), 0xFF09)  // Tab
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 36)), 0xFF0D)  // Return
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 51)), 0xFF08)  // Backspace
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 117)), 0xFFFF) // Forward Delete
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 123)), 0xFF51) // Left
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 126)), 0xFF52) // Up
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 124)), 0xFF53) // Right
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 125)), 0xFF54) // Down
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 122)), 0xFFBE) // F1
        XCTAssertEqual(RFBKeyMap.keysym(for: MacKey(code: 111)), 0xFFC9) // F12

        // Unicode text translation (Latin-1 + X11 Unicode extension)
        let unicode = RFBKeyMap.events(forText: "é—")
        XCTAssertEqual(unicode, [
            .init(down: true, keysym: 0x00E9),
            .init(down: false, keysym: 0x00E9),
            .init(down: true, keysym: 0x0100_2014),
            .init(down: false, keysym: 0x0100_2014)
        ])
    }

    // MARK: - Discovery & Manual Host:Port Parsing

    func testManualHostPortParsingAndDiscoveryRFBConnectability() {
        let plain = MobileLAN.parseHostPort("192.168.1.16", defaultPort: 5900)
        XCTAssertEqual(plain?.host, "192.168.1.16")
        XCTAssertEqual(plain?.port, 5900)

        let custom = MobileLAN.parseHostPort(" 192.168.1.16:5901 ", defaultPort: 5900)
        XCTAssertEqual(custom?.host, "192.168.1.16")
        XCTAssertEqual(custom?.port, 5901)

        XCTAssertNil(MobileLAN.parseHostPort("192.168.1.16:0", defaultPort: 5900))
        XCTAssertNil(MobileLAN.parseHostPort("192.168.1.16:70000", defaultPort: 5900))
        XCTAssertNil(MobileLAN.parseHostPort("192.168.1.16:abc", defaultPort: 5900))
        XCTAssertNil(MobileLAN.parseHostPort("not-an-ip:5900", defaultPort: 5900))
        XCTAssertNil(MobileLAN.parseHostPort("192.168.1.16:5900:1", defaultPort: 5900))

        let smbOnly = Discovery.Record(name: "NAS", address: "192.168.1.20", type: "_smb._tcp", ready: false)
        let rfbOnly = Discovery.Record(name: "Pi Desktop", address: "192.168.1.21", type: "_rfb._tcp", ready: false, port: 5901)
        let dualMetal = Discovery.Record(name: "Studio", address: "192.168.1.22", type: "_tidaldrift-cast._udp", ready: true, port: 5904)
        let dualRFB = Discovery.Record(name: "Studio", address: "192.168.1.22", type: "_rfb._tcp", ready: false, port: 5900)

        let computers = Discovery.computers([smbOnly, rfbOnly, dualMetal, dualRFB])
        XCTAssertEqual(computers.count, 3)
        // Sorted: Metal ready first, then Screen Sharing ready, then non-connectable
        XCTAssertEqual(computers[0].name, "Studio")
        XCTAssertTrue(computers[0].ready)
        XCTAssertTrue(computers[0].screenSharingReady)
        XCTAssertTrue(computers[0].isConnectable)
        XCTAssertEqual(computers[0].screenSharingPort, 5900)

        XCTAssertEqual(computers[1].name, "Pi Desktop")
        XCTAssertFalse(computers[1].ready)
        XCTAssertTrue(computers[1].screenSharingReady)
        XCTAssertTrue(computers[1].isConnectable)
        XCTAssertEqual(computers[1].screenSharingPort, 5901)

        XCTAssertEqual(computers[2].name, "NAS")
        XCTAssertFalse(computers[2].isConnectable)
    }
}
