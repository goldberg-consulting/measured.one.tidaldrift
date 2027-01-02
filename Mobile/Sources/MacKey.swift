import Combine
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

extension MacKey {
    /// The key for one character, with no length or modifier handling.
    static func key(for character: Character) -> MacKey? { keys[character] }

    static let letterCodes: Set<UInt16> = Set("abcdefghijklmnopqrstuvwxyz".compactMap { keys[$0]?.code })
}

// MARK: - Hardware keyboard

/// Maps USB HID keyboard usages (the raw values of `UIKeyboardHIDUsage`) to Mac keys.
enum HardwareKeyMap {
    private static let codes: [Int: UInt16] = {
        var map: [Int: UInt16] = [:]
        func run(_ first: Int, _ list: [UInt16]) {
            for (offset, code) in list.enumerated() { map[first + offset] = code }
        }
        // a-z
        run(0x04, [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6])
        // 1-9, 0
        run(0x1E, [18, 19, 20, 21, 23, 22, 26, 28, 25, 29])
        // Return, Escape, Delete, Tab, Space, - = [ ] \ # ; ' ` , . /
        run(0x28, [36, 53, 51, 48, 49, 27, 24, 33, 30, 42, 42, 41, 39, 50, 43, 47, 44])
        // F1-F12
        run(0x3A, [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111])
        // Home, Page Up, Forward Delete, End, Page Down, Right, Left, Down, Up
        run(0x4A, [115, 116, 117, 119, 121, 124, 123, 125, 126])
        // Keypad Enter, 1-9, 0, .
        run(0x58, [36, 18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 47])
        return map
    }()

    private static let keypadSymbols: [Int: Character] = [0x54: "/", 0x55: "*", 0x56: "-", 0x57: "+", 0x67: "="]

    static func isModifier(_ usage: Int) -> Bool { (0xE0...0xE7).contains(usage) || usage == 0x39 }

    /// Left and right keys share one Mac code, because releasing either side clears the flag.
    static func modifier(for usage: Int) -> MacKey? {
        switch usage {
        case 0xE0, 0xE4: return MacKey(code: 59, flags: MacKey.control)
        case 0xE1, 0xE5: return MacKey(code: 56, flags: MacKey.shift)
        case 0xE2, 0xE6: return MacKey(code: 58, flags: MacKey.option)
        case 0xE3, 0xE7: return MacKey(code: 55, flags: MacKey.command)
        default: return nil
        }
    }

    static func modifierFlag(forCode code: UInt16) -> UInt64? {
        switch code {
        case 54, 55: return MacKey.command
        case 56, 60: return MacKey.shift
        case 58, 61: return MacKey.option
        case 59, 62: return MacKey.control
        default: return nil
        }
    }

    static func physicalCode(for usage: Int) -> UInt16? { codes[usage] ?? keypadSymbols[usage].flatMap { MacKey.key(for: $0)?.code } }

    /// Resolves a hardware press. `characters` and `base` mirror `UIKey.characters`
    /// and `UIKey.charactersIgnoringModifiers`; they let other Latin layouts send
    /// the character printed on the key. Returns nil for keys that are not forwarded.
    static func key(usage: Int, characters: String = "", base: String = "",
                    modifiers: UInt64 = 0, capsLock: Bool = false) -> MacKey? {
        let chord = modifiers & (MacKey.command | MacKey.control | MacKey.option) != 0

        if let symbol = keypadSymbols[usage], let key = MacKey.key(for: symbol) {
            return MacKey(code: key.code, flags: key.flags | modifiers)
        }
        let physical = codes[usage]
        let isTypingKey = (0x04...0x27).contains(usage) || (0x2D...0x38).contains(usage) || usage == 0x64
        guard isTypingKey else { return physical.map { MacKey(code: $0, flags: modifiers) } }

        let baseKey = printable(base)
        if let baseKey, MacKey.letterCodes.contains(baseKey.code) {
            let shifted = (modifiers & MacKey.shift != 0) != (capsLock && !chord)
            return MacKey(code: baseKey.code, flags: (modifiers & ~MacKey.shift) | (shifted ? MacKey.shift : 0))
        }
        if !chord, let typed = printable(characters), !MacKey.letterCodes.contains(typed.code) {
            return typed
        }
        if chord, let baseKey, modifiers & MacKey.shift == 0 || baseKey.flags == 0 {
            return MacKey(code: baseKey.code, flags: baseKey.flags | modifiers)
        }
        guard let physical else { return nil }
        let caps = capsLock && !chord && MacKey.letterCodes.contains(physical)
        return MacKey(code: physical, flags: caps ? modifiers ^ MacKey.shift : modifiers)
    }

    private static func printable(_ text: String) -> MacKey? {
        guard text.utf8.count == 1, let byte = text.utf8.first, (0x21...0x7E).contains(byte) else { return nil }
        return MacKey.key(for: Character(UnicodeScalar(byte)))
    }

    /// Keys that should not auto-repeat while held.
    static func repeats(_ key: MacKey) -> Bool {
        if key.code == 53 { return false }
        return !(key.flags & MacKey.command != 0 && [8, 9, 12, 13, 48, 49].contains(key.code))
    }
}

/// Tracks forwarded hardware presses so each one gets exactly one release.
/// Every event carries the modifiers in effect at that moment.
struct HardwareKeyState {
    struct Event: Equatable {
        let key: MacKey
        let down: Bool
    }

    private struct Press {
        let usage: Int
        let code: UInt16
        /// Modifiers that belong to this press alone, such as an on-screen latch.
        let added: UInt64
        let removed: UInt64
    }

    private var held: [Press] = []
    private var modifierUsages: [Int] = []
    private(set) var modifiers: UInt64 = 0

    var isEmpty: Bool { held.isEmpty && modifierUsages.isEmpty }

    private func key(_ press: Press) -> MacKey {
        MacKey(code: press.code, flags: (modifiers & ~press.removed) | press.added)
    }

    private func trackedFlags() -> UInt64 {
        modifierUsages.reduce(0) { $0 | (HardwareKeyMap.modifier(for: $1)?.flags ?? 0) }
    }

    /// `modifiers` is the physical state reported with this press.
    mutating func pressModifier(usage: Int, modifiers reported: UInt64) -> [Event] {
        guard let modifier = HardwareKeyMap.modifier(for: usage) else { return [] }
        modifiers = reported | modifier.flags
        guard !modifierUsages.contains(usage) else { return [] }
        let alreadyDown = trackedFlags() & modifier.flags != 0
        modifierUsages.append(usage)
        return alreadyDown ? [] : [Event(key: MacKey(code: modifier.code, flags: modifiers), down: true)]
    }

    mutating func releaseModifier(usage: Int, modifiers reported: UInt64) -> [Event] {
        guard let modifier = HardwareKeyMap.modifier(for: usage) else { return [] }
        let wasTracked = modifierUsages.contains(usage)
        modifierUsages.removeAll { $0 == usage }
        let stillDown = trackedFlags() & modifier.flags != 0
        modifiers = stillDown ? reported | modifier.flags : reported & ~modifier.flags
        guard wasTracked, !stillDown else { return [] }
        return [Event(key: MacKey(code: modifier.code, flags: modifiers), down: false)]
    }

    /// UIKit treats Command-period as a cancel and reports the period without Command.
    func restoredModifiers(usage: Int, reported: UInt64) -> UInt64 {
        usage == 0x37 && trackedFlags() & MacKey.command != 0 ? reported | MacKey.command : reported
    }

    /// `key.flags` may differ from the physical `modifiers`; the difference stays with this press.
    mutating func press(usage: Int, key: MacKey, modifiers reported: UInt64? = nil) -> [Event] {
        if let reported { modifiers = reported }
        var events = release(usage: usage)
        // Two physical keys can map to one Mac key, such as Return and keypad Enter.
        if let other = held.first(where: { $0.code == key.code }) {
            events += release(usage: other.usage)
        }
        let press = Press(usage: usage, code: key.code, added: key.flags & ~modifiers, removed: modifiers & ~key.flags)
        held.append(press)
        events.append(Event(key: self.key(press), down: true))
        return events
    }

    mutating func release(usage: Int, modifiers reported: UInt64? = nil) -> [Event] {
        if let reported { modifiers = reported }
        guard let index = held.firstIndex(where: { $0.usage == usage }) else { return [] }
        return [Event(key: key(held.remove(at: index)), down: false)]
    }

    func repeated(usage: Int) -> Event? {
        held.first { $0.usage == usage }.map { Event(key: key($0), down: true) }
    }

    /// Releases everything with no modifiers left in effect, ordinary keys first.
    mutating func releaseAll() -> [Event] {
        var codes = held.reversed().map(\.code)
        for usage in modifierUsages.reversed() {
            if let code = HardwareKeyMap.modifier(for: usage)?.code, !codes.contains(code) { codes.append(code) }
        }
        held.removeAll()
        modifierUsages.removeAll()
        modifiers = 0
        return codes.map { Event(key: MacKey(code: $0), down: false) }
    }
}

/// Calls `release` whenever input may have been cut off without key-up events.
final class InputLossObserver {
    private let center: NotificationCenter
    private let tokens: [NSObjectProtocol]

    init(_ names: [Notification.Name], center: NotificationCenter = .default, release: @escaping () -> Void) {
        self.center = center
        tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in release() }
        }
    }

    deinit { tokens.forEach(center.removeObserver) }
}

// MARK: - On-screen keys

/// On-screen modifiers: one tap applies to the next key, a double tap locks.
struct ModifierLatch {
    enum State { case off, once, locked }

    static let doubleTapInterval: TimeInterval = 0.4

    private(set) var once: UInt64 = 0
    private(set) var locked: UInt64 = 0
    private var lastTap: (flag: UInt64, time: TimeInterval)?

    var active: UInt64 { once | locked }

    func state(of flag: UInt64) -> State {
        if locked & flag != 0 { return .locked }
        return once & flag != 0 ? .once : .off
    }

    mutating func tap(_ flag: UInt64, at time: TimeInterval) {
        defer { if state(of: flag) != .once { lastTap = nil } }
        switch state(of: flag) {
        case .off:
            once |= flag
            lastTap = (flag, time)
        case .once:
            once &= ~flag
            if let lastTap, lastTap.flag == flag, (0...Self.doubleTapInterval).contains(time - lastTap.time) {
                locked |= flag
            }
        case .locked:
            locked &= ~flag
        }
    }

    mutating func toggleLock(_ flag: UInt64) {
        once &= ~flag
        locked ^= flag
        lastTap = nil
    }

    /// Returns the modifiers for one key press and clears the one-shot ones.
    mutating func consume() -> UInt64 {
        defer { once = 0; lastTap = nil }
        return active
    }
}

enum KeyRepeat {
    static let delay: TimeInterval = 0.45
    static let interval: TimeInterval = 0.06
    /// Upper bound in case a release is never delivered.
    static let limit = 400
}

struct MacShortcut: Identifiable, Equatable {
    let label: String
    let name: String
    let key: MacKey
    var id: String { label }

    static let all: [MacShortcut] = [
        MacShortcut(label: "⌘C", name: "Copy", key: MacKey(code: 8, flags: MacKey.command)),
        MacShortcut(label: "⌘V", name: "Paste on Mac", key: MacKey(code: 9, flags: MacKey.command)),
        MacShortcut(label: "⌘Tab", name: "Switch apps", key: MacKey(code: 48, flags: MacKey.command)),
        MacShortcut(label: "⌘Space", name: "Spotlight", key: MacKey(code: 49, flags: MacKey.command))
    ]
}

// MARK: - Paste

/// Clipboard text validated in full and split into chunks before any of it is sent.
struct PastePlan: Equatable {
    enum Failure: Error, Equatable {
        case empty, tooLong, unsupported

        /// Fixed text only, so clipboard contents never appear in a message.
        var message: String {
            switch self {
            case .empty: return "There is no text to paste."
            case .tooLong: return "That text is too long to paste. The limit is \(PastePlan.maxBytes) bytes."
            case .unsupported: return "Nothing was pasted. The text has characters that can’t be typed."
            }
        }
    }

    static let maxBytes = 1000
    /// Each character costs two events. Small chunks stay inside the host's
    /// strictest input limit of 120 events per second.
    static let chunkBytes = 8
    /// A single long character, such as a combined emoji, may fill a chunk of its own.
    static let maxChunkBytes = 32
    static let chunkInterval: TimeInterval = 0.2

    let chunks: [String]

    static func make(_ text: String, accepts: (String) -> Bool) -> Result<PastePlan, Failure> {
        guard !text.isEmpty else { return .failure(.empty) }
        guard text.utf8.prefix(maxBytes + 1).count <= maxBytes else { return .failure(.tooLong) }

        var chunks: [String] = []
        var current = ""
        var size = 0
        for character in text {
            let bytes = character.utf8.count
            guard bytes <= maxChunkBytes else { return .failure(.unsupported) }
            if size > 0, size + bytes > chunkBytes {
                chunks.append(current)
                current = ""
                size = 0
            }
            current.append(character)
            size += bytes
        }
        if !current.isEmpty { chunks.append(current) }
        guard chunks.allSatisfy(accepts) else { return .failure(.unsupported) }
        return .success(PastePlan(chunks: chunks))
    }

    static func acceptsMacKeys(_ chunk: String) -> Bool { MacKey.translate(chunk) != nil }
}

/// Sends a plan one chunk at a time and stops at the first refusal.
enum PasteSender {
    /// Returns true when every chunk was sent.
    @MainActor
    static func send(
        _ plan: PastePlan,
        wait: () async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(PastePlan.chunkInterval * 1_000_000_000)) },
        deliver: (String) -> Bool
    ) async -> Bool {
        for (index, chunk) in plan.chunks.enumerated() {
            if index > 0 {
                do { try await wait() } catch { return false }
            }
            guard !Task.isCancelled, deliver(chunk) else { return false }
        }
        return true
    }
}

/// Runs one paste at a time. Any key input cancels it, and it never sends while
/// a hardware key is held, so pasted text cannot turn into shortcuts.
@MainActor
final class PasteController: ObservableObject {
    @Published private(set) var isRunning = false
    /// Whether the hardware keyboard is holding any key, modifiers included.
    var keysHeld: () -> Bool = { false }
    var wait: () async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(PastePlan.chunkInterval * 1_000_000_000)) }
    private(set) var task: Task<Void, Never>?

    /// Returns false without sending anything when keys are held.
    /// `finished` is not called for a cancelled paste.
    func start(_ plan: PastePlan, deliver: @escaping (String) -> Bool, finished: @escaping (Bool) -> Void = { _ in }) -> Bool {
        cancel()
        guard !keysHeld() else { return false }
        isRunning = true
        task = Task { [weak self] in
            let sent = await PasteSender.send(plan, wait: { try await self?.wait() }) { chunk in
                guard let self, !self.keysHeld() else { return false }
                return deliver(chunk)
            }
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            self.isRunning = false
            finished(sent)
        }
        return true
    }

    func cancel() {
        task?.cancel()
        task = nil
        if isRunning { isRunning = false }
    }
}

// MARK: - Pointer

/// Limits pointer hover traffic while keeping the final position.
struct PointerThrottle {
    static let interval: TimeInterval = 1.0 / 60
    private var last: TimeInterval = -.infinity

    /// Returns 0 when the move may go now, otherwise how long to wait.
    mutating func delay(at time: TimeInterval) -> TimeInterval {
        let elapsed = time - last
        if elapsed >= Self.interval || elapsed < 0 {
            last = time
            return 0
        }
        return Self.interval - elapsed
    }
}

/// Keeps a finger drag and a mouse drag from owning the remote button together.
struct DragOwnership {
    enum Owner { case touch, pointer }
    private(set) var owner: Owner?

    mutating func claim(_ candidate: Owner) -> Bool {
        guard owner == nil else { return false }
        owner = candidate
        return true
    }

    mutating func release(_ candidate: Owner) {
        if owner == candidate { owner = nil }
    }
}

enum PointerScroll {
    /// Screen Sharing turns every 14 points into one wheel step.
    static let wheelStep = 14.0
    static let maxDelta = 2000.0

    static func bounded(_ value: Double) -> Double {
        value.isFinite ? min(max(value, -maxDelta), maxDelta) : 0
    }

    /// Rounds a mouse-wheel tick up to whole steps so one notch always scrolls.
    static func wheel(_ value: Double) -> Double {
        let value = bounded(value)
        guard value != 0 else { return 0 }
        return (value < 0 ? -1 : 1) * max(1, (abs(value) / wheelStep).rounded()) * wheelStep
    }
}

// MARK: - Gesture guide

enum GestureGuide {
    static let seenKey = "viewerGestureGuideSeen.v1"

    struct Item: Identifiable, Equatable {
        let symbol: String
        let gesture: String
        let action: String
        var id: String { gesture }
    }

    /// True only the first time it is called for these defaults.
    static func claimFirstShowing(in defaults: UserDefaults = .standard) -> Bool {
        guard !defaults.bool(forKey: seenKey) else { return false }
        defaults.set(true, forKey: seenKey)
        return true
    }

    static func items(for mode: TouchInputMode) -> [Item] {
        let zoom = Item(symbol: "arrow.up.left.and.arrow.down.right", gesture: "Pinch or two-finger double-tap", action: "Zoom")
        let keyboard = Item(symbol: "keyboard", gesture: "Keyboard button", action: "Type, paste, and use shortcuts")
        switch mode {
        case .direct:
            return [
                Item(symbol: "hand.tap", gesture: "Tap", action: "Click"),
                Item(symbol: "cursorarrow.click.2", gesture: "Two-finger tap or hold", action: "Right-click"),
                Item(symbol: "hand.draw", gesture: "Drag", action: "Move items"),
                Item(symbol: "arrow.up.and.down", gesture: "Two-finger drag", action: "Scroll, or pan when zoomed in"),
                Item(symbol: "hand.raised", gesture: "Three-finger drag", action: "Scroll while zoomed in"),
                zoom, keyboard
            ]
        case .trackpad:
            return [
                Item(symbol: "hand.draw", gesture: "Drag", action: "Move the cursor"),
                Item(symbol: "hand.tap", gesture: "Tap", action: "Click"),
                Item(symbol: "cursorarrow.click.2", gesture: "Two-finger tap", action: "Right-click"),
                Item(symbol: "hand.point.up.left", gesture: "Hold, then drag", action: "Move items"),
                Item(symbol: "arrow.up.and.down", gesture: "Two-finger drag", action: "Scroll"),
                Item(symbol: "hand.raised", gesture: "Three-finger drag", action: "Pan while zoomed in. In Touch mode, three fingers scroll while zoomed in."),
                zoom, keyboard
            ]
        }
    }
}
