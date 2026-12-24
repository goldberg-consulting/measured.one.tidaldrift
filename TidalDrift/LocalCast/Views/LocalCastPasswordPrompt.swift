import AppKit

/// The menu is a transient panel. Give the password field its own key window
/// so it also works after the panel dismisses and while a viewer is open.
@MainActor
private final class LocalCastPasswordPrompt: NSObject, NSTextFieldDelegate {
    private let alert = NSAlert()
    private let password = NSSecureTextField()
    private let confirmation = NSSecureTextField()
    private let validationHint = NSTextField(labelWithString: "")
    private var creating = false
    private var valid: Bool {
        !password.stringValue.isEmpty && (!creating ||
            (password.stringValue.count >= 12 && password.stringValue == confirmation.stringValue))
    }
    private let remember = NSButton(checkboxWithTitle: "Remember in Keychain", target: nil, action: nil)

    func ask(title: String, message: String, action: String, rememberChoice: Bool? = nil, canRemember: Bool = true) throws -> (password: String, remember: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action).isEnabled = false
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        password.placeholderString = "LocalCast host password"
        password.setAccessibilityLabel("LocalCast host password")
        password.delegate = self
        let stack = NSStackView(views: [password])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        password.widthAnchor.constraint(equalToConstant: 286).isActive = true
        if let rememberChoice {
            remember.state = rememberChoice && canRemember ? .on : .off
            remember.isEnabled = canRemember
            stack.addArrangedSubview(remember)
        } else {
            creating = true
            confirmation.placeholderString = "Confirm password"
            confirmation.setAccessibilityLabel("Confirm password")
            confirmation.delegate = self
            stack.addArrangedSubview(confirmation)
            confirmation.widthAnchor.constraint(equalTo: password.widthAnchor).isActive = true
            validationHint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            validationHint.textColor = .secondaryLabelColor
            updateValidationHint()
            stack.addArrangedSubview(validationHint)
        }
        stack.frame.size = stack.fittingSize
        alert.accessoryView = stack
        alert.window.level = .modalPanel
        alert.window.initialFirstResponder = password
        defer {
            confirmation.delegate = nil
            confirmation.stringValue = ""
            password.delegate = nil
            password.stringValue = ""
        }
        let response = withExtendedLifetime(self) { alert.runModal() }
        guard response == .alertFirstButtonReturn, valid else {
            throw CancellationError()
        }
        return (password.stringValue, remember.state == .on)
    }

    func controlTextDidChange(_ notification: Notification) {
        alert.buttons.first?.isEnabled = valid
        if creating { updateValidationHint() }
    }

    private func updateValidationHint() {
        let count = password.stringValue.count
        if count == 0 {
            validationHint.stringValue = "At least 12 characters required"
            validationHint.textColor = .secondaryLabelColor
        } else if count < 12 {
            let remaining = 12 - count
            validationHint.stringValue = "\(remaining) more character\(remaining == 1 ? "" : "s") needed"
            validationHint.textColor = .systemOrange
        } else if confirmation.stringValue.isEmpty {
            validationHint.stringValue = "Re-enter password to confirm"
            validationHint.textColor = .secondaryLabelColor
        } else if password.stringValue != confirmation.stringValue {
            validationHint.stringValue = "Passwords don’t match"
            validationHint.textColor = .systemRed
        } else {
            validationHint.stringValue = "Password ready"
            validationHint.textColor = .systemGreen
        }
    }

    static func newHostPassword(action: String, restarting: Bool) throws -> String {
        let dialog = LocalCastPasswordPrompt()
        let entry = try dialog.ask(
            title: restarting ? "Change LocalCast host password" : "Set LocalCast host password",
            message: "Use at least 12 characters. Enter this same password on your iPhone, iPad or viewing Mac. It’s saved in this Mac’s Keychain." +
                (restarting ? " Saving restarts hosting and disconnects current viewers." : ""),
            action: action
        )
        return entry.password
    }
}

@MainActor
final class LocalCastViewerAuthentication {
    private let device: DiscoveredDevice
    private var login: LocalCastViewerLogin
    private var prompting = false

    init(device: DiscoveredDevice) {
        self.device = device
        login = LocalCastViewerLogin(device: device)
    }

    func initialPassword() async throws -> String? {
        if device.localCastAuthRequired == false {
            throw LocalCastError.connectionFailed("This Mac offers unencrypted viewing. Set a LocalCast password on the host first.")
        }

        guard KeychainService.shared.canRememberMetalPassword else { return try prompt(retrying: false) }
        let account = login.account
        NSApp.activate(ignoringOtherApps: true)
        do {
            let stored = try await Task.detached(priority: .userInitiated) {
                try KeychainService.shared.getCredential(for: account)?.password
            }.value
            try Task.checkCancellation()
            if let stored, !stored.isEmpty {
                login.useStoredPassword()
                return stored
            }
        } catch KeychainError.authenticationFailed {
            throw CancellationError()
        }
        return try prompt(retrying: false)
    }

    private func prompt(retrying: Bool) throws -> String {
        let canRemember = KeychainService.shared.canRememberMetalPassword
        var message = retrying
            ? "The password didn’t work. Check the LocalCast password on the host and try again."
            : "Enter the LocalCast password set on the host Mac."
        if !canRemember { message += " Touch ID storage is unavailable in this build. Connect for this session only." }
        let dialog = LocalCastPasswordPrompt()
        let entry = try dialog.ask(
            title: "Connect to \(device.displayName)", message: message,
            action: retrying ? "Try Again" : "Connect", rememberChoice: login.remember, canRemember: canRemember
        )
        login.submitted(password: entry.password, remember: entry.remember)
        return entry.password
    }

    func attach(to session: ClientSession, viewer: LocalCastViewerWindowController) {
        session.onAuthenticationFailed = { [weak session, weak viewer] in
            Task { @MainActor in
                guard let session, let viewer, !viewer.didCleanup, !self.prompting,
                      session.authError != nil else { return }
                self.prompting = true
                defer { self.prompting = false }
                self.login.rejected()
                do {
                    let password = try self.prompt(retrying: self.login.hasAttemptedPassword)
                    guard !viewer.didCleanup, session.authError != nil else { return }
                    session.retryAuthentication(password: password)
                } catch {
                    viewer.close()
                }
            }
        }

        session.onAuthenticated = {
            Task { @MainActor in
                guard let password = self.login.takeAuthenticatedPassword() else { return }
                let account = self.login.account
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try KeychainService.shared.updateCredentialValue(for: account, username: "Metal Streaming", password: password)
                    }.value
                } catch {
                    let warning = NSAlert()
                    warning.messageText = "Couldn’t save the Metal Streaming password"
                    warning.informativeText = "You’re connected. Enter the password again next time. " + error.localizedDescription
                    warning.window.level = .modalPanel
                    warning.runModal()
                }
            }
        }
    }
}

extension LocalCastService {
    func editHostPassword() async throws {
        guard !isStartingHosting else { throw CancellationError() }
        let restart = isHosting
        let password = try LocalCastPasswordPrompt.newHostPassword(
            action: restart ? "Save and Restart Hosting" : "Save Password", restarting: restart)
        guard !isStartingHosting, isHosting == restart else { throw CancellationError() }
        try LocalCastPasswordStore.host.save(password)
        hostingError = nil
        if restart { try await restartAfterPasswordChange() }
    }

    /// A background auto-host or wake must never block on an interactive prompt.
    func startHostingInteractively() async throws {
        if try LocalCastPasswordStore.host.load() == nil {
            let password = try LocalCastPasswordPrompt.newHostPassword(action: "Save and Start Hosting", restarting: false)
            guard !isHosting, !isStartingHosting else { throw CancellationError() }
            try LocalCastPasswordStore.host.save(password)
        }
        try await startHosting()
    }
}
