import Foundation
import CommonCrypto
import CryptoKit
import Security

/// Pure-Swift arbitrary-precision unsigned integer (little-endian 32-bit limbs)
/// focused on fast, constant-structure modular exponentiation for ARD Diffie-Hellman.
struct RFBBigUInt: Equatable {
    /// Limbs stored least-significant first with no trailing zero limbs (0 is `[]`).
    private(set) var limbs: [UInt32]

    static let zero = RFBBigUInt(limbs: [])
    static let one = RFBBigUInt(limbs: [1])

    init(limbs: [UInt32]) {
        var trimmed = limbs
        while trimmed.last == 0 { trimmed.removeLast() }
        self.limbs = trimmed
    }

    init(_ value: UInt64) {
        if value == 0 {
            self.limbs = []
        } else if value <= UInt64(UInt32.max) {
            self.limbs = [UInt32(value)]
        } else {
            self.limbs = [UInt32(truncatingIfNeeded: value), UInt32(value >> 32)]
        }
    }

    init(bigEndianData data: Data) {
        let bytes = Array(data)
        var firstNonZero = 0
        while firstNonZero < bytes.count && bytes[firstNonZero] == 0 {
            firstNonZero += 1
        }
        guard firstNonZero < bytes.count else {
            self.init(limbs: [])
            return
        }
        let significant = bytes[firstNonZero...]
        let limbCount = (significant.count + 3) / 4
        var result = [UInt32](repeating: 0, count: limbCount)
        var byteIndex = bytes.count
        var limbIndex = 0
        while byteIndex > firstNonZero {
            var limb: UInt32 = 0
            var shift: UInt32 = 0
            for _ in 0..<4 where byteIndex > firstNonZero {
                byteIndex -= 1
                limb |= UInt32(bytes[byteIndex]) << shift
                shift += 8
            }
            result[limbIndex] = limb
            limbIndex += 1
        }
        self.init(limbs: result)
    }

    var isZero: Bool { limbs.isEmpty }
    var isOdd: Bool { (limbs.first ?? 0) & 1 != 0 }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(at index: Int) -> Bool {
        let limbIdx = index / 32
        guard limbIdx >= 0 && limbIdx < limbs.count else { return false }
        return (limbs[limbIdx] >> (index % 32)) & 1 != 0
    }

    /// Serializes to big-endian bytes, left-padded with zeros to `length` if specified.
    func bigEndianData(paddedTo length: Int? = nil) -> Data {
        var bytes: [UInt8] = []
        if !limbs.isEmpty {
            bytes.reserveCapacity(limbs.count * 4)
            for limb in limbs.reversed() {
                bytes.append(UInt8((limb >> 24) & 0xFF))
                bytes.append(UInt8((limb >> 16) & 0xFF))
                bytes.append(UInt8((limb >> 8) & 0xFF))
                bytes.append(UInt8(limb & 0xFF))
            }
            var trim = 0
            while trim < bytes.count - 1 && bytes[trim] == 0 {
                trim += 1
            }
            if trim > 0 { bytes.removeFirst(trim) }
        }
        if let length {
            if bytes.count < length {
                return Data(repeating: 0, count: length - bytes.count) + Data(bytes)
            }
            if bytes.count > length {
                return Data(bytes.suffix(length))
            }
        }
        return Data(bytes)
    }

    static func compare(_ a: RFBBigUInt, _ b: RFBBigUInt) -> Int {
        if a.limbs.count != b.limbs.count {
            return a.limbs.count < b.limbs.count ? -1 : 1
        }
        for i in stride(from: a.limbs.count - 1, through: 0, by: -1) {
            if a.limbs[i] != b.limbs[i] {
                return a.limbs[i] < b.limbs[i] ? -1 : 1
            }
        }
        return 0
    }

    static func < (lhs: RFBBigUInt, rhs: RFBBigUInt) -> Bool {
        compare(lhs, rhs) < 0
    }

    static func >= (lhs: RFBBigUInt, rhs: RFBBigUInt) -> Bool {
        compare(lhs, rhs) >= 0
    }

    /// Computes `a - b` assuming `a >= b`.
    static func subtracting(_ a: RFBBigUInt, _ b: RFBBigUInt) -> RFBBigUInt {
        var result = a.limbs
        var borrow: Int64 = 0
        for i in 0..<result.count {
            let sub = i < b.limbs.count ? Int64(b.limbs[i]) : 0
            let diff = Int64(result[i]) - sub - borrow
            if diff < 0 {
                result[i] = UInt32(truncatingIfNeeded: diff + (1 << 32))
                borrow = 1
            } else {
                result[i] = UInt32(truncatingIfNeeded: diff)
                borrow = 0
            }
        }
        return RFBBigUInt(limbs: result)
    }

    private mutating func shiftLeftOne(andSetLSB bit: Bool = false) {
        var carry: UInt32 = bit ? 1 : 0
        for i in 0..<limbs.count {
            let nextCarry = limbs[i] >> 31
            limbs[i] = (limbs[i] << 1) | carry
            carry = nextCarry
        }
        if carry != 0 {
            limbs.append(carry)
        }
    }

    /// Computes `self mod modulus` using binary long division.
    func modulo(_ modulus: RFBBigUInt) -> RFBBigUInt {
        precondition(!modulus.isZero, "Division by zero")
        if self < modulus { return self }
        var remainder = RFBBigUInt.zero
        for i in stride(from: bitWidth - 1, through: 0, by: -1) {
            remainder.shiftLeftOne(andSetLSB: bit(at: i))
            if remainder >= modulus {
                remainder = Self.subtracting(remainder, modulus)
            }
        }
        return remainder
    }

    /// Computes `(self ^ exponent) mod modulus`.
    func modPow(exponent: RFBBigUInt, modulus: RFBBigUInt) -> RFBBigUInt {
        precondition(!modulus.isZero, "Modulus must be non-zero")
        if modulus == .one { return .zero }
        if exponent.isZero { return .one }
        if modulus.isOdd {
            return montgomeryModPow(exponent: exponent, modulus: modulus)
        }
        return binaryModPow(exponent: exponent, modulus: modulus)
    }

    /// Schoolbook product followed by binary reduction (used only for even moduli).
    private static func multiply(_ a: RFBBigUInt, _ b: RFBBigUInt) -> RFBBigUInt {
        guard !a.isZero, !b.isZero else { return .zero }
        var prod = [UInt32](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            let ai = UInt64(a.limbs[i])
            for j in 0..<b.limbs.count {
                let sum = ai * UInt64(b.limbs[j]) + UInt64(prod[i + j]) + carry
                prod[i + j] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            prod[i + b.limbs.count] = UInt32(truncatingIfNeeded: carry)
        }
        return RFBBigUInt(limbs: prod)
    }

    private func binaryModPow(exponent: RFBBigUInt, modulus: RFBBigUInt) -> RFBBigUInt {
        var result = RFBBigUInt.one
        var base = self.modulo(modulus)
        for i in 0..<exponent.bitWidth {
            if exponent.bit(at: i) {
                result = Self.multiply(result, base).modulo(modulus)
            }
            if i + 1 < exponent.bitWidth {
                base = Self.multiply(base, base).modulo(modulus)
            }
        }
        return result
    }

    /// Fast CIOS Montgomery modular exponentiation for odd moduli (all DH primes).
    private func montgomeryModPow(exponent: RFBBigUInt, modulus: RFBBigUInt) -> RFBBigUInt {
        let k = modulus.limbs.count
        let n = modulus.limbs
        let n0 = n[0]

        // Newton-Raphson inverse: n0 * inv ≡ 1 (mod 2^32), then nPrime = -inv (mod 2^32)
        var inv: UInt32 = 1
        for _ in 0..<5 {
            inv = inv &* (2 &- n0 &* inv)
        }
        let nPrime: UInt32 = 0 &- inv

        func compareFixed(_ a: [UInt32], _ b: [UInt32]) -> Int {
            for i in stride(from: k - 1, through: 0, by: -1) {
                if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
            }
            return 0
        }

        func montMul(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
            var t = [UInt32](repeating: 0, count: k + 2)
            for i in 0..<k {
                var carry: UInt64 = 0
                let ai = UInt64(a[i])
                for j in 0..<k {
                    let prod = ai * UInt64(b[j]) + UInt64(t[j]) + carry
                    t[j] = UInt32(truncatingIfNeeded: prod)
                    carry = prod >> 32
                }
                let sum1 = UInt64(t[k]) + carry
                t[k] = UInt32(truncatingIfNeeded: sum1)
                t[k + 1] = UInt32(truncatingIfNeeded: sum1 >> 32)

                let m = t[0] &* nPrime
                var mCarry = (UInt64(t[0]) + UInt64(m) * UInt64(n[0])) >> 32
                for j in 1..<k {
                    let prod = UInt64(t[j]) + UInt64(m) * UInt64(n[j]) + mCarry
                    t[j - 1] = UInt32(truncatingIfNeeded: prod)
                    mCarry = prod >> 32
                }
                let sum2 = UInt64(t[k]) + mCarry
                t[k - 1] = UInt32(truncatingIfNeeded: sum2)
                t[k] = t[k + 1] &+ UInt32(truncatingIfNeeded: sum2 >> 32)
                t[k + 1] = 0
            }

            if t[k] != 0 || compareFixed(t, n) >= 0 {
                var borrow: Int64 = 0
                for j in 0..<k {
                    let diff = Int64(t[j]) - Int64(n[j]) - borrow
                    if diff < 0 {
                        t[j] = UInt32(truncatingIfNeeded: diff + (1 << 32))
                        borrow = 1
                    } else {
                        t[j] = UInt32(truncatingIfNeeded: diff)
                        borrow = 0
                    }
                }
            }
            return Array(t[0..<k])
        }

        func padded(_ value: RFBBigUInt) -> [UInt32] {
            var out = [UInt32](repeating: 0, count: k)
            for i in 0..<min(k, value.limbs.count) { out[i] = value.limbs[i] }
            return out
        }

        // Compute R^2 mod n where R = 2^(32*k)
        var r2 = RFBBigUInt.one
        for _ in 0..<(64 * k) {
            r2.shiftLeftOne()
            if r2 >= modulus {
                r2 = Self.subtracting(r2, modulus)
            }
        }
        let r2Limbs = padded(r2)

        let oneLimbs = padded(.one)
        let baseMod = padded(self.modulo(modulus))
        let baseMont = montMul(baseMod, r2Limbs)
        var accMont = montMul(oneLimbs, r2Limbs)

        for bitIndex in stride(from: exponent.bitWidth - 1, through: 0, by: -1) {
            accMont = montMul(accMont, accMont)
            if exponent.bit(at: bitIndex) {
                accMont = montMul(accMont, baseMont)
            }
        }

        let resultLimbs = montMul(accMont, oneLimbs)
        return RFBBigUInt(limbs: resultLimbs)
    }
}

enum RFBCryptoError: LocalizedError, Equatable {
    case invalidChallengeLength
    case invalidARDParameters
    case randomGenerationFailed
    case encryptionFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidChallengeLength:
            return "Invalid VNC authentication challenge length."
        case .invalidARDParameters:
            return "Invalid Apple Remote Desktop Diffie-Hellman parameters."
        case .randomGenerationFailed:
            return "Could not generate cryptographic random bytes."
        case .encryptionFailed(let status):
            return "Authentication encryption failed (status \(status))."
        }
    }
}

/// Cryptographic primitives for RFB Security Type 2 (VNC DES) and
/// Security Type 30 (Apple Remote Desktop Diffie-Hellman + MD5 + AES-128-ECB).
enum RFBCrypto {
    struct ARDChallenge: Equatable {
        let generator: UInt16
        let keyLength: Int
        let prime: Data
        let serverPublicKey: Data

        static func parse(_ data: Data) -> ARDChallenge? {
            guard data.count >= 4 else { return nil }
            let gen = (UInt16(data[data.startIndex]) << 8) | UInt16(data[data.startIndex + 1])
            let keyLen = Int((UInt16(data[data.startIndex + 2]) << 8) | UInt16(data[data.startIndex + 3]))
            guard keyLen >= 16, keyLen <= 512, data.count == 4 + keyLen * 2 else { return nil }
            let primeStart = data.startIndex + 4
            let pubStart = primeStart + keyLen
            return ARDChallenge(
                generator: gen,
                keyLength: keyLen,
                prime: Data(data[primeStart..<pubStart]),
                serverPublicKey: Data(data[pubStart..<(pubStart + keyLen)])
            )
        }
    }

    struct ARDResponse: Equatable {
        let ciphertext: Data
        let clientPublicKey: Data

        /// Wire payload sent to server: 128-byte AES-128-ECB credentials block followed by client DH public key.
        var wireData: Data {
            var out = Data(capacity: ciphertext.count + clientPublicKey.count)
            out.append(ciphertext)
            out.append(clientPublicKey)
            return out
        }
    }

    /// Reverses the bit order of a single byte (required by classic VNC DES key schedule).
    static func reverseBits(_ byte: UInt8) -> UInt8 {
        var b = byte
        b = ((b & 0xF0) >> 4) | ((b & 0x0F) << 4)
        b = ((b & 0xCC) >> 2) | ((b & 0x33) << 2)
        b = ((b & 0xAA) >> 1) | ((b & 0x55) << 1)
        return b
    }

    /// Builds the 8-byte bit-reversed DES key used by RFB Security Type 2 (VncAuth).
    static func vncDESKey(from password: String) -> Data {
        let raw = Array(password.utf8.prefix(8))
        var key = [UInt8](repeating: 0, count: 8)
        for i in 0..<raw.count {
            key[i] = reverseBits(raw[i])
        }
        return Data(key)
    }

    /// Encrypts the 16-byte RFB Security Type 2 challenge using DES-ECB with the bit-reversed key.
    static func vncAuthResponse(challenge: Data, password: String) throws -> Data {
        guard challenge.count == 16 else { throw RFBCryptoError.invalidChallengeLength }
        let key = vncDESKey(from: password)
        var output = Data(count: 16)
        var outLength = 0
        let status = output.withUnsafeMutableBytes { outPtr in
            challenge.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmDES),
                        CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress, kCCKeySizeDES,
                        nil,
                        inPtr.baseAddress, challenge.count,
                        outPtr.baseAddress, 16,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess, outLength == 16 else {
            throw RFBCryptoError.encryptionFailed(status)
        }
        return output
    }

    /// Computes the RFB Security Type 30 (Apple Remote Desktop) Diffie-Hellman response:
    /// 1. `clientPublicKey = g^priv mod p` (zero-padded to `keyLength` bytes)
    /// 2. `sharedSecret = serverPublicKey^priv mod p` (zero-padded to `keyLength` bytes)
    /// 3. `aesKey = MD5(sharedSecret)` (16 bytes)
    /// 4. Plaintext = 64-byte NUL-terminated username + 64-byte NUL-terminated password (random trailing padding)
    /// 5. Ciphertext = AES-128-ECB(plaintext, aesKey)
    static func ardAuthResponse(
        challenge: ARDChallenge,
        username: String,
        password: String,
        privateKeyOverride: Data? = nil,
        paddingOverride: Data? = nil
    ) throws -> ARDResponse {
        let keyLen = challenge.keyLength
        guard keyLen >= 16, keyLen <= 512,
              challenge.prime.count == keyLen,
              challenge.serverPublicKey.count == keyLen,
              challenge.generator >= 2 else {
            throw RFBCryptoError.invalidARDParameters
        }

        let prime = RFBBigUInt(bigEndianData: challenge.prime)
        let serverPub = RFBBigUInt(bigEndianData: challenge.serverPublicKey)
        let generator = RFBBigUInt(UInt64(challenge.generator))
        guard prime >= RFBBigUInt(3), !serverPub.isZero, serverPub < prime else {
            throw RFBCryptoError.invalidARDParameters
        }

        let privateKey: RFBBigUInt
        if let override = privateKeyOverride {
            privateKey = RFBBigUInt(bigEndianData: override)
            guard !privateKey.isZero else { throw RFBCryptoError.invalidARDParameters }
        } else {
            var randomBytes = try randomData(count: keyLen)
            // Clear MSB so privateKey < prime for standard full-width DH primes, and ensure >= 2.
            randomBytes[0] &= 0x7F
            randomBytes[keyLen - 1] |= 0x02
            var candidate = RFBBigUInt(bigEndianData: randomBytes)
            let primeMinusOne = RFBBigUInt.subtracting(prime, .one)
            if candidate >= primeMinusOne {
                candidate = candidate.modulo(primeMinusOne)
            }
            if candidate < RFBBigUInt(2) {
                candidate = RFBBigUInt(2)
            }
            privateKey = candidate
        }

        let clientPub = generator.modPow(exponent: privateKey, modulus: prime)
            .bigEndianData(paddedTo: keyLen)
        let sharedSecret = serverPub.modPow(exponent: privateKey, modulus: prime)
            .bigEndianData(paddedTo: keyLen)

        let aesKey = Data(Insecure.MD5.hash(data: sharedSecret))

        var plaintext: Data
        if let paddingOverride, paddingOverride.count == 128 {
            plaintext = paddingOverride
        } else {
            plaintext = try randomData(count: 128)
        }

        let userBytes = Array(username.utf8.prefix(63))
        for (i, b) in userBytes.enumerated() { plaintext[i] = b }
        plaintext[userBytes.count] = 0

        let passBytes = Array(password.utf8.prefix(63))
        for (i, b) in passBytes.enumerated() { plaintext[64 + i] = b }
        plaintext[64 + passBytes.count] = 0

        let ciphertext = try aes128ECBEncrypt(plaintext: plaintext, key: aesKey)
        return ARDResponse(ciphertext: ciphertext, clientPublicKey: clientPub)
    }

    static func aes128ECBEncrypt(plaintext: Data, key: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, plaintext.count % kCCBlockSizeAES128 == 0 else {
            throw RFBCryptoError.invalidARDParameters
        }
        var output = Data(count: plaintext.count)
        var outLength = 0
        let status = output.withUnsafeMutableBytes { outPtr in
            plaintext.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress, kCCKeySizeAES128,
                        nil,
                        inPtr.baseAddress, plaintext.count,
                        outPtr.baseAddress, plaintext.count,
                        &outLength
                    )
                }
            }
        }
        guard status == kCCSuccess, outLength == plaintext.count else {
            throw RFBCryptoError.encryptionFailed(status)
        }
        return output
    }

    private static func randomData(count: Int) throws -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, count, ptr.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw RFBCryptoError.randomGenerationFailed
        }
        return data
    }
}
