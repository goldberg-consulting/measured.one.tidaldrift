import SwiftUI

/// Compact, auto-hiding floating HUD overlay for the remote desktop viewer.
/// Designed to stay out of macOS menu bar corners and adapt smoothly across
/// iPhone portrait, iPhone landscape, foldable/iPhone Duo, and iPad layouts.
struct ViewerHUD: View {
    @ObservedObject var stream: RemoteSession
    @ObservedObject var viewport: ViewportController
    @Binding var expanded: Bool
    @Binding var panelOpen: Bool
    @Binding var typing: Bool
    let canType: Bool
    let onToggleKeyboard: () -> Void
    let onDisconnect: () -> Void
    let onActivity: () -> Void

    @State private var showStats = false
    @State private var showZoomPresets = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var isWideLayout: Bool {
        horizontalSizeClass == .regular
    }

    private var qualityColor: Color {
        guard stream.live else { return stream.failed ? .red : .orange }
        switch stream.stats.quality {
        case .excellent, .good: return .mint
        case .fair: return .yellow
        case .poor: return .orange
        }
    }

    var body: some View {
        ZStack {
            // Top-center floating HUD or collapsed retractable pill.
            VStack(spacing: 8) {
                if expanded || !stream.live {
                    expandedToolbar
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    collapsedPill
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }

                if expanded && showZoomPresets && stream.live {
                    zoomPresetStrip
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if expanded && showStats {
                    statsCard
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let warning = stream.warning, stream.live {
                    Text(warning)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                }

                Spacer(minLength: 0)
            }
            .padding(.top, 6)
            .padding(.horizontal, 10)

            // Bottom-trailing unobtrusive zoom level pill when zoomed (or brief preset toast).
            if stream.live && (viewport.isZoomed || viewport.transientZoomToast != nil) {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        zoomBadgePill
                    }
                }
                .padding(.trailing, 14)
                .padding(.bottom, typing ? 54 : 14)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: expanded)
        .animation(.spring(response: 0.24, dampingFraction: 0.88), value: showStats)
        .animation(.spring(response: 0.24, dampingFraction: 0.88), value: showZoomPresets)
        .animation(.easeOut(duration: 0.2), value: viewport.isZoomed)
        .animation(.easeOut(duration: 0.2), value: viewport.transientZoomToast)
        .onChange(of: expanded) { _, isOpen in
            if !isOpen {
                showStats = false
                showZoomPresets = false
            }
            panelOpen = showStats || showZoomPresets
        }
        .onChange(of: showStats) { _, _ in
            panelOpen = showStats || showZoomPresets
        }
        .onChange(of: showZoomPresets) { _, _ in
            panelOpen = showStats || showZoomPresets
        }
    }

    private var collapsedPill: some View {
        Button {
            expanded = true
            onActivity()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(qualityColor)
                    .frame(width: 6, height: 6)
                if viewport.isZoomed {
                    Text(viewport.zoomLabel)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                } else {
                    Image(systemName: viewport.touchMode.systemImage)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
            .contentShape(Rectangle().inset(by: -10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show controls")
    }

    private var expandedToolbar: some View {
        HStack(spacing: 4) {
            // Connection status & stats toggle
            Button {
                showZoomPresets = false
                showStats.toggle()
                onActivity()
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(qualityColor)
                        .frame(width: 7, height: 7)
                    if isWideLayout || !stream.live {
                        Text(stream.viaVPN ? "VPN · \(stream.hostName)" : stream.hostName)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 130, alignment: .leading)
                    } else if stream.stats.latencyMs > 0 {
                        Text("\(Int(stream.stats.latencyMs.rounded()))ms")
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(.white.opacity(0.88))
                    }
                    Image(systemName: "chart.bar.fill")
                        .font(.caption2)
                        .foregroundStyle(showStats ? .mint : .white.opacity(0.72))
                }
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(showStats ? Color.mint.opacity(0.18) : Color.clear, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Connection stats and info")

            if stream.live {
                divider

                // Touch mode toggle (Trackpad vs Direct Touch)
                if stream.control {
                    Button {
                        viewport.touchMode = viewport.touchMode.toggled
                        onActivity()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: viewport.touchMode.systemImage)
                                .font(.system(size: 14, weight: .semibold))
                            Text(viewport.touchMode.title)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(viewport.touchMode == .trackpad ? Color.black : .white)
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(
                            viewport.touchMode == .trackpad ? Color.mint : Color.white.opacity(0.12),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Input mode: \(viewport.touchMode.title)")
                    .accessibilityHint("Switches between Trackpad and Direct Touch control.")
                }

                // Zoom preset drawer toggle
                Button {
                    showStats = false
                    showZoomPresets.toggle()
                    onActivity()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.system(size: 13, weight: .semibold))
                        Text(viewport.zoomLabel)
                            .font(.caption.monospacedDigit().weight(.semibold))
                    }
                    .foregroundStyle(showZoomPresets || viewport.isZoomed ? .mint : .white)
                    .padding(.horizontal, 9)
                    .frame(height: 34)
                    .background(
                        showZoomPresets ? Color.mint.opacity(0.18) : Color.white.opacity(0.10),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Zoom controls, currently \(viewport.zoomLabel)")

                // Keyboard toggle
                if canType {
                    Button {
                        onToggleKeyboard()
                        onActivity()
                    } label: {
                        Image(systemName: typing ? "keyboard.chevron.compact.down" : "keyboard")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(typing ? .black : .white)
                            .frame(width: 36, height: 34)
                            .background(typing ? Color.mint : Color.white.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(typing ? "Hide keyboard" : "Show keyboard")
                }

                divider

                // Retract HUD
                Button {
                    expanded = false
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 32, height: 34)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide controls")
            }

            // Disconnect / Back
            Button {
                onDisconnect()
            } label: {
                Group {
                    if stream.live {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .frame(width: 32, height: 32)
                    } else {
                        Text(stream.failed ? "Back" : "Cancel")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                    }
                }
                .foregroundStyle(.white)
                .background(Color.red.opacity(0.75), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(stream.failed ? "Back" : "Disconnect")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.6))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 4)
    }

    private var zoomPresetStrip: some View {
        HStack(spacing: 6) {
            presetButton(title: "Fit", subtitle: "1.0x", preset: .fit)
            presetButton(title: "2x", subtitle: nil, preset: .twoX)
            if viewport.hasDistinctNativeZoom {
                presetButton(
                    title: "1:1",
                    subtitle: String(format: "%.1fx", viewport.nativeZoomScale),
                    preset: .native
                )
            }
            if viewport.isZoomed {
                Button {
                    viewport.resetZoom()
                    onActivity()
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 0.6))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
    }

    private func presetButton(title: String, subtitle: String?, preset: ZoomPreset) -> some View {
        let active = viewport.activePreset == preset
        return Button {
            viewport.applyPreset(preset)
            onActivity()
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.caption.weight(.semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.caption2.monospacedDigit())
                        .opacity(0.75)
                }
            }
            .foregroundStyle(active ? .black : .white)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(active ? Color.mint : Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var statsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(stream.hostName)
                        .font(.subheadline.weight(.semibold))
                    Text("\(stream.mode == .metal ? "LocalCast" : stream.mode.title) · \(stream.viaVPN ? "VPN" : "LAN") · \(stream.address)\(stream.port != stream.mode.defaultPort ? ":\(stream.port)" : "")")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(stream.stats.quality.rawValue)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(qualityColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(qualityColor.opacity(0.16), in: Capsule())
            }

            if stream.live {
                HStack(spacing: 12) {
                    statItem("Resolution", stream.stats.resolutionLabel)
                    statItem("FPS", stream.stats.fps > 0 ? String(format: "%.0f", stream.stats.fps) : "—")
                    statItem("Latency", stream.stats.latencyMs > 0 ? String(format: "%.0f ms", stream.stats.latencyMs) : "—")
                    statItem("Bitrate", stream.stats.bitrateMbps > 0 ? String(format: "%.1f Mb/s", stream.stats.bitrateMbps) : "—")
                }

                Divider().overlay(.white.opacity(0.12))

                VStack(alignment: .leading, spacing: 3) {
                    Text(stream.control ? "\(viewport.touchMode.title) gestures" : "View-only mode")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(gestureHelpText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if stream.control {
                        Button("Show Gesture Guide") {
                            showStats = false
                            viewport.showsGestureGuide = true
                        }
                        .font(.caption.weight(.medium))
                        .tint(.mint)
                        .padding(.top, 4)
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        stream.requestPicture()
                        onActivity()
                    } label: {
                        Label("Refresh Picture", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 340)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.15), lineWidth: 0.6))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 4)
    }

    private func statItem(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var gestureHelpText: String {
        guard stream.control else {
            return "Pinch to zoom · Drag to pan · Double-tap Fit / 2x. Enable Accessibility on your Mac for remote control."
        }
        switch viewport.touchMode {
        case .trackpad:
            return "Drag to move cursor · Tap to click · Hold & drag to drag · 2-finger tap right-click · 2-finger drag scroll · Pinch zoom · 3-finger drag pan · 2-finger double-tap Fit/2x."
        case .direct:
            return "Tap to click · Hold or 2-finger tap right-click · Drag to move items · Pinch zoom · 2-finger drag pan (when zoomed) or scroll (at Fit) · 3-finger drag scroll (when zoomed) · 2-finger double-tap Fit/2x."
        }
    }

    private var zoomBadgePill: some View {
        Button {
            viewport.resetZoom()
            onActivity()
        } label: {
            HStack(spacing: 5) {
                Text(viewport.transientZoomToast ?? viewport.zoomLabel)
                    .font(.caption.monospacedDigit().weight(.semibold))
                if viewport.isZoomed {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.mint)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
            .shadow(color: .black.opacity(0.4), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Zoom \(viewport.zoomLabel). Tap to reset to Fit.")
    }

    private var divider: some View {
        Rectangle()
            .fill(.white.opacity(0.16))
            .frame(width: 1, height: 18)
            .padding(.horizontal, 2)
    }
}

/// Shows the gesture guide the first time remote control is available, and again on request.
struct GestureGuideOverlay: View {
    @ObservedObject var stream: RemoteSession
    @ObservedObject var viewport: ViewportController
    @Environment(\.scenePhase) private var phase
    @AccessibilityFocusState private var titleFocused: Bool

    private var ready: Bool { stream.live && stream.control && !stream.isReconnecting && phase == .active }

    var body: some View {
        ZStack {
            if viewport.showsGestureGuide && stream.live {
                Color.black.opacity(0.6)
                    .ignoresSafeArea()
                    .onTapGesture(perform: dismiss)
                    .accessibilityHidden(true)
                card
            }
        }
        .onChange(of: ready, initial: true) { _, isReady in
            if isReady, GestureGuide.claimFirstShowing() { viewport.showsGestureGuide = true }
        }
    }

    private var card: some View {
        VStack(spacing: 14) {
            Text("\(viewport.touchMode.title) gestures")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            ViewThatFits(in: .vertical) {
                rows
                ScrollView { rows }
            }
            Text("Find these again in the connection stats.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button(action: dismiss) {
                Text("Got It").font(.headline).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.teal)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .padding(20)
        .frame(maxWidth: 400)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(16)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, dismiss)
        .onAppear { titleFocused = true }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(GestureGuide.items(for: viewport.touchMode)) { item in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: item.symbol)
                        .foregroundStyle(.mint)
                        .frame(width: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.gesture).font(.subheadline.weight(.semibold))
                        Text(item.action).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func dismiss() { viewport.showsGestureGuide = false }
}
