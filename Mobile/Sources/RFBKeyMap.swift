import Foundation

/// Translates `MacKey` values and printable text into RFB X11 keysym `KeyEvent` sequences.
enum RFBKeyMap {
    struct Event: Equatable {
        let down: Bool
        let keysym: UInt32
    }

    // Standard X11 modifier keysyms (compatible with macOS Screen Sharing & X11/TigerVNC).
    static let shiftLeft: UInt32   = 0xFFE1
    static let controlLeft: UInt32 = 0xFFE3
    static let altLeft: UInt32     = 0xFFE9 // Option on macOS
    static let superLeft: UInt32   = 0xFFEB // Command on macOS

    // Special key X11 keysyms keyed by macOS virtual keyCode.
    private static let specialKeysyms: [UInt16: UInt32] = [
        36:  0xFF0D, // Return
        48:  0xFF09, // Tab
        49:  0x0020, // Space
        51:  0xFF08, // Backspace (Delete)
        53:  0xFF1B, // Escape
        115: 0xFF50, // Home
        116: 0xFF55, // Page Up
        117: 0xFFFF, // Forward Delete
        119: 0xFF57, // End
        121: 0xFF56, // Page Down
        123: 0xFF51, // Left Arrow
        124: 0xFF53, // Right Arrow
        125: 0xFF54, // Down Arrow
        126: 0xFF52, // Up Arrow
        // Function keys F1-F12
        122: 0xFFBE, // F1
        120: 0xFFBF, // F2
        99:  0xFFC0, // F3
        118: 0xFFC1, // F4
        96:  0xFFC2, // F5
        97:  0xFFC3, // F6
        98:  0xFFC4, // F7
        100: 0xFFC5, // F8
        101: 0xFFC6, // F9
        109: 0xFFC7, // F10
        103: 0xFFC8, // F11
        111: 0xFFC9  // F12
    ]

    // Printable US keyboard map: macOS keyCode -> (unshifted ASCII keysym, shifted ASCII keysym).
    private static let printableKeysyms: [UInt16: (UInt32, UInt32)] = {
        var map: [UInt16: (UInt32, UInt32)] = [:]
        func row(_ normal: String, _ shifted: String, _ codes: [UInt16]) {
            for ((plain, upper), code) in zip(zip(normal, shifted), codes) {
                let p = plain.unicodeScalars.first!.value
                let u = upper.unicodeScalars.first!.value
                map[code] = (p, u)
            }
        }
        row("`1234567890-=", "~!@#$%^&*()_+", [50,18,19,20,21,23,22,26,28,25,29,27,24])
        row("qwertyuiop[]\\", "QWERTYUIOP{}|", [12,13,14,15,17,16,32,34,31,35,33,30,42])
        row("asdfghjkl;'", "ASDFGHJKL:\"", [0,1,2,3,5,4,38,40,37,41,39])
        row("zxcvbnm,./", "ZXCVBNM<>?", [6,7,8,9,11,45,46,43,47,44])
        return map
    }()

    /// Returns the X11 keysym for a single Unicode scalar (ASCII, Latin-1, or X11 Unicode extension).
    static func keysym(for scalar: UnicodeScalar) -> UInt32? {
        switch scalar.value {
        case 0x0008: return 0xFF08 // Backspace
        case 0x0009: return 0xFF09 // Tab
        case 0x000A, 0x000D: return 0xFF0D // Return
        case 0x001B: return 0xFF1B // Escape
        case 0x0020...0x007E: return scalar.value // Printable ASCII
        case 0x00A0...0x00FF: return scalar.value // Latin-1
        case 0x0100...0x10FFFF: return 0x0100_0000 | scalar.value // X11 Unicode keysym
        default: return nil
        }
    }

    /// Returns the X11 keysym for a `MacKey` (taking Shift into account for printable keys).
    static func keysym(for key: MacKey) -> UInt32? {
        if let special = specialKeysyms[key.code] {
            return special
        }
        if let pair = printableKeysyms[key.code] {
            return (key.flags & MacKey.shift) != 0 ? pair.1 : pair.0
        }
        return nil
    }

    /// Extracts ordered modifier keysyms from `MacKey` flags.
    static func modifierKeysyms(for flags: UInt64) -> [UInt32] {
        var mods: [UInt32] = []
        if flags & MacKey.command != 0 { mods.append(superLeft) }
        if flags & MacKey.option != 0  { mods.append(altLeft) }
        if flags & MacKey.control != 0 { mods.append(controlLeft) }
        if flags & MacKey.shift != 0   { mods.append(shiftLeft) }
        return mods
    }

    /// Produces the full down/up `Event` sequence (wrapping modifiers around the key press) for a `MacKey`.
    static func events(for key: MacKey) -> [Event] {
        guard let sym = keysym(for: key) else { return [] }
        let mods = modifierKeysyms(for: key.flags)
        var out: [Event] = []
        out.reserveCapacity(mods.count * 2 + 2)
        for m in mods { out.append(Event(down: true, keysym: m)) }
        out.append(Event(down: true, keysym: sym))
        out.append(Event(down: false, keysym: sym))
        for m in mods.reversed() { out.append(Event(down: false, keysym: m)) }
        return out
    }

    /// Translates arbitrary text (including Unicode) plus optional `MacKey` modifiers into RFB key events.
    static func events(forText text: String, modifiers: UInt64 = 0) -> [Event]? {
        guard !text.isEmpty, text.utf8.count <= 64 else { return nil }
        var out: [Event] = []
        var first = true
        for ch in text {
            if ch == "\r\n" {
                let mods = first ? modifierKeysyms(for: modifiers) : []
                first = false
                for m in mods { out.append(Event(down: true, keysym: m)) }
                out.append(Event(down: true, keysym: 0xFF0D))
                out.append(Event(down: false, keysym: 0xFF0D))
                for m in mods.reversed() { out.append(Event(down: false, keysym: m)) }
                continue
            }
            for scalar in ch.unicodeScalars {
                let appliedFlags = first ? modifiers : 0
                first = false
                let adjustedScalar: UnicodeScalar
                if (appliedFlags & MacKey.shift) != 0,
                   scalar.value >= 0x61 && scalar.value <= 0x7A,
                   let upper = UnicodeScalar(scalar.value - 32) {
                    adjustedScalar = upper
                } else {
                    adjustedScalar = scalar
                }
                guard let sym = keysym(for: adjustedScalar) else { return nil }
                let mods = modifierKeysyms(for: appliedFlags)
                for m in mods { out.append(Event(down: true, keysym: m)) }
                out.append(Event(down: true, keysym: sym))
                out.append(Event(down: false, keysym: sym))
                for m in mods.reversed() { out.append(Event(down: false, keysym: m)) }
            }
        }
        return out.isEmpty ? nil : out
    }
}

extension RFBKeyMap {
    /// Pasted text may hold printable Unicode, tabs, and line breaks. Other control
    /// characters, invisible direction overrides, and unassigned code points are refused.
    static func acceptsPaste(_ chunk: String) -> Bool {
        for scalar in chunk.unicodeScalars {
            switch scalar.value {
            case 0x09, 0x0A, 0x0D: continue
            case 0x202A...0x202E, 0x2066...0x2069: return false
            default: break
            }
            switch scalar.properties.generalCategory {
            case .control, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator:
                return false
            default: break
            }
        }
        return events(forText: chunk) != nil
    }
}

/// One modifier lifecycle for Screen Sharing, shared by physical modifier keys,
/// held ordinary keys, and one-off keys from the key bar.
struct RFBKeyboardState {
    private struct Press {
        var keysym: UInt32
        /// Modifiers this press brought that no physical modifier key held.
        var own: UInt64
    }

    private static let order: [UInt64] = [MacKey.command, MacKey.option, MacKey.control, MacKey.shift]
    private var physical: UInt64 = 0
    private var held: [UInt16: Press] = [:]
    private var sent: UInt64 = 0

    private var effective: UInt64 { held.values.reduce(physical) { $0 | $1.own } }

    private mutating func sync() -> [RFBKeyMap.Event] {
        let target = effective
        var events: [RFBKeyMap.Event] = []
        for flag in Self.order.reversed() where sent & flag != 0 && target & flag == 0 {
            events += RFBKeyMap.modifierKeysyms(for: flag).map { .init(down: false, keysym: $0) }
        }
        for flag in Self.order where sent & flag == 0 && target & flag != 0 {
            events += RFBKeyMap.modifierKeysyms(for: flag).map { .init(down: true, keysym: $0) }
        }
        sent = target
        return events
    }

    mutating func events(for key: MacKey, down: Bool) -> [RFBKeyMap.Event] {
        if let flag = HardwareKeyMap.modifierFlag(forCode: key.code) {
            if down {
                physical |= flag
                for code in held.keys { held[code]?.own &= ~flag }
            } else {
                physical &= ~flag
            }
            return sync()
        }

        guard down else {
            guard let press = held.removeValue(forKey: key.code) else {
                return RFBKeyMap.keysym(for: key).map { [.init(down: false, keysym: $0)] } ?? []
            }
            return [.init(down: false, keysym: press.keysym)] + sync()
        }

        let own = key.flags & ~physical
        var events: [RFBKeyMap.Event] = []
        let previous = held[key.code]
        held[key.code] = Press(keysym: previous?.keysym ?? 0, own: own)
        guard let keysym = RFBKeyMap.keysym(for: MacKey(code: key.code, flags: effective)) else {
            held[key.code] = previous
            return []
        }
        if let previous, previous.keysym != keysym {
            events.append(.init(down: false, keysym: previous.keysym))
        }
        held[key.code]?.keysym = keysym
        events += sync()
        events.append(.init(down: true, keysym: keysym))
        return events
    }

    func transient(_ keys: [MacKey]) -> [RFBKeyMap.Event] {
        transient(keys.flatMap { key in
            RFBKeyMap.events(for: MacKey(code: key.code, flags: key.flags | sent))
        })
    }

    /// Passes through a self-contained sequence, leaving held modifiers alone.
    func transient(_ events: [RFBKeyMap.Event]) -> [RFBKeyMap.Event] {
        let active = Set(RFBKeyMap.modifierKeysyms(for: sent))
        return events.filter { !active.contains($0.keysym) }
    }

    mutating func releaseAll() -> [RFBKeyMap.Event] {
        let events = held.sorted { $0.key < $1.key }.map { RFBKeyMap.Event(down: false, keysym: $0.value.keysym) }
        held.removeAll()
        physical = 0
        return events + sync()
    }
}
