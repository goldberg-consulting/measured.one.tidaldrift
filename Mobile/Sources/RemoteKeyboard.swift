import GameController
import SwiftUI
import UIKit

// MARK: - Hardware keys

/// Forwards hardware key presses and releases to the session. Nothing typed is kept or logged.
private final class HardwareKeyForwarder {
    var stream: RemoteSession?
    /// Supplies on-screen modifiers for a press made while the key bar is open.
    var extraModifiers: (() -> UInt64)?
    /// Called before any hardware press is forwarded.
    var willPress: (() -> Void)?
    var holdsKeys: Bool { !state.isEmpty }

    private var state = HardwareKeyState()
    private var repeatTask: Task<Void, Never>?
    private var repeatingUsage: Int?
    private var inputLoss: InputLossObserver?

    init() {
        inputLoss = InputLossObserver([.GCKeyboardDidDisconnect, UIApplication.willResignActiveNotification]) { [weak self] in
            self?.releaseAll()
        }
    }

    private var acceptsInput: Bool {
        guard let stream else { return false }
        return stream.live && stream.control && !stream.isReconnecting
    }

    /// Returns the presses that were not forwarded.
    func began(_ presses: Set<UIPress>) -> Set<UIPress> {
        guard acceptsInput else { return presses }
        willPress?()
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key else { unhandled.insert(press); continue }
            let usage = key.keyCode.rawValue
            let flags = state.restoredModifiers(usage: usage, reported: Self.flags(key.modifierFlags))
            if HardwareKeyMap.isModifier(usage) {
                send(state.pressModifier(usage: usage, modifiers: flags))
                continue
            }
            let caps = key.modifierFlags.contains(.alphaShift)
            guard var mapped = HardwareKeyMap.key(
                usage: usage, characters: key.characters, base: key.charactersIgnoringModifiers,
                modifiers: flags, capsLock: caps
            ) else { unhandled.insert(press); continue }
            if let extra = extraModifiers?() { mapped.flags |= extra }
            send(state.press(usage: usage, key: mapped, modifiers: flags))
            startRepeating(usage: usage, key: mapped)
        }
        return unhandled
    }

    func ended(_ presses: Set<UIPress>) -> Set<UIPress> {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key else { unhandled.insert(press); continue }
            let usage = key.keyCode.rawValue
            let flags = state.restoredModifiers(usage: usage, reported: Self.flags(key.modifierFlags))
            if HardwareKeyMap.isModifier(usage) {
                send(state.releaseModifier(usage: usage, modifiers: flags))
                continue
            }
            if repeatingUsage == usage { stopRepeating() }
            let events = state.release(usage: usage, modifiers: flags)
            if events.isEmpty, HardwareKeyMap.physicalCode(for: usage) == nil { unhandled.insert(press) }
            send(events)
        }
        return unhandled
    }

    /// UIKit claims some Command shortcuts before they become presses. These
    /// commands take priority over the system's and deliver a full press and release.
    static let commands: [UIKeyCommand] = {
        var inputs = "abcdefghijklmnopqrstuvwxyz0123456789-=[];',./`\\".map(String.init)
        inputs += [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow, UIKeyCommand.inputLeftArrow,
                   UIKeyCommand.inputRightArrow, "\u{8}", "\r"]
        let sets: [UIKeyModifierFlags] = [.command, [.command, .shift], [.command, .alternate], [.command, .control]]
        return sets.flatMap { flags in
            inputs.map { input in
                let command = UIKeyCommand(input: input, modifierFlags: flags,
                                           action: #selector(HardwareCommandTarget.forwardHardwareCommand(_:)))
                command.wantsPriorityOverSystemBehavior = true
                return command
            }
        }
    }()

    func perform(_ command: UIKeyCommand) {
        guard acceptsInput, let input = command.input else { return }
        willPress?()
        let flags = Self.flags(command.modifierFlags)
        let special: [String: UInt16] = [
            UIKeyCommand.inputUpArrow: 126, UIKeyCommand.inputDownArrow: 125,
            UIKeyCommand.inputLeftArrow: 123, UIKeyCommand.inputRightArrow: 124, "\u{8}": 51, "\r": 36
        ]
        guard let code = special[input] ?? input.first.flatMap({ MacKey.key(for: $0)?.code }) else { return }
        let key = MacKey(code: code, flags: flags | (extraModifiers?() ?? 0))
        stream?.keyEvent(key, down: true)
        stream?.keyEvent(key, down: false)
    }

    func releaseAll() {
        stopRepeating()
        send(state.releaseAll())
    }

    private func send(_ events: [HardwareKeyState.Event]) {
        for event in events { stream?.keyEvent(event.key, down: event.down) }
    }

    /// Injected key presses do not auto-repeat on the host, so repeats are sent from here.
    private func startRepeating(usage: Int, key: MacKey) {
        stopRepeating()
        guard HardwareKeyMap.repeats(key) else { return }
        repeatingUsage = usage
        repeatTask = Task { @MainActor [weak self] in
            let finished = await KeyRepeat.run {
                guard let self, self.acceptsInput, let event = self.state.repeated(usage: usage),
                      HardwareKeyMap.repeats(event.key) else { return false }
                self.send([event])
                return true
            }
            if finished { self?.releaseAll() }
        }
    }

    private func stopRepeating() {
        repeatTask?.cancel()
        repeatTask = nil
        repeatingUsage = nil
    }

    private static func flags(_ modifiers: UIKeyModifierFlags) -> UInt64 {
        var flags: UInt64 = 0
        if modifiers.contains(.shift) { flags |= MacKey.shift }
        if modifiers.contains(.control) { flags |= MacKey.control }
        if modifiers.contains(.alternate) { flags |= MacKey.option }
        if modifiers.contains(.command) { flags |= MacKey.command }
        return flags
    }
}

@objc private protocol HardwareCommandTarget {
    func forwardHardwareCommand(_ command: UIKeyCommand)
}

extension KeyRepeat {
    /// Waits, then calls `fire` until it returns false. True only if the safety limit was reached.
    @MainActor @discardableResult
    static func run(_ fire: () -> Bool) async -> Bool {
        do {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            for _ in 0..<limit {
                guard !Task.isCancelled, fire() else { return false }
                try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
            return true
        } catch {
            return false
        }
    }
}

/// Captures hardware keys without showing the on-screen keyboard.
/// The receiver is a plain view, so holding focus never raises a software keyboard.
struct HardwareKeyboardCapture: UIViewRepresentable {
    let stream: RemoteSession
    let enabled: Bool

    func makeUIView(context: Context) -> Receiver { Receiver() }

    func updateUIView(_ view: Receiver, context: Context) {
        view.update(stream: stream, enabled: enabled)
    }

    static func dismantleUIView(_ view: Receiver, coordinator: ()) { view.tearDown() }

    final class Receiver: UIView, HardwareCommandTarget {
        private let forwarder = HardwareKeyForwarder()
        private var enabled = false
        private var observers: [NSObjectProtocol] = []

        override var canBecomeFirstResponder: Bool { enabled }

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            let center = NotificationCenter.default
            for name in [Notification.Name.GCKeyboardDidConnect, UIWindow.didBecomeKeyNotification,
                         UIApplication.didBecomeActiveNotification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.claimFocus()
                })
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        func update(stream: RemoteSession, enabled: Bool) {
            if forwarder.stream !== stream {
                forwarder.releaseAll()
                forwarder.stream = stream
            }
            guard self.enabled != enabled else { return }
            self.enabled = enabled
            if enabled {
                claimFocus()
            } else {
                forwarder.releaseAll()
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.enabled, self.isFirstResponder else { return }
                    _ = self.resignFirstResponder()
                }
            }
        }

        func tearDown() {
            enabled = false
            forwarder.releaseAll()
            forwarder.stream = nil
            if isFirstResponder { _ = resignFirstResponder() }
        }

        private func claimFocus(retries: Int = 3) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.enabled, self.window != nil, !self.isFirstResponder else { return }
                // Focus can be refused briefly while a sheet is still closing.
                if !self.becomeFirstResponder(), retries > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.claimFocus(retries: retries - 1)
                    }
                }
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { forwarder.releaseAll() } else { claimFocus() }
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned {
                forwarder.releaseAll()
                claimFocus()
            }
            return resigned
        }

        override var keyCommands: [UIKeyCommand]? { HardwareKeyForwarder.commands }
        @objc func forwardHardwareCommand(_ command: UIKeyCommand) { forwarder.perform(command) }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = forwarder.began(presses)
            if !rest.isEmpty { super.pressesBegan(rest, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = forwarder.ended(presses)
            if !rest.isEmpty { super.pressesEnded(rest, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = forwarder.ended(presses)
            if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
        }
    }
}

// MARK: - On-screen keyboard

/// Receives the system keyboard's events without storing or echoing remote text.
private struct KeyboardFocus: UIViewRepresentable {
    let stream: RemoteSession
    var insert: (String) -> Void
    var key: (UInt16) -> Void
    var hardwareModifiers: () -> UInt64
    let paste: PasteController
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

    final class Receiver: UIView, UIKeyInput, HardwareCommandTarget {
        private let forwarder = HardwareKeyForwarder()
        var input: KeyboardFocus? {
            didSet {
                guard let input else {
                    forwarder.releaseAll()
                    forwarder.stream = nil
                    forwarder.extraModifiers = nil
                    forwarder.willPress = nil
                    return
                }
                forwarder.stream = input.stream
                forwarder.extraModifiers = input.hardwareModifiers
                forwarder.willPress = { [weak paste = input.paste] in paste?.cancel() }
                input.paste.keysHeld = { [weak forwarder] in forwarder?.holdsKeys ?? false }
            }
        }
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
            if resigned { forwarder.releaseAll() }
            if hadFocus, resigned {
                DispatchQueue.main.async { [weak self] in self?.input?.close() }
            }
            return resigned
        }

        func insertText(_ text: String) { input?.insert(text) }
        func deleteBackward() { input?.key(51) }

        // Hardware presses handled here are not passed on, so UIKit does not also insert them as text.
        override var keyCommands: [UIKeyCommand]? { HardwareKeyForwarder.commands }
        @objc func forwardHardwareCommand(_ command: UIKeyCommand) { forwarder.perform(command) }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = forwarder.began(presses)
            if !rest.isEmpty { super.pressesBegan(rest, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = forwarder.ended(presses)
            if !rest.isEmpty { super.pressesEnded(rest, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = forwarder.ended(presses)
            if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
        }
    }
}

/// Reports when a button is held, for keys that repeat.
private struct HoldReportingButtonStyle: ButtonStyle {
    let onChange: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .onChange(of: configuration.isPressed) { _, pressed in onChange(pressed) }
    }
}

/// Owns the timers behind one arrow key. A quick tap sends once on release,
/// so starting a swipe on an arrow does not move the cursor.
@MainActor
private final class ArrowHold: ObservableObject {
    private var task: Task<Void, Never>?
    private var repeated = false

    func pressed(_ down: Bool, begin: @escaping () -> () -> Void) {
        task?.cancel()
        task = nil
        guard down else { return }
        repeated = false
        var fire: (() -> Void)?
        task = Task { [weak self] in
            await KeyRepeat.run {
                guard let self else { return false }
                if fire == nil {
                    self.repeated = true
                    fire = begin()
                }
                fire?()
                return true
            }
        }
    }

    /// Returns whether a tap should send its key.
    func shouldSendTap() -> Bool {
        defer { repeated = false }
        return !repeated
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

private struct RepeatingKey<Label: View>: View {
    /// Starts a press and returns the action that sends one keystroke.
    let begin: () -> () -> Void
    @ViewBuilder let label: () -> Label
    @StateObject private var hold = ArrowHold()

    var body: some View {
        Button {
            if hold.shouldSendTap() { begin()() }
        } label: {
            label()
        }
        .buttonStyle(HoldReportingButtonStyle { hold.pressed($0, begin: begin) })
        .onDisappear { hold.cancel() }
    }
}

struct RemoteKeyboard: View {
    let stream: RemoteSession
    var onKeyboardVisibilityChanged: ((Bool) -> Void)?
    let close: () -> Void

    @State private var modifiers = ModifierLatch()
    @State private var showFunctionKeys = false
    @State private var problem: String?
    @StateObject private var paster = PasteController()
    @State private var mounted = false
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

    private func beginManualInput() -> UInt64 {
        stopPaste()
        problem = nil
        return modifiers.consume()
    }

    private func send(_ code: UInt16) {
        stream.typeKeys([MacKey(code: code, flags: beginManualInput())])
    }

    private func insert(_ text: String) {
        let flags = beginManualInput()
        if !stream.typeText(text, modifiers: flags) {
            problem = "Use US English keys, up to 32 characters at once."
        }
    }

    private func send(_ shortcut: MacShortcut) {
        stopPaste()
        problem = nil
        stream.typeKeys([shortcut.key])
    }

    // MARK: Paste

    private func paste(_ text: String) {
        guard mounted else { return }
        stopPaste()
        let accepts = stream.mode == .screenSharing ? RFBKeyMap.acceptsPaste : PastePlan.acceptsMacKeys
        switch PastePlan.make(text, accepts: accepts) {
        case .failure(let failure):
            problem = failure.message
            UIAccessibility.post(notification: .announcement, argument: failure.message)
        case .success(let plan):
            problem = nil
            let started = paster.start(plan, deliver: { [stream] chunk in
                guard stream.live, stream.control, !stream.isReconnecting else { return false }
                return stream.typeText(chunk, modifiers: 0)
            }, finished: { sent in
                if !sent { problem = "Pasting stopped before all the text was sent." }
            })
            if !started {
                let message = "Release the keys on your keyboard, then paste again."
                problem = message
                UIAccessibility.post(notification: .announcement, argument: message)
            }
        }
    }

    private func stopPaste() { paster.cancel() }

    @ViewBuilder private var pasteControl: some View {
        if paster.isRunning {
            Button(action: stopPaste) {
                Label("Stop", systemImage: "stop.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 8)
                    .frame(height: barHeight - 8)
                    .foregroundStyle(.white)
                    .background(Color.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .accessibilityLabel("Stop pasting")
        } else {
            // The system control reads the clipboard only when it is tapped.
            PasteButton(payloadType: String.self) { items in
                let text = items.first ?? ""
                DispatchQueue.main.async { paste(text) }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.roundedRectangle(radius: 8))
            .controlSize(.small)
            .tint(.teal)
            .accessibilityHint("Types the text on this device’s clipboard on the remote computer.")
        }
    }

    // MARK: Keys

    private func keyLabel(_ label: String, width: CGFloat? = nil) -> some View {
        Text(label)
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, width == nil ? 9 : 0)
            .frame(width: width, height: barHeight - 8)
            .foregroundStyle(.white)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func specialKey(_ label: String, accessibility: String, code: UInt16, width: CGFloat = 42) -> some View {
        Button { send(code) } label: { keyLabel(label, width: width) }
            .accessibilityLabel(accessibility)
    }

    private func modifier(_ glyph: String, _ name: String, _ flag: UInt64) -> some View {
        let state = modifiers.state(of: flag)
        let value: String
        switch state {
        case .off: value = "Off"
        case .once: value = "On for next key"
        case .locked: value = "Locked"
        }
        return Button { stopPaste(); modifiers.tap(flag, at: ProcessInfo.processInfo.systemUptime) } label: {
            Text(glyph)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 38, height: barHeight - 8)
                .foregroundStyle(state == .off ? Color.white : .black)
                .background(
                    state == .off ? Color.white.opacity(0.12) : (state == .locked ? Color.yellow : Color.mint),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(alignment: .bottom) {
                    if state == .locked {
                        Capsule().fill(.black).frame(width: 14, height: 2.5).padding(.bottom, 3)
                    }
                }
        }
        .accessibilityLabel(name)
        .accessibilityValue(value)
        .accessibilityHint("Double-tap quickly to lock.")
        .accessibilityAction(named: state == .locked ? "Unlock" : "Lock") { stopPaste(); modifiers.toggleLock(flag) }
    }

    private func arrow(_ direction: String, _ code: UInt16) -> some View {
        RepeatingKey {
            let key = MacKey(code: code, flags: beginManualInput())
            return { [stream] in stream.typeKeys([key]) }
        } label: {
            Image(systemName: "arrow." + direction)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 36, height: barHeight - 8)
                .foregroundStyle(.white)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityLabel(direction + " arrow")
        .accessibilityHint("Hold to repeat.")
    }

    var body: some View {
        VStack(spacing: 0) {
            if let problem {
                Text(problem)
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
                        ForEach(MacShortcut.all) { shortcut in
                            Button { send(shortcut) } label: { keyLabel(shortcut.label) }
                                .accessibilityLabel(shortcut.name)
                        }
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
                pasteControl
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
        .onAppear { mounted = true }
        .onDisappear {
            mounted = false
            stopPaste()
        }
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Rectangle().fill(.white.opacity(0.14)).frame(height: 0.5)
        }
        .background {
            KeyboardFocus(stream: stream, insert: insert, key: send, hardwareModifiers: beginManualInput, paste: paster, close: close)
                .frame(width: 1, height: 1)
        }
    }
}
