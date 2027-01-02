import SwiftUI

struct LocalCastSettingsView: View {
    private typealias Keys = LocalCastConfiguration.PreferenceKey
    private static let defaults = LocalCastConfiguration.default

    @AppStorage(Keys.codec) var codec = Self.defaults.codec
    @AppStorage(Keys.colorMode) var colorMode = Self.defaults.colorMode
    @AppStorage(Keys.colorSpaceMode) var colorSpaceMode = Self.defaults.colorSpaceMode
    @AppStorage(Keys.adaptive) var adaptiveQuality = Self.defaults.adaptiveQuality
    @AppStorage(Keys.autoHost) var autoHost = LocalCastConfiguration.defaultAutoHost
    @AppStorage(HeadlessDisplayPolicy.preferenceKey) var allowHeadlessDisplay = HeadlessDisplayPolicy.defaultEnabled
    @AppStorage(Keys.matchViewerDisplay) var matchViewerDisplay = Self.defaults.matchViewerDisplay
    @AppStorage(Keys.inputRateLimit) var inputRateLimit = Self.defaults.inputRateLimit
    @AppStorage(Keys.maxDimension) var maxDimension = Self.defaults.maxDimensionOverride
    @AppStorage(Keys.dropToNewest) var dropToNewest = LocalCastConfiguration.defaultDropToNewest
    @AppStorage(Keys.lossRecovery) var lossRecovery = LocalCastConfiguration.defaultLossRecovery
    @AppStorage(Keys.regionAware) var regionAware = Self.defaults.regionAware
    @AppStorage(Keys.refineEdges) var refineEdges = Self.defaults.refineEdges ?? true
    @AppStorage(Keys.forwardErrorCorrection) var forwardErrorCorrection = Self.defaults.forwardErrorCorrection
    @AppStorage(Keys.latencyMode) private var latencyModeOverride = ""
    @AppStorage(Keys.immediatePresent) var immediatePresent = Self.defaults.immediatePresent
    @AppStorage(Keys.captureCursor) var captureCursor = Self.defaults.captureCursor
    @AppStorage(Keys.transportProfile) var transportProfile = Self.defaults.transportProfile
    @AppStorage(Keys.thermalThrottle) var thermalThrottle = Self.defaults.thermalThrottle
    @AppStorage(Keys.spacesShortcutMode) var spacesShortcutMode = LocalCastConfiguration.defaultSpacesShortcutMode
    @AppStorage("settingsSelectedTab") private var storedTab: String = SettingsTab.streaming.rawValue

    @State private var showAdvancedTuning = false
    @StateObject private var permissions = LocalCastPermissions()
    @ObservedObject private var service = LocalCastService.shared
    @ObservedObject private var trust = TrustedNetworks.shared
    @ObservedObject private var clipboardPreferences = ClipboardSyncPreferences.shared

    /// Reflect picker changes immediately, including before hosting starts.
    private var hostConfiguration: LocalCastConfiguration {
        var configuration = service.configuration
        configuration.codec = codec
        configuration.colorMode = colorMode
        configuration.colorSpaceMode = colorSpaceMode
        configuration.maxDimensionOverride = maxDimension
        return configuration
    }
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("LocalCast")
                        .font(.headline)
                    Text("Fast, hardware-accelerated Mac-to-Mac desktop and app streaming with end-to-end encryption.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Host toggle + compact security summary linking to Settings → Security
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "bolt.fill")
                            .foregroundColor(service.isHosting ? .yellow : .secondary)
                        Text("Host this Mac")
                            .font(.body.weight(.medium))
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { service.isHosting },
                            set: { newValue in
                                Task {
                                    if newValue {
                                    do {
                                        try await service.startHostingInteractively()
                                    } catch is CancellationError {
                                        return
                                    } catch {
                                        service.hostingError = error.localizedDescription
                                    }
                                    } else {
                                        service.stopHosting()
                                    }
                                }
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityLabel("Host this Mac")
                        .disabled(service.isStartingHosting)
                    }

                    if service.isAutoHostPending {
                        HStack {
                            Text(service.isStartingHosting ? "Starting LocalCast…" : "Waiting for a trusted network…")
                                .font(.caption)
                            Spacer()
                            Button("Cancel Auto-host") { service.stopHosting() }
                        }
                    }

                    HStack(spacing: 8) {
                        Image(systemName: trust.active == nil ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                            .foregroundStyle(trust.active == nil ? Color.orange : Color.green)
                        Text(trust.active.map { $0.tunnel ? "Trusted VPN · \($0.network.displayName)" : "Trusted LAN · \($0.network.displayName)" }
                             ?? "Untrusted network · Hosting blocked")
                            .font(.caption)
                            .foregroundStyle(trust.active == nil ? Color.orange : .secondary)
                        Spacer()
                        Button("Password & Trusted Networks…") {
                            storedTab = SettingsTab.security.rawValue
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))

                if let error = service.hostingError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }

                if !permissions.screenCaptureGranted || !permissions.accessibilityGranted {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(!permissions.screenCaptureGranted
                             ? "Screen Recording permission is required to host LocalCast."
                             : "Accessibility permission is needed on this host to accept remote mouse and keyboard control.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Review Permissions…") {
                            storedTab = SettingsTab.diagnostics.rawValue
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.08)))
                }

                // A listener waiting for the next viewer is not a live stream.
                StreamingQualityControlView(
                    tuning: service.streamingTuning,
                    isLive: service.isSharing,
                    hostConfiguration: hostConfiguration
                )
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.primary.opacity(0.03))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(service.isSharing ? Color.red.opacity(0.3) : Color.clear, lineWidth: 1)
                )
                
                if service.isHosting {
                    HStack(spacing: 6) {
                        if !service.isSharing {
                            Label(service.viewerStatus, systemImage: "display")
                        } else if service.isApplyingSettings {
                            ProgressView().scaleEffect(0.7)
                            Text("Applying codec/resolution to the live stream...")
                        } else {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(.green)
                            Text("Quality, codec, and resolution apply live.")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                
                Divider()
                
                VStack(alignment: .leading, spacing: 12) {
                    Text("Basics")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.secondary)
                    
                    Picker("Video Codec", selection: $codec) {
                        Text("HEVC (Recommended)").tag(LocalCastConfiguration.Codec.hevc)
                        Text("H.264 (Compatibility)").tag(LocalCastConfiguration.Codec.h264)
                    }

                    Picker("Color Depth & Chroma", selection: $colorMode) {
                        ForEach(LocalCastConfiguration.ColorMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .disabled(codec != .hevc)
                    .help(
                        "HEVC color profile. Auto selects 10-bit 4:2:0 (Main10) for zero-copy capture and "
                        + "VideoToolbox low-latency rate control; 10-bit 4:2:2 (Main42210) trades extra latency for sharpest chroma."
                    )

                    Picker("Color Space", selection: $colorSpaceMode) {
                        ForEach(LocalCastConfiguration.ColorSpaceMode.allCases, id: \.self) { space in
                            Text(space.displayName).tag(space)
                        }
                    }
                    .help(
                        "sRGB preserves standard color mapping. Display P3 captures and presents wide-gamut colors "
                        + "accurately. HDR10 (BT.2020 PQ, macOS 15+) captures extended dynamic range with HEVC Main10."
                    )

                    Picker("Streaming resolution", selection: $maxDimension) {
                        ForEach(LocalCastConfiguration.captureDimensionOptions, id: \.value) { option in
                            Text(option.label).tag(option.value)
                        }
                    }
                    .help("Sets the longest edge in pixels and preserves aspect ratio. Automatic follows the quality slider.")

                    Picker("Spaces shortcuts (⌃← ⌃→ ⌃↑)", selection: $spacesShortcutMode) {
                        ForEach(LocalCastConfiguration.SpacesShortcutMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .help(
                        "Controls whether Control + Left/Right/Up switches Spaces and Mission Control on this Mac "
                        + "or on the remote Mac. When kept on this Mac, use Control + Shift + Left/Right/Up to "
                        + "switch Spaces on the remote Mac. Applies immediately."
                    )

                    Toggle("Sync clipboard during LocalCast sessions", isOn: $clipboardPreferences.isEnabled)
                        .help("Copy and paste text, images, and files between host and viewer.")

                    Toggle("Auto-host on launch", isOn: $autoHost)
                        .help("Automatically start hosting when TidalDrift launches on a trusted network")

                    Toggle("Allow a virtual display on a headless Mac", isOn: $allowHeadlessDisplay)
                        .help("Creates a temporary display when no active, awake physical display is available (for example, on a headless or lid-closed Mac).")

                    Toggle("Match viewer resolution with virtual display", isOn: $matchViewerDisplay)
                        .help(
                            "Creates a temporary HiDPI virtual display sized 1:1 to the viewer's screen pixels and "
                            + "refresh rate for razor-sharp text. Removed automatically when the viewer disconnects."
                        )
                }
                .padding(.leading, 4)

                Divider()

                DisclosureGroup("Advanced & Network Tuning", isExpanded: $showAdvancedTuning) {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Resilience & Presentation")
                                .font(.subheadline)
                                .foregroundColor(.secondary)

                            settingToggle("Adaptive bitrate", isOn: $adaptiveQuality, lifecycle: "Applies live",
                                          help: "Lowers bitrate during packet loss so motion stays smooth, then restores quality.")
                            settingToggle("Forward error correction (FEC)", isOn: $forwardErrorCorrection, lifecycle: "Applies live",
                                          help: "Sends parity packets so viewers recover lost Wi-Fi packets without retransmit (~12% bandwidth).")
                            settingToggle("Thermal throttling", isOn: $thermalThrottle, lifecycle: "Applies live",
                                          help: "Automatically lowers FPS and bitrate under macOS thermal pressure.")
                            settingToggle("Show remote cursor in stream", isOn: $captureCursor, lifecycle: "Applies live",
                                          help: "Composites the host cursor into the video. Leave off for zero-latency local cursor.")

                            Picker("Transport profile", selection: $transportProfile) {
                                ForEach(LocalCastConfiguration.TransportProfile.allCases, id: \.self) { profile in
                                    Text(profile.displayName).tag(profile)
                                }
                            }
                            .help("Auto selects Fast LAN on clean wired links and Resilient on Wi-Fi. Applies live.")

                            Divider()

                            settingToggle("Drop to newest frame", isOn: $dropToNewest, lifecycle: "Applies on reconnect",
                                          help: "Skip stale frames instead of playing through a backlog (viewer-side).")
                            settingToggle("Loss-triggered recovery", isOn: $lossRecovery, lifecycle: "Applies on reconnect",
                                          help: "Request a fresh keyframe immediately on frame loss (viewer-side).")

                            Picker("Latency mode (applies on reconnect)", selection: $latencyModeOverride) {
                                Text("Auto (Low on Fast LAN)").tag("")
                                ForEach(LocalCastConfiguration.LatencyMode.allCases, id: \.self) { mode in
                                    Text(mode.displayName).tag(mode.rawValue)
                                }
                            }
                            .help("Auto selects Low Latency when Fast LAN is active and Balanced on Wi-Fi. Choose a mode to override.")

                            settingToggle(
                                "Immediate Present (120 Hz+)",
                                isOn: $immediatePresent,
                                lifecycle: "Applies on reconnect",
                                help: "Disables V-Sync wait (displaySyncEnabled = false) on 120 Hz+ or VRR displays "
                                    + "to shave 4–8 ms of presentation latency. Stays V-Synced on fixed 60 Hz panels."
                            )

                            Divider()

                            settingToggle("Region-aware streaming (experimental)", isOn: $regionAware, lifecycle: "Applies live",
                                          help: "Send changed screen regions as lossless tiles for sharper static text.")
                            if regionAware {
                                Toggle("Sharpen text after motion", isOn: $refineEdges)
                                    .padding(.leading, 20)
                            }
                        }

                        Divider()

                        NetworkTuningView()

                        Divider()

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Remote input (applies on host restart)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Picker("Input rate limit", selection: $inputRateLimit) {
                                Text("120 / sec").tag(120)
                                Text("240 / sec").tag(240)
                                Text("500 / sec").tag(500)
                                Text("1000 / sec").tag(1000)
                                Text("Unlimited (default)").tag(0)
                            }
                        }
                    }
                    .padding(.top, 10)
                    .padding(.leading, 4)
                }
                .font(.subheadline.weight(.medium))
            }
            .padding()
        }
        .task {
            await permissions.checkPermissions()
        }
        .onChange(of: adaptiveQuality) { _ in service.applyLiveResilienceSettingsFromDefaults() }
        .onChange(of: forwardErrorCorrection) { _ in service.applyLiveResilienceSettingsFromDefaults() }
        .onChange(of: regionAware) { _ in service.applyLiveResilienceSettingsFromDefaults() }
        .onChange(of: refineEdges) { _ in service.applyLiveResilienceSettingsFromDefaults() }
        .onChange(of: captureCursor) { _ in service.applyLiveResilienceSettingsFromDefaults() }
        .onChange(of: transportProfile) { _ in service.applyLiveResilienceSettingsFromDefaults() }
        .onChange(of: thermalThrottle) { _ in service.applyLiveResilienceSettingsFromDefaults() }
        .onChange(of: matchViewerDisplay) { _ in service.applyLiveResilienceSettingsFromDefaults() }
        .onChange(of: codec) { _ in service.scheduleStreamingSettingsApply() }
        .onChange(of: colorMode) { _ in service.scheduleStreamingSettingsApply() }
        .onChange(of: colorSpaceMode) { _ in service.scheduleStreamingSettingsApply() }
        .onChange(of: maxDimension) { _ in
            service.streamingTuning.maxDimensionOverride = nil
            service.scheduleStreamingSettingsApply()
        }
    }

    private func settingToggle(_ title: String, isOn: Binding<Bool>, lifecycle: String, help: String) -> some View {
        HStack {
            Toggle(title, isOn: isOn)
            Spacer()
            Text(lifecycle)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .help(help)
    }
}

struct LocalCastSettingsView_Previews: PreviewProvider {
    static var previews: some View {
        LocalCastSettingsView()
            .frame(width: 450, height: 700)
    }
}

struct MetalPasswordControls: View {
    @ObservedObject private var service = LocalCastService.shared
    @State private var saved = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Password required · AES-256-GCM", systemImage: "lock.fill")
            Button(service.isHosting ? "Change Host Password…" : "Set Host Password…") {
                saved = false
                failure = nil
                Task { @MainActor in
                    do {
                        try await service.editHostPassword()
                        saved = true
                    } catch is CancellationError {
                    } catch {
                        failure = error.localizedDescription
                    }
                }
            }
            .disabled(service.isStartingHosting)
            if let failure { Text(failure).foregroundStyle(.red) }
            if saved { Text("Saved in this Mac’s Keychain.").foregroundStyle(.green) }
            Text(service.isHosting ? "Changing the password disconnects viewers. Stop hosting to change networks." :
                 "Choose a separate password on this Mac. On the viewer, enter it once and select Remember in Keychain.")
                .font(.caption).foregroundStyle(.secondary)
            TrustedNetworkControls(locksTrustChanges: service.isHosting || service.isStartingHosting)
        }
    }
}

struct TrustedNetworkControls: View {
    let locksTrustChanges: Bool
    @ObservedObject private var trust = TrustedNetworks.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Trusted Networks").font(.headline)
                Button("Refresh") { Task { await trust.refresh() } }
            }
            Text(trust.active.map { $0.tunnel ? "Trusted VPN · \($0.source)" : "Trusted LAN · \($0.source)" }
                 ?? "LocalCast blocked · No trusted network")
                .foregroundStyle(trust.active == nil ? Color.orange : Color.green)
            ForEach(trust.saved, id: \.self) { network in
                TrustedNetworkRow(network: network, locksTrustChanges: locksTrustChanges)
            }
            ForEach(trust.inventory.networks) { lan in
                if !trust.saved.contains(where: { $0.matches(lan.network) }) {
                    Button("Trust \(lan.title) · \(lan.network.mac)") { trust.trust(lan) }
                        .disabled(trust.checking || locksTrustChanges)
                }
            }
            if trust.inventory.home.isEmpty && trust.active == nil {
                Text("Connect to a trusted LAN and refresh to detect its gateway.").font(.caption)
            }
        }
        .task { await trust.refresh() }
    }
}

private struct TrustedNetworkRow: View {
    let network: TrustedNetwork
    let locksTrustChanges: Bool
    @ObservedObject private var trust = TrustedNetworks.shared
    @State private var range = ""
    @State private var label = ""
    @State private var renaming = false
    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                if renaming {
                    TextField("Network name", text: $label)
                    Button("Save") {
                        trust.rename(network, to: label)
                        renaming = false
                    }
                    Button("Cancel") { renaming = false }
                } else {
                    Text("\(network.displayName) · \(network.mac)").monospacedDigit()
                        .help(network.gateway)
                    Button("Rename") {
                        label = network.name ?? ""
                        renaming = true
                    }
                }
                Button("Forget", role: .destructive) { trust.save(network, remove: true) }
                    .disabled(locksTrustChanges)
            }
            HStack {
                TextField("VPN client subnet (CIDR, e.g. 192.168.10.0/24)", text: $range)
                    .textFieldStyle(.roundedBorder)
                Button("Save VPN") {
                    var edited = network
                    edited.vpn = range
                    trust.save(edited)
                }.disabled(!network.acceptsVPN(range) || range == network.vpn)
                if network.vpn != nil {
                    Button("Remove VPN") {
                        var edited = network
                        edited.vpn = nil
                        trust.save(edited)
                    }
                }
            }.disabled(locksTrustChanges)
            if !range.isEmpty && !network.acceptsVPN(range) {
                Text("Use a private IPv4 network outside this LAN, /16 to /32.").foregroundStyle(.orange)
            }
            Text("Optional: add your VPN client pool (such as UniFi or WireGuard) on both Macs when connecting over a tunnel to this gateway.")
                .font(.caption).foregroundStyle(.secondary)
        }.onAppear { range = network.vpn ?? "" }
    }
}
