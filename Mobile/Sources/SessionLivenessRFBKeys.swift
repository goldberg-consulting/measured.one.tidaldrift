import Foundation

/// Keep the keysym and modifier state from key-down, even if the physical
/// modifiers change before key-up or multiple keys share a modifier.
struct RFBHeldKeys {
    private struct Press {
        let keysym: UInt32
        let modifiers: [UInt32]
    }

    private var held: [UInt16: Press] = [:]
    private var modifierCounts: [UInt32: Int] = [:]

    mutating func events(for key: MacKey, down: Bool) -> [RFBKeyMap.Event] {
        if down, let existing = held[key.code] {
            return [.init(down: true, keysym: existing.keysym)]
        }
        guard down else {
            if let press = held.removeValue(forKey: key.code) { return release(press) }
            return RFBKeyMap.keysym(for: key).map { [.init(down: false, keysym: $0)] } ?? []
        }
        guard let keysym = RFBKeyMap.keysym(for: key) else { return [] }
        let modifiers = RFBKeyMap.modifierKeysyms(for: key.flags)
        held[key.code] = Press(keysym: keysym, modifiers: modifiers)
        var result: [RFBKeyMap.Event] = []
        for modifier in modifiers {
            let count = modifierCounts[modifier, default: 0]
            if count == 0 { result.append(.init(down: true, keysym: modifier)) }
            modifierCounts[modifier] = count + 1
        }
        result.append(.init(down: true, keysym: keysym))
        return result
    }

    mutating func releaseAll() -> [RFBKeyMap.Event] {
        let presses = Array(held.values)
        held.removeAll()
        return presses.flatMap { release($0) }
    }

    private mutating func release(_ press: Press) -> [RFBKeyMap.Event] {
        var result = [RFBKeyMap.Event(down: false, keysym: press.keysym)]
        for modifier in press.modifiers.reversed() {
            let count = modifierCounts[modifier, default: 0]
            if count <= 1 {
                modifierCounts.removeValue(forKey: modifier)
                result.append(.init(down: false, keysym: modifier))
            } else {
                modifierCounts[modifier] = count - 1
            }
        }
        return result
    }
}
