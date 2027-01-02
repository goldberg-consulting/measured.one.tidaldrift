import SwiftUI

private enum TidalDriftLinks {
    static let repository = URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift")
    static let documentation = URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/blob/main/docs/GETTING_STARTED.md")
    static let macReleases = URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest")
    static let support = URL(string: "https://github.com/goldberg-consulting/measured.one.tidaldrift/issues")
}

/// Keep the original endpoint and peer hint through fallback and password changes.
private struct ActiveConnection {
    let target: ConnectionTarget
    let stream: RemoteSession
    let savingLogin: Bool
    let loginPeers: LoginPeers.Update
    let confirmedMoveFrom: String?

    func didConnect() {
        // A manual connection alone never transfers the previous login's
        // peer association. Only update the exact endpoint the stream saved.
        let saved = savingLogin && stream.warning == nil
            && LoginDetails.exists(address: stream.address, mode: stream.mode, port: stream.port)
        loginPeers.apply(saved: saved)
        // The stream saves only after authentication. Keep the old item on any
        // failure, including a failed Keychain write or a concurrently changed login.
        guard let source = confirmedMoveFrom,
              let old = LoginDetails.read(address: source, mode: stream.mode, port: stream.port),
              old == LoginDetails.read(address: stream.address, mode: stream.mode, port: stream.port) else { return }
        LoginDetails.forget(address: source, mode: stream.mode, port: stream.port)
    }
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
    @State private var connection: ActiveConnection?
    @State private var manual = ""
    @State private var manualMode: ConnectionMode = .metal
    @State private var manualSubmitted = false
    @State private var query = ""
    @State private var refreshSnapshot: [Discovery.Mac] = []
    @State private var refreshTask: Task<Void, Never>?
    @State private var sharing = false
    @State private var showingHelp = false
    @State private var setup: Discovery.Mac?
    @State private var recentHosts: [SavedHost] = []
    @State private var renaming: ConnectionTarget?
    @State private var nickname = ""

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
        SavedHosts.cards(discovered: discovery.hosts + refreshSnapshot, recents: recentHosts) {
            MobileLAN.route(for: $0) != nil
        }
    }
    @AppStorage("lastMetalAddress") private var last = ""

    private func reloadRecentHosts() {
        recentHosts = SavedHosts.load(legacyLast: last)
    }

    // Discovery.search clears its results synchronously. Let new results replace
    // matching cards immediately and expire unmatched cards after a short scan.
    @discardableResult
    private func refresh() -> Task<Void, Never> {
        if let refreshTask { return refreshTask }
        reloadRecentHosts()
        refreshSnapshot = discovery.hosts
        discovery.search()
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            refreshSnapshot = []
            refreshTask = nil
        }
        refreshTask = task
        return task
    }

    private func submitAddress() {
        manualSubmitted = true
        guard let parsed = parsedManual, manualRoute != nil else { return }
        let mac = discovery.hosts.first { $0.address == parsed.host } ?? Discovery.Mac(
            name: "Mac", address: parsed.host, ready: manualMode == .metal,
            screenSharingReady: manualMode == .screenSharing
        )
        openLogin(for: mac, mode: manualMode, port: manualMode == .screenSharing ? parsed.port : nil)
    }

    private func openLogin(
        for mac: Discovery.Mac, mode: ConnectionMode, port: UInt16? = nil, routeChoice: MobileLAN.RouteChoice = .automatic
    ) {
        let target = ConnectionTarget(mac, recents: recentHosts)
        loginRequest = LoginRequest(
            target: target, initialMode: mode, initialPort: port ?? target.screenSharingPort,
            routeChoice: routeChoice
        )
    }

    private func connect(_ target: ConnectionTarget, login: LoginDetails, remember: Bool, moveFrom: String? = nil, routeChoice: MobileLAN.RouteChoice) {
        let mac = target.mac
        let stream: RemoteSession
        switch login.mode {
        case .metal:
            stream = Stream(address: mac.address, hostName: mac.name, password: login.password, remember: remember, routeChoice: routeChoice)
        case .screenSharing:
            stream = RFBStream(
                address: mac.address, port: login.port, hostName: mac.name,
                username: login.username, password: login.password, remember: remember,
                routeChoice: routeChoice
            )
        }
        loginRequest = nil
        connection = ActiveConnection(
            target: target, stream: stream,
            savingLogin: remember && (!login.username.isEmpty || !login.password.isEmpty),
            loginPeers: LoginPeers.update(
                for: target, mode: login.mode, port: login.port,
                recents: SavedHosts.load(), inventory: LoginDetails.inventory
            ),
            confirmedMoveFrom: moveFrom
        )
    }

    private func start(_ target: ConnectionTarget, mode: ConnectionMode? = nil, routeChoice: MobileLAN.RouteChoice) {
        let mac = target.mac
        let login = target.directLogin(mode: mode) {
            LoginDetails.read(address: mac.address, mode: $0, port: target.screenSharingPort)
        }
        if let login {
            connect(target, login: login, remember: false, routeChoice: routeChoice)
        } else if mode == nil && !mac.isConnectable && !mac.services.isEmpty && target.saved == nil {
            setup = mac
        } else {
            loginRequest = LoginRequest(
                target: target, initialMode: mode ?? target.preferredMode, initialPort: target.screenSharingPort,
                routeChoice: routeChoice
            )
        }
    }

    private func close(_ session: RemoteSession) {
        session.stop()
        connection = nil
        reloadRecentHosts()
    }

    var body: some View {
        Group {
            if let connection {
                let stream = connection.stream
                Viewer(
                    stream: stream,
                    onFallbackToScreenSharing: stream.mode == .metal ? {
                        close(stream)
                        start(connection.target, mode: .screenSharing, routeChoice: stream.routeChoice)
                    } : nil,
                    onChangePassword: {
                        close(stream)
                        loginRequest = LoginRequest(
                            target: connection.target, initialMode: stream.mode,
                            initialPort: stream.mode == .screenSharing ? stream.port : connection.target.screenSharingPort,
                            replacingPassword: true,
                            routeChoice: stream.routeChoice
                        )
                    },
                    peerId: connection.target.mac.peerId
                ) {
                    close(stream)
                }
                .onReceive(stream.$live.first(where: { $0 })) { _ in connection.didConnect() }
                .id(ObjectIdentifier(stream))
            } else {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            Label("LOCALCAST & SCREEN SHARING", systemImage: "water.waves")
                                .font(.caption.bold()).tracking(1.5).foregroundStyle(.teal)
                            Text("Local computers").font(.largeTitle.bold())
                            if case .suggestLocalNetworkSetting(let vpn, _) = Discovery.vpnBannerState(
                                vpnAddress: discovery.vpnAddress,
                                hasLAN: discovery.hasLAN,
                                hasLocalMacs: !discovery.hosts.isEmpty || !refreshSnapshot.isEmpty
                            ) {
                                vpnBanner(address: vpn)
                            }
                            computerGrid
                            if let issue = discovery.issue {
                                Label(issue.replacingOccurrences(of: "Metal", with: "LocalCast"), systemImage: "exclamationmark.triangle")
                                    .font(.footnote).foregroundStyle(.orange)
                            } else if Discovery.shouldShowSetupCard(
                                discoveredHostCount: discovery.hosts.count,
                                hasIssue: discovery.issue != nil,
                                query: query
                            ) {
                                if refreshSnapshot.isEmpty { emptyStateSetupCard }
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
                                    .submitLabel(.next).onSubmit(submitAddress)
                                    .onChange(of: manual) { manualSubmitted = false }
                                    .onChange(of: manualMode) { manualSubmitted = false }
                                    Button("Next", action: submitAddress)
                                        .buttonStyle(.borderedProminent)
                                }
                                manualAddressFootnote
                            }
                        }.padding(24).frame(maxWidth: 860)
                    }
                    .refreshable { await refresh().value }
                    .background(Color(uiColor: .systemGroupedBackground))
                    .navigationTitle("TidalDrift").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Help & About", systemImage: "questionmark.circle") {
                                showingHelp = true
                            }
                        }
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            Button("Share My Screen", systemImage: "rectangle.on.rectangle") {
                                sharing = true
                            }
                            Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                        }
                    }
                    .onAppear {
                        reloadRecentHosts()
                        discovery.search()
                    }
                    .onDisappear {
                        refreshTask?.cancel()
                        refreshTask = nil
                        refreshSnapshot = []
                        discovery.stop()
                    }
                    .alert(
                        "Rename computer",
                        isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
                        presenting: renaming
                    ) { target in
                        TextField("Name", text: $nickname)
                        Button("Save") {
                            let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                            SavedHosts.edit(target) { $0.nickname = trimmed.isEmpty ? nil : trimmed }
                            reloadRecentHosts()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: { _ in Text("Leave blank to use the computer’s name.") }
                    .alert(
                        setup?.name ?? "Mac",
                        isPresented: Binding(get: { setup != nil }, set: { if !$0 { setup = nil } }),
                        presenting: setup
                    ) { mac in
                        Button("Try Screen Sharing (VNC)") {
                            setup = nil
                            DispatchQueue.main.async { openLogin(for: mac, mode: .screenSharing) }
                        }
                        Button("Try LocalCast Anyway") {
                            setup = nil
                            DispatchQueue.main.async { openLogin(for: mac, mode: .metal) }
                        }
                        Button("Cancel", role: .cancel) { setup = nil }
                    } message: { mac in
                        Text("Bonjour found " + mac.services.joined(separator: ", ") + ". Enable LocalCast Host in TidalDrift or turn on Screen Sharing in System Settings → General → Sharing.")
                    }
                    .sheet(isPresented: $sharing) { ShareScreen(discovery: discovery) }
                    .sheet(isPresented: $showingHelp) { HelpAboutSheet() }
                }
            }
        }
        .sheet(item: $loginRequest) { req in
            LoginView(request: req) { login, remember, source in
                connect(req.target, login: login, remember: remember, moveFrom: source, routeChoice: req.routeChoice)
            }
        }
        // Owned here because a replaced viewer's onDisappear runs after its successor appears.
        .onChange(of: connection != nil) { _, active in
            UIApplication.shared.isIdleTimerDisabled = active
        }
        .onChange(of: phase) { _, next in
            if next == .background { connection?.stream.stop(); connection = nil; loginRequest = nil; discovery.stop() }
            if next == .active && connection == nil {
                reloadRecentHosts()
                discovery.search()
            }
        }
        .privacySensitive()
    }

    @ViewBuilder
    private var computerGrid: some View {
        let all = computers
        let searchable = all.count > 5
        let matches = searchable ? all.filter { $0.matches(query) } : all
        if searchable {
            TextField("Search by name, IP or service", text: $query)
                .textFieldStyle(.roundedBorder).autocorrectionDisabled().textInputAutocapitalization(.never)
                .onDisappear { query = "" }
            if matches.isEmpty { Text("No matches").foregroundStyle(.secondary) }
        }
        if !matches.isEmpty {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 265), spacing: 14)], spacing: 14) {
                ForEach(matches) { mac in card(mac) }
            }
        }
    }

    @ViewBuilder
    private var manualAddressFootnote: some View {
        if manualSubmitted {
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
                    title: "TidalDrift for Mac (LocalCast)",
                    detail: "Install TidalDrift on your Mac, set a host password, and turn on LocalCast Host for low-latency streaming. To mirror this device instead, choose Receive iPhone or iPad Screen on the Mac."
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
            ShareLink(item: releasesURL) {
                Label("Share Mac App Link", systemImage: "square.and.arrow.up")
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
            return ("LocalCast & Screen Sharing\(suffix)", true)
        }
        if mac.ready {
            return ("LocalCast available\(suffix)", true)
        }
        if mac.screenSharingReady {
            return ("Screen Sharing available\(suffix)", true)
        }
        return ("LocalCast & Screen Sharing not advertised", false)
    }

    func card(_ mac: Discovery.Mac) -> some View {
        let target = ConnectionTarget(mac, recents: recentHosts)
        let pinned = target.saved?.pinned == true
        let viaVPN = MobileLAN.route(for: mac.address)?.kind == .vpn
        let badge = cardStatus(mac, viaVPN: viaVPN)
        let connectable = mac.isConnectable || mac.services.isEmpty || target.saved != nil
        return Button {
            start(target, routeChoice: .automatic)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: mac.ready ? "desktopcomputer" : (mac.screenSharingReady ? "display" : "desktopcomputer"))
                    .font(.title)
                    .foregroundStyle(connectable ? .teal : .secondary)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        if pinned { Image(systemName: "pin.fill").accessibilityLabel("Pinned") }
                        Text(target.name).font(.headline).lineLimit(1)
                    }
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
            Button("Connection options", systemImage: "slider.horizontal.3") {
                openLogin(for: mac, mode: target.preferredMode)
            }
            if target.access != .manualOnly {
                Button("Rename", systemImage: "pencil") {
                    nickname = target.name
                    renaming = target
                }
                Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                    SavedHosts.edit(target) { $0.pinned = !pinned }
                    reloadRecentHosts()
                }
            }
            Divider()
            if !mac.services.isEmpty && MobileLAN.hasOverlappingLANRoute(for: mac.address) {
                Button {
                    openLogin(for: mac, mode: target.preferredMode, routeChoice: .overWiFi(for: mac.address))
                } label: {
                    Label("Connect over Wi-Fi", systemImage: "wifi")
                }
            }
            Button {
                openLogin(for: mac, mode: .metal)
            } label: {
                Label("Connect via LocalCast", systemImage: ConnectionMode.metal.systemImage)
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
                        title: "TidalDrift for Mac (LocalCast)",
                        detail: "Open TidalDrift on your Mac, choose Set Host Password from the menu bar, and enable LocalCast Host. Choose Receive iPhone or iPad Screen to mirror this device to your Mac."
                    )
                    setupItem(
                        icon: "network",
                        title: "Connect by IPv4 Address",
                        detail: "If your Mac doesn’t appear automatically (such as over a private LAN VPN), pick LocalCast or Screen Sharing under Connect by address and enter your Mac’s private IPv4 address."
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
                        ShareLink(item: releasesURL) {
                            Label("Share Mac App Link", systemImage: "square.and.arrow.up")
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
