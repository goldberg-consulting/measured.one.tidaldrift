import Security
import SwiftUI

struct LoginRequest: Identifiable {
    let id = UUID()
    let target: ConnectionTarget
    let initialMode: ConnectionMode
    let initialPort: UInt16
    var replacingPassword = false
    let routeChoice: MobileLAN.RouteChoice
}

struct LoginDetails: Equatable {
    let mode: ConnectionMode
    let port: UInt16
    let username: String
    let password: String

    static func read(address: String, mode: ConnectionMode, port: UInt16) -> Self? {
        switch mode {
        case .metal:
            guard let password = Credentials.read(address), !password.isEmpty else { return nil }
            return Self(mode: mode, port: mode.defaultPort, username: "", password: password)
        case .screenSharing:
            guard let item = ScreenShareCredentials.read(address: address, port: port) else { return nil }
            return Self(mode: mode, port: port, username: item.username, password: item.password)
        }
    }

    static func forget(address: String, mode: ConnectionMode, port: UInt16) {
        switch mode {
        case .metal: Credentials.forget(address)
        case .screenSharing: ScreenShareCredentials.forget(address: address, port: port)
        }
    }

    static func exists(address: String, mode: ConnectionMode, port: UInt16) -> Bool {
        read(address: address, mode: mode, port: port) != nil
    }

    /// Lists which logins are stored for an address, including custom Screen
    /// Sharing ports that recents no longer mention. Nil means unknown.
    static func inventory(address: String, knownPorts: Set<UInt16>) -> Set<LoginEndpoint>? {
        // Mirrors ScreenShareCredentials' service and "address:port" accounts. Attributes only.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "TidalDrift.Mobile.ScreenSharing",
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        guard status == errSecSuccess || status == errSecItemNotFound else { return nil }
        var listed = Set<UInt16>()
        for item in items as? [[String: Any]] ?? [] {
            guard let account = item[kSecAttrAccount as String] as? String else { return nil }
            if account == address {
                listed.insert(ConnectionMode.screenSharing.defaultPort)
            } else if account.hasPrefix(address + ":"), let port = UInt16(account.dropFirst(address.count + 1)) {
                listed.insert(port)
            }
        }
        var found = Set(listed.map { LoginEndpoint(.screenSharing, port: $0) })
        for port in knownPorts.union([ConnectionMode.screenSharing.defaultPort]).subtracting(listed)
        where exists(address: address, mode: .screenSharing, port: port) {
            return nil
        }
        if exists(address: address, mode: .metal, port: ConnectionMode.metal.defaultPort) {
            found.insert(LoginEndpoint(.metal))
        }
        return found
    }
}

struct LoginView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("rememberLogin") private var remember = false
    private enum Field { case username, password }
    @FocusState private var focus: Field?

    let request: LoginRequest
    let connect: (LoginDetails, Bool, String?) -> Void
    @State private var mode: ConnectionMode
    @State private var portText: String
    @State private var username = ""
    @State private var password = ""
    @State private var stored = false
    @State private var blocked = false
    @State private var moveFrom: String?
    @State private var confirmMove = false

    init(request: LoginRequest, connect: @escaping (LoginDetails, Bool, String?) -> Void) {
        self.request = request
        self.connect = connect
        _mode = State(initialValue: request.initialMode)
        _portText = State(initialValue: String(request.initialPort))
    }

    private var address: String { request.target.mac.address }
    private var port: UInt16? {
        if mode == .metal { return mode.defaultPort }
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return mode.defaultPort }
        guard let value = UInt16(trimmed), value > 0 else { return nil }
        return value
    }

    private func loadLogin(focusField: Bool) {
        // A port or protocol change must never carry a previous endpoint's secret.
        username = ""
        password = ""
        stored = false
        blocked = false
        moveFrom = nil
        guard let port else { return }
        let target = request.target
        let rejected = request.replacingPassword && request.initialMode == mode
            && (mode == .metal || port == request.initialPort)
        if target.canReuse(mode: mode, port: port), let login = LoginDetails.read(address: address, mode: mode, port: port) {
            stored = true
            username = login.username
            if !rejected { password = login.password }
        } else if case .confirmMove = target.access, !rejected,
                  let source = target.moveSource(
                    mode: mode, port: port,
                    destinationOccupied: LoginDetails.read(address: address, mode: mode, port: port) != nil
                  ), LoginDetails.read(address: source, mode: mode, port: port) != nil {
            moveFrom = source
        } else if target.access == .currentAddress || target.access == .manualOnly,
                  !target.canReuse(mode: mode, port: port) {
            // Only note that a login exists so it can be forgotten. Never fill it in.
            blocked = LoginDetails.exists(address: address, mode: mode, port: port)
        }
        if focusField {
            if mode == .screenSharing && username.isEmpty && password.isEmpty {
                focus = .username
            } else {
                focus = password.isEmpty ? .password : nil
            }
        }
    }

    private func submit() {
        guard let port, mode != .metal || !password.isEmpty else { return }
        connect(LoginDetails(mode: mode, port: port, username: username, password: password), remember, nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Connection", selection: $mode) {
                        ForEach(ConnectionMode.allCases) { item in Text(item.title).tag(item) }
                    }
                    .pickerStyle(.segmented)
                    Text(address).monospacedDigit()
                    if let route = request.routeChoice.route(for: address), route.kind == .vpn {
                        Label("Routing via VPN (\(route.source))", systemImage: "network.badge.shield.half.filled")
                            .font(.footnote).foregroundStyle(.teal)
                    }
                    if case let .confirmMove(previous) = request.target.access {
                        Text("Address changed from \(previous) to \(address). Verify the new address on your Mac.")
                        if moveFrom != nil {
                            Button("Use saved \(mode.title) login…") { confirmMove = true }
                        }
                    } else if stored, request.target.needsConfirmation(mode: mode) {
                        Text("TidalDrift couldn’t confirm that this is the same computer. Check the address before connecting.")
                    } else if request.target.access == .manualOnly || blocked {
                        Text("This address was used by another computer. Verify the address and enter a fresh login.")
                    }
                }
                Section {
                    if mode == .screenSharing {
                        TextField("macOS Username (optional for VNC)", text: $username)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                            .textContentType(.username).focused($focus, equals: .username)
                            .submitLabel(.next).onSubmit { focus = .password }
                    }
                    SecureField(mode == .metal ? "LocalCast password" : "Password", text: $password)
                        .textContentType(.password).focused($focus, equals: .password)
                        .submitLabel(.go).onSubmit(submit)
                    Toggle("Remember in Keychain", isOn: $remember)
                    if stored || blocked, let port {
                        Button("Forget saved login", role: .destructive) {
                            LoginDetails.forget(address: address, mode: mode, port: port)
                            remember = false
                            loadLogin(focusField: true)
                        }
                    }
                } footer: {
                    if mode == .metal {
                        Text("On your Mac, open the TidalDrift menu → Set Host Password. If hosting is on, choose Change Host Password.")
                    } else {
                        Text("Use your Mac’s account username and password. For password-only VNC servers, leave Username blank.")
                    }
                }
                if mode == .screenSharing {
                    DisclosureGroup("Advanced") {
                        LabeledContent("Port") {
                            TextField("5900", text: $portText)
                                .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                                .monospacedDigit().frame(maxWidth: 100)
                        }
                        if port == nil { Text("Enter a port from 1 to 65535.") }
                    }
                }
                Button("Connect via \(mode.title)", action: submit)
                    .disabled(port == nil || (mode == .metal && password.isEmpty))
            }
            .navigationTitle(request.target.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear { loadLogin(focusField: true) }
            .onChange(of: mode) { loadLogin(focusField: true) }
            .onChange(of: portText) { loadLogin(focusField: false) }
            .alert("Move saved login?", isPresented: $confirmMove, presenting: moveFrom) { source in
                Button("Move and Connect") {
                    guard let port, source == moveFrom,
                          request.target.moveSource(
                            mode: mode, port: port,
                            destinationOccupied: LoginDetails.read(address: address, mode: mode, port: port) != nil
                          ) == source,
                          let login = LoginDetails.read(address: source, mode: mode, port: port) else { return }
                    connect(login, true, source)
                }
                Button("Cancel", role: .cancel) {}
            } message: { source in
                Text("Only continue if you verified this Mac. This sends the saved \(mode.title) login from \(source) to \(address) and moves it in Keychain after connecting.")
            }
        }
    }
}
