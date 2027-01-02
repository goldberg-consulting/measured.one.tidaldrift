import SwiftUI

struct Viewer: View {
    @ObservedObject var stream: RemoteSession
    @AppStorage("lastMetalAddress") private var last = ""
    @AppStorage("viewerTouchMode") private var storedTouchMode = TouchInputMode.direct.rawValue
    let onFallbackToScreenSharing: (() -> Void)?
    var onChangePassword: (() -> Void)? = nil
    let close: () -> Void

    @Environment(\.scenePhase) var phase
    @StateObject private var viewport = ViewportController()
    @State private var typing = false
    @State private var hudExpanded = true
    @State private var hudPanelOpen = false
    @State private var hudAutoHideTask: DispatchWorkItem?

    private var canType: Bool { stream.live && stream.control && !stream.isReconnecting && phase == .active }

    private func toggleTyping() {
        guard canType else { return }
        typing.toggle()
        if typing {
            hudExpanded = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                viewport.revealCursor()
            }
        }
    }

    private func scheduleHUDAutoHide(delay: TimeInterval = 4.2) {
        hudAutoHideTask?.cancel()
        guard stream.live, hudExpanded, !hudPanelOpen else { return }
        let task = DispatchWorkItem {
            guard stream.live, !hudPanelOpen else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
                hudExpanded = false
            }
        }
        hudAutoHideTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func handleCanvasInteraction() {
        if hudExpanded && !hudPanelOpen && stream.live {
            scheduleHUDAutoHide(delay: 1.8)
        }
    }

    var body: some View {
        content
            .allowsHitTesting(phase == .active)
            .accessibilityHidden(phase != .active)
            .overlay {
                if phase != .active {
                    Color.black.ignoresSafeArea().transition(.identity)
                }
            }
    }

    private var content: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                ZStack {
                    if stream.live {
                        MacScreen(
                            stream: stream,
                            controller: viewport,
                            onUserInteraction: handleCanvasInteraction
                        )
                        if stream.isReconnecting {
                            Label("Reconnecting…", systemImage: "network")
                                .font(.headline)
                                .padding()
                                .background(.black.opacity(0.9), in: Capsule())
                                .foregroundStyle(.white)
                                .allowsHitTesting(false)
                        }
                    } else {
                        VStack(spacing: 18) {
                            if !stream.failed { ProgressView() }
                            Text(stream.status)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.white.opacity(0.9))
                            if stream.authFailed, let onChangePassword {
                                Button(action: onChangePassword) {
                                    Label("Change Password", systemImage: "key")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.teal)
                            }
                            if stream.failed, let fallback = onFallbackToScreenSharing {
                                Button(action: fallback) {
                                    Label("Try Screen Sharing", systemImage: "display")
                                        .font(.headline)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.teal)
                            }
                        }
                        .padding(24)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if typing && canType && !viewport.showsGestureGuide {
                    RemoteKeyboard(
                        stream: stream,
                        onKeyboardVisibilityChanged: { visible in
                            if visible {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                                    viewport.revealCursor()
                                }
                            }
                        },
                        close: { typing = false }
                    )
                }
            }
            .ignoresSafeArea(.container, edges: typing ? [.top, .leading, .trailing] : .all)

            ViewerHUD(
                stream: stream,
                viewport: viewport,
                expanded: $hudExpanded,
                panelOpen: $hudPanelOpen,
                typing: $typing,
                canType: canType,
                onToggleKeyboard: toggleTyping,
                onDisconnect: {
                    typing = false
                    hudAutoHideTask?.cancel()
                    close()
                },
                onActivity: { scheduleHUDAutoHide() }
            )

            HardwareKeyboardCapture(stream: stream, enabled: canType && !typing && !viewport.showsGestureGuide)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            GestureGuideOverlay(stream: stream, viewport: viewport)
                .onChange(of: viewport.showsGestureGuide) { _, shown in
                    if shown { typing = false }
                }
        }
        .background(.black)
        .preferredColorScheme(.dark)
        .statusBarHidden(stream.live && !hudExpanded && !typing)
        .persistentSystemOverlays(stream.live && !hudExpanded ? .hidden : .automatic)
        .onChange(of: canType) { _, enabled in
            if !enabled { typing = false }
        }
        .onChange(of: stream.live) { _, ready in
            if ready {
                last = stream.address
                SavedHosts.record(
                    name: stream.hostName,
                    address: stream.address,
                    mode: stream.mode,
                    port: stream.port
                )
                scheduleHUDAutoHide(delay: 4.5)
            } else {
                hudAutoHideTask?.cancel()
                hudExpanded = true
            }
        }
        .onChange(of: hudExpanded) { _, expanded in
            if expanded {
                scheduleHUDAutoHide()
            } else {
                hudAutoHideTask?.cancel()
            }
        }
        .onChange(of: hudPanelOpen) { _, open in
            if open {
                hudAutoHideTask?.cancel()
            } else {
                scheduleHUDAutoHide()
            }
        }
        .onChange(of: viewport.touchMode) { _, mode in
            storedTouchMode = mode.rawValue
        }
        .onChange(of: phase) { _, next in
            stream.setInputPaused(next != .active)
        }
        .onAppear {
            viewport.touchMode = TouchInputMode(rawValue: storedTouchMode) ?? .direct
            UIApplication.shared.isIdleTimerDisabled = true
            stream.setInputPaused(phase != .active)
            stream.start()
        }
        .onDisappear {
            hudAutoHideTask?.cancel()
            typing = false
            UIApplication.shared.isIdleTimerDisabled = false
            stream.stop()
        }
    }
}
