import SwiftUI
import UIKit

/// Receives the system keyboard's events without storing or echoing remote text.
private struct KeyboardFocus: UIViewRepresentable {
    var insert: (String) -> Void
    var key: (UInt16) -> Void
    var close: () -> Void

    func makeUIView(context: Context) -> Receiver {
        let view = Receiver()
        view.input = self
        return view
    }

    func updateUIView(_ view: Receiver, context: Context) { view.input = self }

    static func dismantleUIView(_ view: Receiver, coordinator: ()) {
        view.input = nil
        _ = view.resignFirstResponder()
    }

    final class Receiver: UIView, UIKeyInput {
        var input: KeyboardFocus?
        var keyboardType: UIKeyboardType = .asciiCapable
        var keyboardAppearance: UIKeyboardAppearance = .dark
        var autocorrectionType: UITextAutocorrectionType = .no
        var autocapitalizationType: UITextAutocapitalizationType = .none
        var smartQuotesType: UITextSmartQuotesType = .no
        var smartDashesType: UITextSmartDashesType = .no
        var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
        var isSecureTextEntry = true
        var hasText: Bool { true } // Backspace applies to the Mac even with no local buffer.
        override var canBecomeFirstResponder: Bool { true }
        override var canResignFirstResponder: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, let input = self.input else { return }
                if !self.becomeFirstResponder() { input.close() }
            }
        }

        override func resignFirstResponder() -> Bool {
            let hadFocus = isFirstResponder
            let resigned = super.resignFirstResponder()
            if hadFocus, resigned {
                DispatchQueue.main.async { [weak self] in self?.input?.close() }
            }
            return resigned
        }

        func insertText(_ text: String) { input?.insert(text) }
        func deleteBackward() { input?.key(51) }
    }
}

struct RemoteKeyboard: View {
    let stream: RemoteSession
    var onKeyboardVisibilityChanged: ((Bool) -> Void)?
    let close: () -> Void

    @State private var modifiers: UInt64 = 0
    @State private var showFunctionKeys = false
    @State private var problem = false
    @State private var softwareKeyboardVisible = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private static let functionKeys: [(label: String, code: UInt16)] = [
        ("F1", 122), ("F2", 120), ("F3", 99), ("F4", 118),
        ("F5", 96), ("F6", 97), ("F7", 98), ("F8", 100),
        ("F9", 101), ("F10", 109), ("F11", 103), ("F12", 111)
    ]

    private var barHeight: CGFloat {
        verticalSizeClass == .compact ? 38 : 42
    }

    private func send(_ code: UInt16) {
        stream.typeKeys([MacKey(code: code, flags: modifiers)])
        modifiers = 0
        problem = false
    }

    private func insert(_ text: String) {
        defer { modifiers = 0 }
        guard stream.typeText(text, modifiers: modifiers) else {
            problem = true
            return
        }
        problem = false
    }

    private func specialKey(_ label: String, accessibility: String, code: UInt16, width: CGFloat = 42) -> some View {
        Button { send(code) } label: {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: width, height: barHeight - 8)
                .foregroundStyle(.white)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityLabel(accessibility)
    }

    private func modifier(_ glyph: String, _ name: String, _ flag: UInt64) -> some View {
        let enabled = modifiers & flag != 0
        return Button { modifiers ^= flag } label: {
            Text(glyph)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 38, height: barHeight - 8)
                .foregroundStyle(enabled ? Color.black : .white)
                .background(enabled ? Color.mint : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityLabel(name)
        .accessibilityValue(enabled ? "On for next key" : "Off")
    }

    private func arrow(_ direction: String, _ code: UInt16) -> some View {
        Button { send(code) } label: {
            Image(systemName: "arrow." + direction)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 36, height: barHeight - 8)
                .foregroundStyle(.white)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityLabel(direction + " arrow")
    }

    var body: some View {
        VStack(spacing: 0) {
            if problem {
                Text("Use US English keys, up to 32 characters at once.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.vertical, 3)
            }
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        specialKey("Esc", accessibility: "Escape", code: 53)
                        specialKey("Tab", accessibility: "Tab", code: 48)
                        modifier("⌘", "Command", MacKey.command)
                        modifier("⌥", "Option", MacKey.option)
                        modifier("⌃", "Control", MacKey.control)
                        modifier("⇧", "Shift", MacKey.shift)
                        arrow("left", 123)
                        arrow("up", 126)
                        arrow("down", 125)
                        arrow("right", 124)
                        specialKey("⌦", accessibility: "Forward Delete", code: 117, width: 38)
                        Button { showFunctionKeys.toggle() } label: {
                            Text("Fn")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 36, height: barHeight - 8)
                                .foregroundStyle(showFunctionKeys ? Color.black : .white)
                                .background(showFunctionKeys ? Color.mint : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .accessibilityLabel("Function keys")
                        if showFunctionKeys {
                            ForEach(Self.functionKeys, id: \.code) { fn in
                                specialKey(fn.label, accessibility: fn.label, code: fn.code, width: 38)
                            }
                        }
                    }
                }
                .frame(height: barHeight)
                Divider().frame(height: 22).overlay(.white.opacity(0.15))
                Button("Done", action: close)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.mint)
                    .frame(minWidth: 48, minHeight: barHeight)
                    .accessibilityLabel("Hide keyboard")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
        }
        // The iPad keyboard's own hide control can leave the responder active.
        // Ignore hide notifications until this session has shown a software keyboard.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { note in
            if note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool != false {
                softwareKeyboardVisible = true
                onKeyboardVisibilityChanged?(true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { note in
            if softwareKeyboardVisible, note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool != false {
                softwareKeyboardVisible = false
                onKeyboardVisibilityChanged?(false)
                close()
            }
        }
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(.white.opacity(0.14)).frame(height: 0.5)
        }
        .background { KeyboardFocus(insert: insert, key: send, close: close).frame(width: 1, height: 1) }
    }
}
