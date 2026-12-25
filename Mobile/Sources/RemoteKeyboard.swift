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
        view.resignFirstResponder()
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
    let stream: Stream
    let close: () -> Void
    @State private var modifiers: UInt64 = 0
    @State private var problem = false
    @State private var softwareKeyboardVisible = false

    private func send(_ code: UInt16) {
        stream.typeKeys([MacKey(code: code, flags: modifiers)])
        modifiers = 0
        problem = false
    }

    private func insert(_ text: String) {
        defer { modifiers = 0 }
        guard let keys = MacKey.translate(text, modifiers: modifiers) else {
            problem = true
            return
        }
        problem = false
        stream.typeKeys(keys)
    }

    private func modifier(_ symbol: String, _ name: String, _ flag: UInt64) -> some View {
        let enabled = modifiers & flag != 0
        return Button { modifiers ^= flag } label: {
            Image(systemName: symbol).frame(width: 40, height: 34)
                .foregroundStyle(enabled ? Color.black : .white)
                .background(enabled ? Color.mint : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityLabel(name)
        .accessibilityValue(enabled ? "On for next key" : "Off")
    }

    private func arrow(_ direction: String, _ code: UInt16) -> some View {
        Button { send(code) } label: {
            Image(systemName: "arrow." + direction).frame(width: 40, height: 34)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }.accessibilityLabel(direction + " arrow")
    }

    var body: some View {
        VStack(spacing: 0) {
            if problem {
                Text("Use US English keys, up to 32 characters at once.").font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Button("Esc") { send(53) }.frame(width: 44, height: 40)
                        Button("Tab") { send(48) }.frame(width: 44, height: 40)
                        modifier("command", "Command", MacKey.command)
                        modifier("control", "Control", MacKey.control)
                        modifier("option", "Option", MacKey.option)
                        modifier("shift", "Shift", MacKey.shift)
                        arrow("left", 123)
                        arrow("up", 126)
                        arrow("down", 125)
                        arrow("right", 124)
                    }
                }
                .frame(height: 44)
                Divider().frame(height: 24)
                Button("Done", action: close).foregroundStyle(.mint).frame(minWidth: 54, minHeight: 44)
                    .accessibilityLabel("Hide keyboard")
            }
            .buttonStyle(.plain).font(.system(size: 16, weight: .medium))
            .padding(.horizontal, 8)
        }
        // The iPad keyboard's own hide control can leave the responder active.
        // Ignore hide notifications until this session has shown a software keyboard.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { note in
            if note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool != false {
                softwareKeyboardVisible = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { note in
            if softwareKeyboardVisible, note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool != false {
                softwareKeyboardVisible = false
                close()
            }
        }
        .background(Color(white: 0.10))
        .background { KeyboardFocus(insert: insert, key: send, close: close).frame(width: 1, height: 1) }
    }
}
