import AppKit
import Foundation

/// Pure selection state machine for keyboard navigation inside the menu-bar
/// Nearby Devices list.
struct MenuBarKeyboardNavigation: Equatable, Sendable {
    enum Direction: Sendable {
        case up
        case down
    }

    var selectedDeviceID: UUID?

    mutating func sync(visibleDeviceIDs: [UUID]) {
        guard !visibleDeviceIDs.isEmpty else {
            selectedDeviceID = nil
            return
        }
        if let selectedDeviceID, visibleDeviceIDs.contains(selectedDeviceID) {
            return
        }
        selectedDeviceID = visibleDeviceIDs.first
    }

    @discardableResult
    mutating func move(_ direction: Direction, visibleDeviceIDs: [UUID]) -> UUID? {
        guard !visibleDeviceIDs.isEmpty else {
            selectedDeviceID = nil
            return nil
        }

        let nextIndex: Int
        if let current = selectedDeviceID, let index = visibleDeviceIDs.firstIndex(of: current) {
            switch direction {
            case .down:
                nextIndex = (index + 1) % visibleDeviceIDs.count
            case .up:
                nextIndex = (index - 1 + visibleDeviceIDs.count) % visibleDeviceIDs.count
            }
        } else {
            switch direction {
            case .down:
                nextIndex = 0
            case .up:
                nextIndex = visibleDeviceIDs.count - 1
            }
        }

        let next = visibleDeviceIDs[nextIndex]
        selectedDeviceID = next
        return next
    }
}

/// Coordinates panel open focus, Up/Down device selection, Return connect,
/// and Escape dismissal between `AppDelegate` and `MenuBarView`.
@MainActor
final class MenuBarKeyboardController: ObservableObject {
    enum KeyAction: Equatable {
        case handled
        case closePanel
        case passthrough
    }

    private enum KeyCode {
        static let returnKey: UInt16 = 36
        static let escape: UInt16 = 53
        static let keypadEnter: UInt16 = 76
        static let downArrow: UInt16 = 125
        static let upArrow: UInt16 = 126
    }

    @Published private(set) var openToken: UInt = 0
    @Published private(set) var selectedDeviceID: UUID?
    @Published var isEditingLocalName = false

    private var navigation = MenuBarKeyboardNavigation()
    private var visibleDeviceIDs: [UUID] = []

    var onConnectSelected: ((UUID) -> Void)?
    var onCancelLocalNameEdit: (() -> Void)?

    func markPanelOpened() {
        isEditingLocalName = false
        navigation.selectedDeviceID = visibleDeviceIDs.first
        selectedDeviceID = navigation.selectedDeviceID
        openToken &+= 1
    }

    func markPanelClosed() {
        isEditingLocalName = false
    }

    func updateVisibleDeviceIDs(_ ids: [UUID]) {
        visibleDeviceIDs = ids
        navigation.sync(visibleDeviceIDs: ids)
        if selectedDeviceID != navigation.selectedDeviceID {
            selectedDeviceID = navigation.selectedDeviceID
        }
    }

    func selectDevice(_ id: UUID?) {
        navigation.selectedDeviceID = id
        selectedDeviceID = id
    }

    func handleKeyDown(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> KeyAction {
        if keyCode == KeyCode.escape {
            if isEditingLocalName {
                isEditingLocalName = false
                onCancelLocalNameEdit?()
                return .handled
            }
            return .closePanel
        }

        if isEditingLocalName {
            return .passthrough
        }

        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
        guard modifierFlags.isDisjoint(with: disallowedModifiers) else {
            return .passthrough
        }

        switch keyCode {
        case KeyCode.downArrow:
            let next = navigation.move(.down, visibleDeviceIDs: visibleDeviceIDs)
            selectedDeviceID = next
            return visibleDeviceIDs.isEmpty ? .passthrough : .handled

        case KeyCode.upArrow:
            let next = navigation.move(.up, visibleDeviceIDs: visibleDeviceIDs)
            selectedDeviceID = next
            return visibleDeviceIDs.isEmpty ? .passthrough : .handled

        case KeyCode.returnKey, KeyCode.keypadEnter:
            navigation.sync(visibleDeviceIDs: visibleDeviceIDs)
            selectedDeviceID = navigation.selectedDeviceID
            guard let id = navigation.selectedDeviceID else {
                return .passthrough
            }
            onConnectSelected?(id)
            return .handled

        default:
            return .passthrough
        }
    }
}
