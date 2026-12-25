import Foundation

/// The existing Mac host reads virtual key codes, not Unicode or clipboard data.
struct MacKey: Equatable {
    let code: UInt16
    var flags: UInt64 = 0
    static let shift: UInt64 = 1 << 17
    static let control: UInt64 = 1 << 18
    static let option: UInt64 = 1 << 19
    static let command: UInt64 = 1 << 20

    private static let keys: [Character: MacKey] = {
        var result: [Character: MacKey] = [:]
        func row(_ normal: String, _ shifted: String, _ codes: [UInt16]) {
            precondition(normal.count == codes.count && shifted.count == codes.count)
            for ((plain, upper), code) in zip(zip(normal, shifted), codes) {
                result[plain] = MacKey(code: code)
                result[upper] = MacKey(code: code, flags: shift)
            }
        }
        row("`1234567890-=", "~!@#$%^&*()_+", [50,18,19,20,21,23,22,26,28,25,29,27,24])
        row("qwertyuiop[]\\", "QWERTYUIOP{}|", [12,13,14,15,17,16,32,34,31,35,33,30,42])
        row("asdfghjkl;'", "ASDFGHJKL:\"", [0,1,2,3,5,4,38,40,37,41,39])
        row("zxcvbnm,./", "ZXCVBNM<>?", [6,7,8,9,11,45,46,43,47,44])
        result[" "] = MacKey(code: 49)
        result["\t"] = MacKey(code: 48)
        for newline: Character in ["\n","\r","\r\n"] { result[newline] = MacKey(code: 36) }
        return result
    }()

    static func translate(_ text: String, modifiers: UInt64 = 0) -> [MacKey]? {
        // Bound individual insertions and never send a partial unsupported string.
        guard !text.isEmpty, text.utf8.count <= 32 else { return nil }
        var output = [MacKey]()
        for character in text {
            guard var key = keys[character] else { return nil }
            if output.isEmpty { key.flags |= modifiers }
            output.append(key)
        }
        return output
    }

    func packet(down: Bool) -> Data {
        var bytes = Data([down ? 4 : 5] as [UInt8])
        withUnsafeBytes(of: code.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: flags.bigEndian) { bytes.append(contentsOf: $0) }
        return bytes
    }
}
