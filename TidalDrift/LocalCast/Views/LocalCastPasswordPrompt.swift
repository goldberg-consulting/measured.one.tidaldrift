import AppKit

/// The menu is a transient panel. Give the password field its own key window
/// so it also works after the panel dismisses and while a viewer is open.
@MainActor
private final class LocalCastPasswordPrompt: NSObject, NSTextFieldDelegate {
    private let alert = NSAlert()
    private let password = NSSecureTextField()
    private let remember = NSButton(checkboxWithTitle: "Remember in Keychain", target: nil, action: nil)

    func ask(title: String, message: String, action: String, rememberChoice: Bool? = nil) throws -> (password: String, remember: Bool) {
        NSApp.activate(ignoringOtherApps: true)
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action).isEnabled = false
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        password.placeholderString = "Metal Streaming host password"
        password.setAccessibilityLabel("Metal Streaming host password")
        password.delegate = self
        let stack = NSStackView(views: [password])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        password.widthAnchor.constraint(equalToConstant: 286).isActive = true
        if let rememberChoice {
            remember.state = rememberChoice ? .on : .off
            stack.addArrangedSubview(remember)
        }
        stack.frame.size = stack.fittingSize
        alert.accessoryView = stack
        alert.window.level = .modalPanel
        alert.window.initialFirstResponder = password
        defer {
            password.delegate = nil
            password.stringValue = ""
        }
        let response = withExtendedLifetime(self) { alert.runModal() }
        guard response == .alertFirstButtonReturn, !password.stringValue.isEmpty else {
            throw CancellationError()
        }
        return (password.stringValue, remember.state == .on)
    }

    func controlTextDidChange(_ notification: Notification) {
        alert.buttons.first?.isEnabled = !password.stringValue.isEmpty
    }

    static func setHostPassword(action: String) throws {
        let dialog = LocalCastPasswordPrompt()
        let entry = try dialog.ask(
            title: "Set a Metal Streaming password",
            message: "Choose a separate password for this Mac. Viewers will use it to connect. TidalDrift saves it in this Mac’s Keychain.",
            action: action
        )
        try LocalCastPasswordStore.host.save(entry.password)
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
            NSApp.activate(ignoringOtherApps: true)
            let warning = NSAlert()
            warning.messageText = "View \(device.displayName) without encryption?"
            warning.informativeText = "This host has authentication turned off. Anyone on the network may see the stream. Only continue on a trusted network."
            warning.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            warning.addButton(withTitle: "View Only")
            warning.window.level = .modalPanel
            guard warning.runModal() == .alertSecondButtonReturn else { throw CancellationError() }
            return nil
        }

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
        // Sleeping hosts may not have advertised an auth mode. A password
        // request in the host's heartbeat also enters this same login flow.
        guard device.localCastAuthRequired == true else { return nil }
        return try prompt(retrying: false)
    }

    private func prompt(retrying: Bool) throws -> String {
        let message = retrying
            ? "The password didn’t work. Check the Metal Streaming password on the host and try again."
            : "Enter the password set in Metal Streaming settings on the host Mac."
        let dialog = LocalCastPasswordPrompt()
        let entry = try dialog.ask(
            title: "Connect to \(device.displayName)", message: message,
            action: retrying ? "Try Again" : "Connect", rememberChoice: login.remember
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
                    warning.informativeText = error.localizedDescription
                    warning.window.level = .modalPanel
                    warning.runModal()
                }
            }
        }
    }
}

extension LocalCastService {
    func setHostPassword(action: String = "Save Password") throws {
        guard !isHosting, !isStartingHosting else { return }
        try LocalCastPasswordPrompt.setHostPassword(action: action)
        hostingError = nil
    }

    /// A background auto-host or wake must never block on an interactive prompt.
    func startHostingInteractively() async throws {
        let requiresAuth = UserDefaults.standard.object(forKey: "localCastRequireAuth") as? Bool ?? true
        if requiresAuth, try LocalCastPasswordStore.host.load() == nil {
            try setHostPassword(action: "Save and Start Hosting")
        }
        try await startHosting()
    }
}
