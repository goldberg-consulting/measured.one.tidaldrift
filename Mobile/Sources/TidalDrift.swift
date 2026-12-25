import SwiftUI

struct SavedHost: Codable, Equatable {
    let name: String
    let address: String
}

enum SavedHosts {
    private static let key = "recentMetalHosts.v1"
    private static let limit = 5

    static func load(defaults: UserDefaults = .standard, legacyLast: String = "") -> [SavedHost] {
        var result: [SavedHost] = []
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([SavedHost].self, from: data) {
            result = decoded
        }
        let trimmedLast = legacyLast.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLast.isEmpty && !result.contains(where: { $0.address == trimmedLast }) {
            result.append(SavedHost(name: "Last connection", address: trimmedLast))
        }
        return result
    }

    static func record(name: String, address: String, defaults: UserDefaults = .standard) {
        let cleanAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MobileLAN.isValidIPv4(cleanAddress) else { return }
        let existing = load(defaults: defaults)
        let priorName = existing.first(where: { $0.address == cleanAddress })?.name
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic = trimmedName.isEmpty || trimmedName == "Mac" || trimmedName == "Last connection"
        let chosenName: String
        if !generic {
            chosenName = trimmedName
        } else if let priorName, priorName != "Mac" && priorName != "Last connection" {
            chosenName = priorName
        } else {
            chosenName = "Recent Mac"
        }
        var updated = existing.filter { $0.address != cleanAddress }
        updated.insert(SavedHost(name: chosenName, address: cleanAddress), at: 0)
        if updated.count > limit { updated = Array(updated.prefix(limit)) }
        if let data = try? JSONEncoder().encode(updated) {
            defaults.set(data, forKey: key)
        }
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
    @State private var host: Discovery.Mac?
    @State private var stream: Stream?
    @State private var manual = ""
    @State private var query = ""
    @State private var sharing = false
    @State private var setup: Discovery.Mac?
    @State private var recentHosts: [SavedHost] = []

    private var trimmedManual: String {
        manual.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var manualRoute: MobileLAN.Route? {
        MobileLAN.route(for: trimmedManual)
    }

    private var computers: [Discovery.Mac] {
        var entries = discovery.hosts
        for saved in recentHosts {
            let alreadyListed = entries.contains { $0.address == saved.address || $0.allAddresses.contains(saved.address) }
            if !alreadyListed && MobileLAN.route(for: saved.address) != nil {
                entries.append(.init(name: saved.name, address: saved.address))
            }
        }
        return entries.filter { $0.matches(query) }
    }
    @AppStorage("lastMetalAddress") private var last = ""

    private func reloadRecentHosts() {
        recentHosts = SavedHosts.load(legacyLast: last)
    }

    var body: some View {
        Group {
            if let stream {
                Viewer(stream: stream) {
                    stream.stop()
                    self.stream = nil
                    reloadRecentHosts()
                }
            } else {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            Label("METAL STREAMING", systemImage: "water.waves")
                                .font(.caption.bold()).tracking(1.5).foregroundStyle(.teal)
                            Button { sharing = true } label: {
                                Label("Share My Screen", systemImage: "rectangle.on.rectangle")
                            }.buttonStyle(.borderedProminent)
                            Text("Local computers").font(.largeTitle.bold())
                            if let vpn = discovery.vpnAddress {
                                vpnBanner(address: vpn)
                            }
                            TextField("Search by name, IP or service", text: $query)
                                .textFieldStyle(.roundedBorder).autocorrectionDisabled().textInputAutocapitalization(.never)
                            if !query.isEmpty && computers.isEmpty { Text("No matches").foregroundStyle(.secondary) }
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 265), spacing: 14)], spacing: 14) {
                                ForEach(computers) { mac in card(mac) }
                            }
                            if let issue = discovery.issue {
                                Label(issue, systemImage: "exclamationmark.triangle")
                                    .font(.footnote).foregroundStyle(.orange)
                            } else if discovery.hosts.isEmpty && discovery.vpnAddress == nil {
                                Label("On your Mac, trust this network in TidalDrift and switch on Metal Streaming Host.",
                                      systemImage: "macbook").foregroundStyle(.secondary)
                            }
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Connect by address").font(.headline)
                                HStack {
                                    TextField("Mac’s local IPv4 address", text: $manual)
                                        .keyboardType(.decimalPad).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                                    Button("Next") { host = .init(name: "Mac", address: trimmedManual) }
                                        .buttonStyle(.borderedProminent).disabled(manualRoute == nil)
                                }
                                manualAddressFootnote
                            }
                        }.padding(24).frame(maxWidth: 860)
                    }
                    .background(Color(uiColor: .systemGroupedBackground))
                    .navigationTitle("TidalDrift").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            reloadRecentHosts()
                            discovery.search()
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
                        Button("Try Metal Anyway") {
                            setup = nil
                            DispatchQueue.main.async { host = mac }
                        }
                        Button("Cancel", role: .cancel) { setup = nil }
                    } message: { mac in
                        Text("Bonjour found " + mac.services.joined(separator: ", ") + ". To stream, open TidalDrift on the Mac, trust this network, set a host password and turn on Metal Streaming Host.")
                    }
                    .sheet(isPresented: $sharing) { ShareScreen() }
                    .sheet(item: $host) { mac in
                        Login(mac: mac, route: MobileLAN.route(for: mac.address)) { password, save in
                            host = nil
                            stream = Stream(address: mac.address, hostName: mac.name, password: password, remember: save)
                        }
                    }
                }
            }
        }
        .onChange(of: phase) { _, next in
            if next == .background { stream?.stop(); stream = nil; host = nil; discovery.stop() }
            if next == .active && stream == nil {
                reloadRecentHosts()
                discovery.search()
            }
        }
        .privacySensitive()
    }

    @ViewBuilder
    private var manualAddressFootnote: some View {
        if !trimmedManual.isEmpty {
            if let route = manualRoute {
                if route.kind == .vpn {
                    Text("Will connect over VPN (\(route.source)) to your Mac’s private IP.")
                        .font(.footnote).foregroundStyle(.teal)
                } else {
                    Text("On your local subnet via \(route.source).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else if !MobileLAN.isValidIPv4(trimmedManual) {
                Text("Enter a valid IPv4 address (for example, 192.168.1.16).")
                    .font(.footnote).foregroundStyle(.orange)
            } else if !MobileLAN.isPrivateRoutable(trimmedManual) {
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
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "network.badge.shield.half.filled")
                .font(.title3)
                .foregroundStyle(.teal)
            VStack(alignment: .leading, spacing: 4) {
                Text("VPN active · \(address)")
                    .font(.subheadline.bold())
                Text("Bonjour discovery isn’t forwarded over L3 VPNs. Pick a recent Mac or enter its home LAN IP below.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let cidr = MobileLAN.suggestedSubnetCIDR(for: address) {
                    Text("On your Mac, add \(cidr) under Trusted Networks in Settings → Security.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
    }

    func card(_ mac: Discovery.Mac) -> some View {
        let viaVPN = MobileLAN.route(for: mac.address)?.kind == .vpn
        return Button { if mac.ready { host = mac } else { setup = mac } } label: {
            HStack(spacing: 14) {
                Image(systemName: "desktopcomputer").font(.title).foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 6) {
                    Text(mac.name).font(.headline).lineLimit(1)
                    Text(mac.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                    if !mac.services.isEmpty {
                        Text(mac.services.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary)
                        Text(mac.ready ? (viaVPN ? "Metal available · VPN" : "Metal available") : "Metal not advertised")
                            .font(.caption.bold()).foregroundStyle(mac.ready ? Color.teal : Color.secondary)
                    } else if viaVPN {
                        Text("Connect via VPN")
                            .font(.caption.bold()).foregroundStyle(.teal)
                    }
                }
                Spacer()
                Image(systemName: mac.ready ? "chevron.right" : "info.circle").foregroundStyle(.secondary)
            }.padding(18).background(.background, in: RoundedRectangle(cornerRadius: 18))
        }.buttonStyle(.plain)
    }
}

private struct Login: View {
    @Environment(\.dismiss) var dismiss
    let mac: Discovery.Mac
    let route: MobileLAN.Route?
    let connect: (String, Bool) -> Void
    @State private var password = ""
    @State private var save = false
    @State private var stored = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(mac.name, systemImage: "lock.shield")
                    Text(mac.address).monospacedDigit()
                    if let route, route.kind == .vpn {
                        Label("Routing via VPN (\(route.source))", systemImage: "network.badge.shield.half.filled")
                            .font(.footnote).foregroundStyle(.teal)
                    }
                    SecureField("Metal Streaming password", text: $password).textContentType(.password)
                    Toggle("Remember in Keychain", isOn: $save)
                    if stored {
                        Button("Forget saved password", role: .destructive) {
                            Credentials.forget(mac.address)
                            stored = false; password = ""; save = false
                        }
                    }
                } footer: { Text("Verify the address on your Mac. On your Mac, open the TidalDrift menu → Set Host Password. If hosting is on, choose Change Host Password.") }
                Button("Connect") { connect(password, save) }.disabled(password.isEmpty)
            }
            .navigationTitle("Connect to Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear {
                if let item = Credentials.read(mac.address) { password = item; stored = true; save = true }
            }
        }
    }
}

private struct Viewer: View {
    @ObservedObject var stream: Stream
    @AppStorage("lastMetalAddress") private var last = ""
    let close: () -> Void
    @Environment(\.scenePhase) var phase
    @State private var typing = false
    @Environment(\.verticalSizeClass) private var heightClass
    private var canType: Bool { stream.live && stream.control && phase == .active }

    private func toggleTyping() {
        guard canType else { return }
        typing.toggle()
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Label(stream.viaVPN ? "VPN · \(stream.address)" : stream.address,
                  systemImage: stream.live ? "lock.fill" : "display")
                .font(.footnote.monospaced()).lineLimit(1).minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            if canType {
                Button(action: toggleTyping) {
                    Image(systemName: typing ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(typing ? "Hide keyboard" : "Show keyboard")
                .accessibilityHint("You can also tap the screen with two fingers.")
            }
            if stream.live {
                Button { stream.requestPicture() } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 40, height: 44)
                }.accessibilityLabel("Refresh picture")
            }
            Button(stream.failed ? "Back" : "Disconnect") { typing = false; close() }
                .font(.subheadline).frame(minHeight: 44)
        }.padding(.horizontal, 12)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !typing || heightClass != .compact { toolbar }
            ZStack {
                Color.black
                if stream.live && phase == .active {
                    MacScreen(stream: stream, toggleKeyboard: toggleTyping)
                } else {
                    VStack(spacing: 18) {
                        if !stream.failed { ProgressView() }
                        Text(stream.status).multilineTextAlignment(.center)
                    }.padding()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            if typing && canType {
                RemoteKeyboard(stream: stream) { typing = false }
            } else if stream.live {
                Text(stream.warning ?? (stream.control ? "Tap to click · Hold to right-click · Two fingers for keyboard" : "View only · Enable Accessibility on the Mac for control"))
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(6)
            }
        }.background(.black).preferredColorScheme(.dark)
            .onChange(of: canType) { _, enabled in if !enabled { typing = false } }
            .onChange(of: stream.live) { _, ready in
                if ready {
                    last = stream.address
                    SavedHosts.record(name: stream.hostName, address: stream.address)
                }
            }
            .onAppear { UIApplication.shared.isIdleTimerDisabled = true; stream.start() }
            .onDisappear { typing = false; UIApplication.shared.isIdleTimerDisabled = false; stream.stop() }
    }
}
