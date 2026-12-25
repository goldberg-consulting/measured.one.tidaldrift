import SwiftUI

struct LocalCastSettingsView: View {
    @AppStorage("localCastQuality") var quality: LocalCastConfiguration.QualityPreset = .ultra
    @AppStorage("localCastCodec") var codec: LocalCastConfiguration.Codec = .hevc
    @AppStorage("localCastColorMode") var colorMode: LocalCastConfiguration.ColorMode = .auto
    @AppStorage("localCastColorSpaceMode") var colorSpaceMode: LocalCastConfiguration.ColorSpaceMode = .srgb
    @AppStorage("localCastAdaptive") var adaptiveQuality = true
    @AppStorage("localCastAutoHost") var autoHost = false
    @AppStorage(HeadlessDisplayPolicy.preferenceKey) var allowHeadlessDisplay = false
    @AppStorage("localCastMatchViewerDisplay") var matchViewerDisplay = false
    @AppStorage("localCastInputRateLimit") var inputRateLimit = 120
    @AppStorage("localCastMaxDimension") var maxDimension = 0
    @AppStorage("localCastDropToNewest") var dropToNewest = true
    @AppStorage("localCastLossRecovery") var lossRecovery = true
    @AppStorage("localCastRegionAware") var regionAware = false
    @AppStorage("localCastRefineEdges") var refineEdges = true
    @AppStorage("localCastFEC") var forwardErrorCorrection = true
    @AppStorage("localCastLatencyMode") var latencyMode: LocalCastConfiguration.LatencyMode = .low
    @AppStorage("localCastCaptureCursor") var captureCursor = false
    @AppStorage("localCastTransportProfile") var transportProfile: LocalCastConfiguration.TransportProfile = .auto
    @AppStorage("localCastThermalThrottle") var thermalThrottle = true
    
    
    @StateObject private var permissions = LocalCastPermissions()
    @ObservedObject private var service = LocalCastService.shared

    /// Reflect picker changes immediately, including before hosting starts.
    private var hostConfiguration: LocalCastConfiguration {
        var configuration = service.configuration
        configuration.codec = codec
        configuration.maxDimensionOverride = maxDimension
        return configuration
    }
    
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Metal Streaming")
                    .font(.headline)

                Text("High-resolution, high-framerate screen streaming over UDP. Uses ScreenCaptureKit, VideoToolbox (H.264/HEVC), and a Metal renderer on the client.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // Host toggle — same action as the menu bar LocalCast toggle,
                // surfaced here for discoverability since the Settings pane
                // is where most users configure the service.
                HStack {
                    Image(systemName: "bolt.fill")
                        .foregroundColor(service.isHosting ? .yellow : .secondary)
                    Text("Host this Mac")
                        .font(.body)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { service.isHosting },
                        set: { newValue in
                            Task {
                                if newValue {
                                    do { try await service.startHostingInteractively() }
                                    catch is CancellationError { return }
                                    catch { service.hostingError = error.localizedDescription }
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
                .padding(.vertical, 4)
                
                MetalPasswordControls()

                if let error = service.hostingError {
                    Text(error).font(.caption).foregroundStyle(.red)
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
                            Text("Settings apply live. Codec and resolution re-apply automatically a moment after you change them.")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                
                Divider()
                
                VStack(alignment: .leading, spacing: 12) {
                    Text("Codec & Options")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    
                    Picker("Initial Quality Preset", selection: $quality) {
                        ForEach(LocalCastConfiguration.QualityPreset.allCases, id: \.self) { preset in
                            Text(preset.rawValue.capitalized).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .help("Sets the starting quality when a new session begins. Use the slider above for live tuning.")
                    
                    Picker("Video Codec", selection: $codec) {
                        Text("H.264 (Compatibility)").tag(LocalCastConfiguration.Codec.h264)
                        Text("HEVC (Efficiency)").tag(LocalCastConfiguration.Codec.hevc)
                    }

                    Picker("Color Depth & Chroma", selection: $colorMode) {
                        ForEach(LocalCastConfiguration.ColorMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .disabled(codec != .hevc)
                    .help(
                        "HEVC color profile. Auto negotiates 10-bit 4:2:2 (Main42210) or 10-bit 4:2:0 (Main10) "
                        + "when both Macs support it in hardware; falls back to 8-bit 4:2:0 for H.264 or older hardware."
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
                    
                    Toggle("Auto-host on launch", isOn: $autoHost)
                        .help("Automatically start hosting when TidalDrift launches")

                    Toggle("Allow a virtual display on a headless Mac", isOn: $allowHeadlessDisplay)
                        .help("Applies the next time hosting starts. A viewer may create a temporary display only when macOS reports no connected displays.")

                    Toggle("Match viewer resolution with virtual display", isOn: $matchViewerDisplay)
                        .help("Creates a temporary HiDPI virtual display sized 1:1 to the viewer's screen pixels and refresh rate for razor-sharp text. Removed automatically when the viewer disconnects.")
                }
                .padding(.leading, 8)

                Divider()

                VStack(alignment: .leading, spacing: 12) {
                    Text("Resolution & Resilience")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    Picker("Streaming resolution", selection: $maxDimension) {
                        ForEach(LocalCastConfiguration.captureDimensionOptions, id: \.value) { option in
                            Text(option.label).tag(option.value)
                        }
                    }
                    .help("Sets the longest edge in pixels and preserves the aspect ratio. Native requests the full source size. Automatic follows the quality slider. Fine-tuning overrides this choice within codec limits.")

                    Toggle("Adaptive bitrate", isOn: $adaptiveQuality)
                        .help("Automatically lowers bitrate when the link drops packets so motion (e.g. dragging) stays smooth, then restores quality when it clears. Host-side; applies live.")

                    Toggle("Drop to newest frame", isOn: $dropToNewest)
                        .help("Skip stale/incomplete frames instead of playing through a backlog. Client-side; applies to the next connection.")

                    Toggle("Loss-triggered recovery", isOn: $lossRecovery)
                        .help("Request a fresh keyframe immediately when a frame is lost, so the picture heals in ~1 round trip instead of waiting for the next scheduled keyframe. Client-side; applies to the next connection.")

                    Toggle("Forward error correction (FEC)", isOn: $forwardErrorCorrection)
                        .help("Send two parity packets per 16 video fragments so the viewer can rebuild up to two lost packets without a retransmit (Moonlight/Sunshine-style). Best for lossy Wi-Fi; adds ~12% bandwidth. Host-side; applies live. View recovery counts in Stream Controls → Info.")

                    Picker("Latency mode", selection: $latencyMode) {
                        ForEach(LocalCastConfiguration.LatencyMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .help("Client-side jitter buffer policy. Low Latency (default) reduces buffering for snappier cursor/control; Smooth adds more cushion for uneven Wi-Fi. Applies to the next viewer connection.")

                    Picker("Transport profile", selection: $transportProfile) {
                        ForEach(LocalCastConfiguration.TransportProfile.allCases, id: \.self) { profile in
                            Text(profile.displayName).tag(profile)
                        }
                    }
                    .help("Auto adjusts the streaming profile using connection feedback. Fast LAN allows higher quality and uses lighter pacing for large frames. Optional Network tuning below controls sending separately. Applies live.")

                    Toggle("Show remote cursor in stream", isOn: $captureCursor)
                        .help("Composites the host's cursor into the video. Off (default), your local cursor is the pointer, removing the network round trip from pointer motion. Turn on for view-only sessions. Applies live.")

                    Toggle("Thermal throttling", isOn: $thermalThrottle)
                        .help("When macOS reports thermal pressure, automatically lowers the stream's frame rate and bitrate (45 fps / 75% bitrate at fair, 30 fps / half at serious, 15 fps / quarter at critical) so the host cools down, then restores quality. Host-side; applies live.")

                    Text("On lossy Wi-Fi these keep motion smooth and recover quickly. On a clean wired link they have little effect. Turn them off to force fixed-bitrate, play-everything behavior.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Toggle("Region-aware streaming (experimental)", isOn: $regionAware)
                        .help("Send only changed screen regions as crisp lossless tiles, falling back to full-frame video on large motion. Reduces bandwidth and sharpens static content (text, UI), especially on large/ultrawide displays. Host-side; applies live.")

                    if regionAware {
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Sharpen text after motion", isOn: $refineEdges)
                            Text("After 100 ms without motion, the host sends a limited set of lossless patches for text and edges to supported Mac viewers.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.leading, 20)
                    }
                }
                .padding(.leading, 8)

                Divider()
                
                NetworkTuningView()
                Divider()

                VStack(alignment: .leading, spacing: 12) {
                    Text("Remote input").font(.subheadline)
                    Picker("Input rate limit", selection: $inputRateLimit) {
                        Text("60 / sec").tag(60)
                        Text("120 / sec (default)").tag(120)
                        Text("240 / sec").tag(240)
                        Text("500 / sec").tag(500)
                        Text("Unlimited").tag(0)
                    }
                    .help("Maximum input events per second from the client. Applies after stopping and starting hosting.")

                }
                .padding(.leading, 8)
                
                Divider()
                
                VStack(alignment: .leading, spacing: 12) {
                    Text("Permissions")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    
                    HStack {
                        Image(systemName: "video.fill")
                            .foregroundColor(.blue)
                            .frame(width: 20)
                        Text("Screen Recording")
                        Spacer()
                        if permissions.screenCaptureGranted {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                        } else {
                            Button("Grant") {
                                permissions.openScreenCapturePreferences()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    
                    HStack {
                        Image(systemName: "keyboard")
                            .foregroundColor(.purple)
                            .frame(width: 20)
                        Text("Accessibility (for input)")
                        Spacer()
                        if permissions.accessibilityGranted {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                        } else {
                            Button("Grant") {
                                permissions.requestAccessibilityPermission()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .padding(.leading, 8)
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
        // Codec and resolution need a fresh capture/encoder session, but the user
        // shouldn't have to find and click a button. Re-apply them automatically
        // (debounced) so changing them while hosting "just works".
        .onChange(of: codec) { _ in service.scheduleStreamingSettingsApply() }
        .onChange(of: colorMode) { _ in service.scheduleStreamingSettingsApply() }
        .onChange(of: colorSpaceMode) { _ in service.scheduleStreamingSettingsApply() }
        .onChange(of: maxDimension) { _ in
            service.streamingTuning.maxDimensionOverride = nil
            service.scheduleStreamingSettingsApply()
        }
        .onChange(of: quality) { _ in service.scheduleStreamingSettingsApply() }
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
            TrustedNetworkControls().disabled(service.isHosting || service.isStartingHosting)
        }
    }
}

struct TrustedNetworkControls: View {
    @ObservedObject private var trust = TrustedNetworks.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Trusted Networks").font(.headline)
                Button("Refresh") { Task { await trust.refresh() } }
            }
            Text(trust.active.map { $0.tunnel ? "UniFi VPN · \($0.source)" : "Trusted LAN · \($0.source)" }
                 ?? "Metal blocked · No trusted connection")
                .foregroundStyle(trust.active == nil ? Color.orange : Color.green)
            ForEach(trust.saved, id: \.self) { network in
                TrustedNetworkRow(network: network)
            }
            ForEach(trust.inventory.networks) { lan in
                if !trust.saved.contains(where: { $0.matches(lan.network) }) {
                    Button("Trust \(lan.title) · \(lan.network.mac)") { trust.trust(lan) }
                        .disabled(trust.checking)
                }
            }
            if trust.inventory.home.isEmpty && trust.active == nil {
                Text("Connect to your home network and refresh to detect its gateway.").font(.caption)
            }
        }
        .task { await trust.refresh() }
    }
}

private struct TrustedNetworkRow: View {
    let network: TrustedNetwork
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
                        var edited = network
                        edited.name = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
                        trust.save(edited)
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
            }
            HStack {
                TextField("UniFi VPN client subnet (CIDR)", text: $range)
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
            }
            if !range.isEmpty && !network.acceptsVPN(range) {
                Text("Use a private IPv4 network outside this LAN, /16 to /32.").foregroundStyle(.orange)
            }
            Text("Use the UniFi client pool on both Macs. A remote Mac also needs a tunnel route to this gateway.")
                .font(.caption).foregroundStyle(.secondary)
        }.onAppear { range = network.vpn ?? "" }
    }
}
