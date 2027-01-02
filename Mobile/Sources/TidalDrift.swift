import SwiftUI

private enum TidalDriftLinks {
    static let repository = URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift")
    static let documentation = URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/blob/main/docs/GETTING_STARTED.md")
    static let macReleases = URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest")
    static let support = URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/issues")
}

private struct LoginRequest: Identifiable {
    let id = UUID()
    let mac: Discovery.Mac
    let initialMode: ConnectionMode
    let initialPort: UInt16
    var replacingPassword = false
}

@main
struct TidalDriftMobile: App {
    var body: some Scene {
        WindowGroup { Home().tint(.teal) }
    }
}

private struct Home: View {
    @Environment(\.scenePhase) var phase
    @StateObject private var discovery = Discovery()
    @State private var loginRequest: LoginRequest?
    @State private var stream: RemoteSession?
    @State private var manual = ""
    @State private var manualMode: ConnectionMode = .metal
    @State private var query = ""
    @State private var sharing = false
    @State private var showingHelp = false
    @State private var setup: Discovery.Mac?
    @State private var recentHosts: [SavedHost] = []

    private var trimmedManual: String {
        manual.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedManual: (host: String, port: UInt16)? {
        if manualMode == .metal {
            guard MobileLAN.isValidIPv4(trimmedManual) else { return nil }
            return (trimmedManual, ConnectionMode.metal.defaultPort)
        }
        return MobileLAN.parseHostPort(trimmedManual, defaultPort: ConnectionMode.screenSharing.defaultPort)
    }

    private var manualRoute: MobileLAN.Route? {
        guard let parsed = parsedManual else { return nil }
        return MobileLAN.route(for: parsed.host)
    }

    private var computers: [Discovery.Mac] {
        var entries = discovery.hosts
        for saved in recentHosts {
            let alreadyListed = entries.contains { $0.address == saved.address || $0.allAddresses.contains(saved.address) }
            if !alreadyListed && MobileLAN.route(for: saved.address) != nil {
                entries.append(
                    Discovery.Mac(
                        name: saved.name,
                        address: saved.address,
                        ready: saved.mode != .screenSharing,
                        screenSharingReady: saved.mode == .screenSharing,
                        screenSharingPort: saved.port ?? 5900
                    )
                )
            }
        }
        return entries.filter { $0.matches(query) }
    }
    @AppStorage("lastMetalAddress") private var last = ""

    private func reloadRecentHosts() {
        recentHosts = SavedHosts.load(legacyLast: last)
    }

    private func openLogin(
        for mac: Discovery.Mac, mode: ConnectionMode, port: UInt16? = nil, replacingPassword: Bool = false
    ) {
        let resolvedPort = port ?? mac.screenSharingPort
        loginRequest = LoginRequest(
            mac: mac, initialMode: mode, initialPort: resolvedPort, replacingPassword: replacingPassword
        )
    }

    private func fallbackToScreenSharing(from failedSession: RemoteSession) {
        let address = failedSession.address
        let hostName = failedSession.hostName
        let matched = discovery.hosts.first { $0.address == address || $0.allAddresses.contains(address) }
        let saved = recentHosts.first { $0.address == address }
        let rfbPort = matched?.screenSharingPort ?? saved?.port ?? 5900

        failedSession.stop()
        stream = nil
        reloadRecentHosts()

        if let stored = ScreenShareCredentials.read(address: address, port: rfbPort) {
            stream = RFBStream(
                address: address,
                port: rfbPort,
                hostName: hostName,
                username: stored.username,
                password: stored.password,
                remember: true
            )
        } else {
            let targetMac = matched ?? Discovery.Mac(
                name: hostName,
                address: address,
                ready: false,
                screenSharingReady: true,
                screenSharingPort: rfbPort
            )
            DispatchQueue.main.async {
                openLogin(for: targetMac, mode: .screenSharing, port: rfbPort)
            }
        }
    }

    var body: some View {
        Group {
            if let stream {
                Viewer(
                    stream: stream,
                    onFallbackToScreenSharing: stream.mode == .metal ? {
                        fallbackToScreenSharing(from: stream)
                    } : nil,
                    onChangePassword: { reopenLogin(after: stream) }
                ) {
                    stream.stop()
                    self.stream = nil
                    reloadRecentHosts()
                }
            } else {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            Label("METAL & SCREEN SHARING", systemImage: "water.waves")
                                .font(.caption.bold()).tracking(1.5).foregroundStyle(.teal)
                            Button { sharing = true } label: {
                                Label("Share My Screen", systemImage: "rectangle.on.rectangle")
                            }.buttonStyle(.borderedProminent)
                            Text("Local computers").font(.largeTitle.bold())
                            if case .suggestLocalNetworkSetting(let vpn, _) = Discovery.vpnBannerState(
                                vpnAddress: discovery.vpnAddress,
                                hasLAN: discovery.hasLAN,
                                hasLocalMacs: !discovery.hosts.isEmpty
                            ) {
                                vpnBanner(address: vpn)
                            }
                            TextField("Search by name, IP or service", text: $query)
                                .textFieldStyle(.roundedBorder).autocorrectionDisabled().textInputAutocapitalization(.never)
                            if !query.isEmpty && computers.isEmpty { Text("No matches").foregroundStyle(.secondary) }
                            if !computers.isEmpty {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 265), spacing: 14)], spacing: 14) {
                                    ForEach(computers) { mac in card(mac) }
                                }
                            }
                            if let issue = discovery.issue {
                                Label(issue, systemImage: "exclamationmark.triangle")
                                    .font(.footnote).foregroundStyle(.orange)
                            } else if Discovery.shouldShowSetupCard(
                                discoveredHostCount: discovery.hosts.count,
                                hasIssue: discovery.issue != nil,
                                query: query
                            ) {
                                emptyStateSetupCard
                            }
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Connect by address").font(.headline)
                                Picker("Protocol", selection: $manualMode) {
                                    ForEach(ConnectionMode.allCases) { mode in
                                        Text(mode.title).tag(mode)
                                    }
                                }
                                .pickerStyle(.segmented)
                                HStack {
                                    TextField(
                                        manualMode == .metal ? "Mac’s local IPv4 address" : "IPv4 address (optional :5900)",
                                        text: $manual
                                    )
                                    .keyboardType(.numbersAndPunctuation)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                    .textFieldStyle(.roundedBorder)
                                    Button("Next") {
                                        guard let parsed = parsedManual else { return }
                                        let target = Discovery.Mac(
                                            name: "Mac",
                                            address: parsed.host,
                                            ready: manualMode == .metal,
                                            screenSharingReady: manualMode == .screenSharing,
                                            screenSharingPort: manualMode == .screenSharing ? parsed.port : 5900
                                        )
                                        openLogin(for: target, mode: manualMode, port: parsed.port)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(manualRoute == nil)
                                }
                                manualAddressFootnote
                            }
                        }.padding(24).frame(maxWidth: 860)
                    }
                    .background(Color(uiColor: .systemGroupedBackground))
                    .navigationTitle("TidalDrift").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Help & About", systemImage: "questionmark.circle") {
                                showingHelp = true
                            }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Refresh", systemImage: "arrow.clockwise") {
                                reloadRecentHosts()
                                discovery.search()
                            }
                        }
                    }
                    .onAppear {
                        reloadRecentHosts()
                        discovery.search()
                    }
                    .onDisappear { discovery.stop() }
                    .alert(
                        setup?.name ?? "Mac",
                        isPresented: Binding(get: { setup != nil }, set: { if !$0 { setup = nil } }),
                        presenting: setup
                    ) { mac in
                        Button("Try Screen Sharing (VNC)") {
                            setup = nil
                            DispatchQueue.main.async { openLogin(for: mac, mode: .screenSharing) }
                        }
                        Button("Try Metal Anyway") {
                            setup = nil
                            DispatchQueue.main.async { openLogin(for: mac, mode: .metal) }
                        }
                        Button("Cancel", role: .cancel) { setup = nil }
                    } message: { mac in
                        Text("Bonjour found " + mac.services.joined(separator: ", ") + ". Enable Metal Streaming Host in TidalDrift or turn on Screen Sharing in System Settings → General → Sharing.")
                    }
                    .sheet(isPresented: $sharing) { ShareScreen(discovery: discovery) }
                    .sheet(isPresented: $showingHelp) { HelpAboutSheet() }
                }
            }
        }
        .sheet(item: $loginRequest) { req in
            Login(
                mac: req.mac,
                route: MobileLAN.route(for: req.mac.address),
                initialMode: req.initialMode,
                initialPort: req.initialPort,
                replacingPassword: req.replacingPassword,
                connectMetal: { password, save in
                    loginRequest = nil
                    stream = Stream(
                        address: req.mac.address,
                        hostName: req.mac.name,
                        password: password,
                        remember: save
                    )
                },
                connectScreenSharing: { port, username, password, save in
                    loginRequest = nil
                    stream = RFBStream(
                        address: req.mac.address,
                        port: port,
                        hostName: req.mac.name,
                        username: username,
                        password: password,
                        remember: save
                    )
                }
            )
        }
        .onChange(of: phase) { _, next in
            if next == .background { stream?.stop(); stream = nil; loginRequest = nil; discovery.stop() }
            if next == .active && stream == nil {
                reloadRecentHosts()
                discovery.search()
            }
        }
        .privacySensitive()
    }

    private func reopenLogin(after session: RemoteSession) {
        let match = discovery.hosts.first { $0.address == session.address || $0.allAddresses.contains(session.address) }
        let target = Discovery.Mac(
            name: session.hostName,
            address: session.address,
            ready: session.mode == .metal,
            screenSharingReady: session.mode == .screenSharing || match?.screenSharingReady == true,
            screenSharingPort: session.mode == .screenSharing ? session.port : (match?.screenSharingPort ?? 5900)
        )
        session.stop()
        stream = nil
        reloadRecentHosts()
        openLogin(for: target, mode: session.mode, replacingPassword: true)
    }

    @ViewBuilder
    private var manualAddressFootnote: some View {
        if !trimmedManual.isEmpty {
            if let route = manualRoute, let parsed = parsedManual {
                let portNote = manualMode == .screenSharing ? " (TCP \(parsed.port))" : ""
                if route.kind == .vpn {
                    Text("Will connect via \(manualMode.title)\(portNote) over VPN (\(route.source)).")
                        .font(.footnote).foregroundStyle(.teal)
                } else {
                    Text("On your local subnet via \(route.source)\(portNote).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else if parsedManual == nil {
                Text(
                    manualMode == .metal
                        ? "Enter a valid IPv4 address (for example, 192.168.1.16)."
                        : "Enter an IPv4 address, optionally with :port (for example, 192.168.1.16 or 192.168.1.16:5900)."
                )
                .font(.footnote).foregroundStyle(.orange)
            } else if let parsed = parsedManual, !MobileLAN.isPrivateRoutable(parsed.host) {
                Text("Only private LAN or VPN IPv4 addresses are allowed.")
                    .font(.footnote).foregroundStyle(.orange)
            } else {
                Text("That address is on a different subnet. Join the same Wi-Fi subnet or connect WiFiman VPN.")
                    .font(.footnote).foregroundStyle(.orange)
            }
        } else if let vpn = discovery.vpnAddress {
            Text("VPN active (\(vpn)). Enter your Mac’s home LAN IPv4 address.")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            Text("Connect on the same Wi-Fi subnet or over WiFiman VPN.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func vpnBanner(address: String) -> some View {
        VPNBanner(address: address)
    }

    private var emptyStateSetupCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "macbook")
                    .font(.title2)
                    .foregroundStyle(.teal)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("No Macs found on this network yet")
                        .font(.headline)
                    Text("Join the same Wi-Fi network as your Mac, then enable either option below.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                setupStepRow(
                    icon: "display",
                    title: "Built-in macOS Screen Sharing",
                    detail: "No extra Mac app needed. On your Mac, open System Settings → General → Sharing and turn on Screen Sharing."
                )
                setupStepRow(
                    icon: "water.waves",
                    title: "TidalDrift for Mac (Metal Streaming)",
                    detail: "Install TidalDrift on your Mac, set a host password, and turn on Metal Streaming Host for low-latency streaming and Receive Screen."
                )
                setupStepRow(
                    icon: "network",
                    title: "Connect by IP address",
                    detail: "Enter your Mac’s local IPv4 address under Connect by address below if Bonjour discovery isn’t available."
                )
            }

            Divider()

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    setupCardActions
                }
                VStack(alignment: .leading, spacing: 10) {
                    setupCardActions
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder
    private var setupCardActions: some View {
        Button {
            showingHelp = true
        } label: {
            Label("Setup Guide & About", systemImage: "questionmark.circle")
                .font(.subheadline.weight(.medium))
        }
        if let releasesURL = TidalDriftLinks.macReleases {
            Link(destination: releasesURL) {
                Label("Get Mac App", systemImage: "arrow.down.circle")
                    .font(.subheadline.weight(.medium))
            }
        }
    }

    private func setupStepRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(.teal)
                .frame(width: 22, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func cardStatus(_ mac: Discovery.Mac, viaVPN: Bool) -> (text: String, highlighted: Bool) {
        let suffix = viaVPN ? " · VPN" : ""
        if mac.services.isEmpty {
            if mac.screenSharingReady {
                return ("Recent · Screen Sharing\(suffix)", true)
            }
            return (viaVPN ? "Connect via VPN" : "Recent Mac", true)
        }
        if mac.ready && mac.screenSharingReady {
            return ("Metal & Screen Sharing\(suffix)", true)
        }
        if mac.ready {
            return ("Metal available\(suffix)", true)
        }
        if mac.screenSharingReady {
            return ("Screen Sharing available\(suffix)", true)
        }
        return ("Metal & Screen Sharing not advertised", false)
    }

    func card(_ mac: Discovery.Mac) -> some View {
        let viaVPN = MobileLAN.route(for: mac.address)?.kind == .vpn
        let badge = cardStatus(mac, viaVPN: viaVPN)
        let connectable = mac.isConnectable || mac.services.isEmpty
        return Button {
            if mac.ready {
                openLogin(for: mac, mode: .metal)
            } else if mac.screenSharingReady {
                openLogin(for: mac, mode: .screenSharing)
            } else if mac.services.isEmpty {
                openLogin(for: mac, mode: .metal)
            } else {
                setup = mac
            }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: mac.ready ? "desktopcomputer" : (mac.screenSharingReady ? "display" : "desktopcomputer"))
                    .font(.title)
                    .foregroundStyle(connectable ? .teal : .secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Text(mac.name).font(.headline).lineLimit(1)
                    Text(mac.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                    if !mac.services.isEmpty {
                        Text(mac.services.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(badge.text)
                        .font(.caption.bold())
                        .foregroundStyle(badge.highlighted ? Color.teal : Color.secondary)
                }
                Spacer()
                Image(systemName: connectable ? "chevron.right" : "info.circle").foregroundStyle(.secondary)
            }.padding(18).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !mac.services.isEmpty && MobileLAN.hasOverlappingLANRoute(for: mac.address) {
                if !MobileLAN.prefersLAN(for: mac.address) {
                    Button {
                        MobileLAN.setPreferLAN(true, for: mac.address)
                        discovery.reEvaluateRoutes()
                        let mode: ConnectionMode = mac.ready ? .metal : (mac.screenSharingReady ? .screenSharing : .metal)
                        openLogin(for: mac, mode: mode)
                    } label: {
                        Label("Connect over Wi-Fi", systemImage: "wifi")
                    }
                } else {
                    Button {
                        MobileLAN.setPreferLAN(false, for: mac.address)
                        discovery.reEvaluateRoutes()
                    } label: {
                        Label("Use Default VPN Route", systemImage: "network.badge.shield.half.filled")
                    }
                }
            }
            Button {
                openLogin(for: mac, mode: .metal)
            } label: {
                Label("Connect via Metal", systemImage: ConnectionMode.metal.systemImage)
            }
            Button {
                openLogin(for: mac, mode: .screenSharing)
            } label: {
                Label("Connect via Screen Sharing (VNC)", systemImage: ConnectionMode.screenSharing.systemImage)
            }
        }
    }
}

private struct HelpAboutSheet: View {
    @Environment(\.dismiss) private var dismiss

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Quick Setup") {
                    setupItem(
                        icon: "display",
                        title: "Built-in macOS Screen Sharing",
                        detail: "No Mac app required. On your Mac, open System Settings → General → Sharing, turn on Screen Sharing, then select your Mac and sign in with your macOS username and password."
                    )
                    setupItem(
                        icon: "water.waves",
                        title: "TidalDrift for Mac (Metal Streaming)",
                        detail: "Open TidalDrift on your Mac, choose Set Host Password from the menu bar, and enable Metal Streaming Host. Choose Receive iPhone or iPad Screen to mirror this device to your Mac."
                    )
                    setupItem(
                        icon: "network",
                        title: "Connect by IPv4 Address",
                        detail: "If your Mac doesn’t appear automatically (such as over a private LAN VPN), pick Metal or Screen Sharing under Connect by address and enter your Mac’s private IPv4 address."
                    )
                }

                Section("Privacy & Local Network") {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "lock.shield")
                            .font(.body)
                            .foregroundStyle(.teal)
                            .frame(width: 22, alignment: .center)
                            .accessibilityHidden(true)
                        Text("TidalDrift discovers Macs using local Bonjour (mDNS) on your Wi-Fi network only. All streaming stays directly on your local network or private VPN, no analytics or telemetry are collected, and saved credentials remain in this device’s Keychain.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Resources") {
                    if let repoURL = TidalDriftLinks.repository {
                        Link(destination: repoURL) {
                            Label("GitHub Repository", systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                    }
                    if let docsURL = TidalDriftLinks.documentation {
                        Link(destination: docsURL) {
                            Label("Documentation & Setup Guide", systemImage: "book")
                        }
                    }
                    if let releasesURL = TidalDriftLinks.macReleases {
                        Link(destination: releasesURL) {
                            Label("Download TidalDrift for Mac", systemImage: "arrow.down.circle")
                        }
                    }
                    if let supportURL = TidalDriftLinks.support {
                        Link(destination: supportURL) {
                            Label("Support & Issues", systemImage: "lifebuoy")
                        }
                    }
                }

                Section("About") {
                    LabeledContent("App", value: "TidalDrift Mobile")
                    LabeledContent("Version", value: appVersion)
                    LabeledContent("License", value: "MIT Open Source")
                }
            }
            .navigationTitle("Help & About")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func setupItem(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(.teal)
                .frame(width: 22, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct Login: View {
    @Environment(\.dismiss) var dismiss
    let mac: Discovery.Mac
    let route: MobileLAN.Route?
    let initialMode: ConnectionMode
    let initialPort: UInt16
    let replacingPassword: Bool
    let connectMetal: (String, Bool) -> Void
    let connectScreenSharing: (UInt16, String, String, Bool) -> Void

    @State private var mode: ConnectionMode
    @State private var metalPassword = ""
    @State private var metalSave = false
    @State private var metalStored = false

    @State private var vncPortText: String
    @State private var vncUsername = ""
    @State private var vncPassword = ""
    @State private var vncSave = false
    @State private var vncStored = false

    init(
        mac: Discovery.Mac,
        route: MobileLAN.Route?,
        initialMode: ConnectionMode,
        initialPort: UInt16,
        replacingPassword: Bool = false,
        connectMetal: @escaping (String, Bool) -> Void,
        connectScreenSharing: @escaping (UInt16, String, String, Bool) -> Void
    ) {
        self.mac = mac
        self.route = route
        self.initialMode = initialMode
        self.initialPort = initialPort
        self.replacingPassword = replacingPassword
        self.connectMetal = connectMetal
        self.connectScreenSharing = connectScreenSharing
        _mode = State(initialValue: initialMode)
        _vncPortText = State(initialValue: String(initialPort))
    }

    private var resolvedVNCPort: UInt16? {
        let trimmed = vncPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 5900 }
        guard let value = UInt16(trimmed), value >= 1 else { return nil }
        return value
    }

    private func loadMetalCredentials() {
        if let item = Credentials.read(mac.address) {
            metalPassword = replacingPassword && initialMode == .metal ? "" : item
            metalStored = true
            metalSave = true
        } else {
            metalStored = false
        }
    }

    private func loadScreenShareCredentials(port: UInt16) {
        if let item = ScreenShareCredentials.read(address: mac.address, port: port) {
            vncUsername = item.username
            vncPassword = replacingPassword && initialMode == .screenSharing && port == initialPort ? "" : item.password
            vncStored = true
            vncSave = true
        } else {
            vncStored = false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Connection", selection: $mode) {
                        ForEach(ConnectionMode.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    Label(mac.name, systemImage: mode == .metal ? "lock.shield" : "display")
                    Text(mac.address).monospacedDigit()
                    if let route, route.kind == .vpn {
                        Label("Routing via VPN (\(route.source))", systemImage: "network.badge.shield.half.filled")
                            .font(.footnote).foregroundStyle(.teal)
                    }
                }

                if mode == .metal {
                    Section {
                        SecureField("Metal Streaming password", text: $metalPassword)
                            .textContentType(.password)
                        Toggle("Remember in Keychain", isOn: $metalSave)
                        if metalStored {
                            Button("Forget saved password", role: .destructive) {
                                Credentials.forget(mac.address)
                                metalStored = false
                                metalPassword = ""
                                metalSave = false
                            }
                        }
                    } footer: {
                        Text("Verify the address on your Mac. On your Mac, open the TidalDrift menu → Set Host Password. If hosting is on, choose Change Host Password.")
                    }
                    Button("Connect via Metal") {
                        connectMetal(metalPassword, metalSave)
                    }
                    .disabled(metalPassword.isEmpty)
                } else {
                    Section {
                        HStack {
                            Text("Port")
                            Spacer()
                            TextField("5900", text: $vncPortText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .monospacedDigit()
                                .frame(maxWidth: 100)
                        }
                        TextField("macOS Username (blank for VNC password)", text: $vncUsername)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .textContentType(.username)
                        SecureField("Password", text: $vncPassword)
                            .textContentType(.password)
                        Toggle("Remember in Keychain", isOn: $vncSave)
                        if vncStored, let port = resolvedVNCPort {
                            Button("Forget saved Screen Sharing login", role: .destructive) {
                                ScreenShareCredentials.forget(address: mac.address, port: port)
                                vncStored = false
                                vncUsername = ""
                                vncPassword = ""
                                vncSave = false
                            }
                        }
                    } footer: {
                        Text("For macOS Screen Sharing, enter your Mac’s account username and password. For password-only VNC servers (such as Raspberry Pi or Linux), leave Username blank.")
                    }
                    Button("Connect via Screen Sharing") {
                        guard let port = resolvedVNCPort else { return }
                        connectScreenSharing(port, vncUsername, vncPassword, vncSave)
                    }
                    .disabled(resolvedVNCPort == nil)
                }
            }
            .navigationTitle("Connect to Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear {
                loadMetalCredentials()
                loadScreenShareCredentials(port: resolvedVNCPort ?? initialPort)
            }
            .onChange(of: vncPortText) { _, _ in
                if let port = resolvedVNCPort {
                    loadScreenShareCredentials(port: port)
                }
            }
        }
    }
}
