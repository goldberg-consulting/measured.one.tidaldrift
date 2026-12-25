import SwiftUI
import AppKit

// MARK: - Floating App Control Panel (NSPanel)

/// Companion controls for an existing LocalCast viewer and its authenticated session.
class AppControlPanelController: NSWindowController {
    private let session: ClientSession
    
    /// Called when the panel is closed.
    var onClose: (() -> Void)?
    
    init(device: DiscoveredDevice, session: ClientSession, showViewer: @escaping () -> Void) {
        self.session = session
        
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 460),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        
        panel.title = "\(device.name) — App Control"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        
        let contentView = AppControlPanelView(session: session, deviceName: device.name, showViewer: showViewer)
        panel.contentView = NSHostingView(rootView: contentView)
        
        // Position in the top-right corner of the main screen
        if let screen = NSScreen.main {
            let screenFrame = screen.visibleFrame
            let panelX = screenFrame.maxX - 320
            let panelY = screenFrame.maxY - 480
            panel.setFrameOrigin(NSPoint(x: panelX, y: panelY))
        }
        
        super.init(window: panel)
        panel.delegate = self
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }
    
}

extension AppControlPanelController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // Closing the companion must not take down the picture or leave apps
        // hidden on the host. Restore is a no-op when nothing is isolated.
        session.requestRestoreApps()
        onClose?()
        onClose = nil
    }
}

// MARK: - SwiftUI Content

struct AppControlPanelView: View {
    @ObservedObject var session: ClientSession
    let deviceName: String
    let showViewer: () -> Void
    @State private var expandedAppID: Int32?
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            header
            
            Divider()
            
            // Connection status (with clear message when control channel is blocked)
            if !session.isConnected && session.connectionPhase != .streaming {
                connectionStatus
            }
            
            // Blocked / port unreachable hint when we know the control channel failed
            if session.appListLoadFailed || session.appListAuthRequiredHint || session.connectionPhase == .firewallBlocked || session.connectionPhase == .noRoute {
                controlChannelUnavailableView
            }
            
            // App list
            if session.isLoadingApps {
                loadingView
            } else if session.remoteApps.isEmpty {
                emptyView
            } else {
                appList
            }
        }
        .frame(minWidth: 280, minHeight: 200)
        .onAppear {
            if session.remoteApps.isEmpty { session.requestAppList() }
        }
    }
    
    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("App Control")
                        .font(.headline)
                    Text(deviceName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    port5904StatusLine
                }
                
                Spacer()

                Button {
                    showViewer()
                } label: {
                    Image(systemName: "display")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Show LocalCast viewer")
                .help("Bring the LocalCast viewer forward")

                Button {
                    session.requestAppList()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(session.isLoadingApps)
                .help("Refresh app list")
            }
            
            if let isolatedPID = session.isolatedAppPID {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.orange)
                    
                    if let app = session.remoteApps.first(where: { $0.processID == isolatedPID }) {
                        Text("Isolated: \(app.name)")
                            .font(.caption)
                            .fontWeight(.medium)
                    } else {
                        Text("App Isolated")
                            .font(.caption)
                            .fontWeight(.medium)
                    }
                    
                    Spacer()
                    
                    Button {
                        session.requestRestoreApps()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "lock.open.fill")
                            Text("Restore All")
                        }
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.orange.opacity(0.1))
                )
            }
        }
        .padding()
    }
    
    /// Plain-language status for the LocalCast control channel.
    private var port5904StatusLine: some View {
        HStack(spacing: 5) {
            if session.isLoadingApps {
                Text("Checking remote apps…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if session.appListLoadFailed {
                Label("Control channel unreachable", systemImage: "exclamationmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
            } else if session.appListAuthRequiredHint {
                Label("Host password required", systemImage: "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if session.appListResponseReceived {
                Label("Connected", systemImage: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
            } else {
                Text("Waiting for host…")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
    
    private var connectionStatus: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(session.connectionPhase.rawValue)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
    }
    
    /// Shown when the LocalCast control channel is unreachable (port blocked or host not running LocalCast).
    private var controlChannelUnavailableView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Control channel unreachable")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)
            }
            if session.appListAuthRequiredHint {
                Text("Host requires a LocalCast password. Enter/save the host password, then retry App Control.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("App list and focus require LocalCast on the **host** Mac. Ensure the host has LocalCast turned on and that port \(LocalCastConfiguration.hostPort) is not blocked by a firewall.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.08)))
        .padding(.horizontal)
        .padding(.bottom, 4)
    }
    
    private var loadingView: some View {
        VStack(spacing: 8) {
            ProgressView()
            Text("Loading remote apps...")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
    
    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "app.dashed")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No apps found")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Group {
                if session.appListAuthRequiredHint {
                    Text("Host likely requires a LocalCast password. Save the host password and retry.")
                } else if session.appListLoadFailed {
                    Text("No response from host. Port \(LocalCastConfiguration.hostPort) may be blocked by a firewall, or the **host** Mac doesn’t have LocalCast turned on.")
                } else if session.appListResponseReceived {
                    Text("Host sent 0 apps. On the **host** Mac, enable **Screen Recording** for TidalDrift (System Settings → Privacy & Security) so it can list apps.")
                } else {
                    Text("App list requires LocalCast on the host Mac.")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal)
            Button("Refresh") {
                session.requestAppList()
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
    
    private var appList: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                Button {
                    session.requestStreamFullDisplay()
                } label: {
                    HStack {
                        Image(systemName: "display")
                            .frame(width: 24, height: 24)
                            .foregroundStyle(.blue)
                        Text("Full Display")
                            .font(.system(size: 13, weight: .medium))
                        Spacer()
                        Image(systemName: "play.circle")
                            .foregroundStyle(.green)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.blue.opacity(0.08))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Divider()
                    .padding(.vertical, 4)

                ForEach(session.remoteApps, id: \.processID) { app in
                    appRow(app)
                }
            }
            .padding(.vertical, 4)
        }
    }
    
    @ViewBuilder
    private func appRow(_ app: RemoteAppInfo) -> some View {
        VStack(spacing: 0) {
            // Main row
            HStack {
                Image(systemName: "app.fill")
                    .frame(width: 24, height: 24)
                    .foregroundStyle(.secondary)
                
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name)
                        .font(.system(size: 13, weight: .medium))
                    Text("\(app.windows.count) window\(app.windows.count == 1 ? "" : "s")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                
                Spacer()
                
                // Focus button (brings to front on host)
                Button {
                    session.requestFocusApp(processID: app.processID, appName: app.name)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.forward.app")
                        Text("Focus")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .tint(.blue)
                .help("Bring to front on remote Mac")
                
                // Isolate the app on the shared desktop.
                let isIsolated = session.isolatedAppPID == app.processID
                Button {
                    if isIsolated {
                        session.requestRestoreApps()
                    } else {
                        session.requestIsolateApp(processID: app.processID, appName: app.name)
                    }
                } label: {
                    Image(systemName: isIsolated ? "lock.open.fill" : "lock.fill")
                        .foregroundStyle(isIsolated ? .orange : .secondary)
                }
                .buttonStyle(.borderless)
                .help(isIsolated ? "Restore all hidden apps" : "Hide the other apps on the host")
                
                // Stream button (switches LocalCast capture)
                Button {
                    session.requestStreamApp(processID: app.processID, appName: app.name)
                } label: {
                    Image(systemName: "play.circle")
                        .foregroundStyle(.green)
                }
                .buttonStyle(.borderless)
                .help("Stream this app via LocalCast")
                
                // Expand for windows
                if app.windows.count > 1 {
                    Button {
                        withAnimation {
                            expandedAppID = expandedAppID == app.processID ? nil : app.processID
                        }
                    } label: {
                        Image(systemName: expandedAppID == app.processID ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            
            // Expanded windows
            if expandedAppID == app.processID {
                ForEach(app.windows, id: \.windowID) { window in
                    HStack {
                        Image(systemName: "macwindow")
                            .frame(width: 20)
                            .foregroundStyle(.secondary)
                            .font(.caption)
                        
                        Text(window.title)
                            .font(.caption)
                            .lineLimit(1)
                        
                        Spacer()
                        
                        Text("\(window.width) x \(window.height)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        
                        Button {
                            session.requestStreamWindow(windowID: window.windowID, windowTitle: "\(app.name) - \(window.title)")
                        } label: {
                            Image(systemName: "play.circle")
                                .foregroundStyle(.green)
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Stream this window")
                    }
                    .padding(.horizontal, 12)
                    .padding(.leading, 24)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.03))
                }
            }
        }
    }
}
