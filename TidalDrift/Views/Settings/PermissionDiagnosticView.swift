import SwiftUI
import ApplicationServices
import CoreGraphics

struct PermissionDiagnosticView: View {
    @StateObject private var healthService = PermissionHealthService.shared
    @State private var showConfirmation = false
    @State private var resultMessage: String?
    @State private var screenRecordingGranted = false
    @State private var accessibilityGranted = false
    @State private var inputMonitoringGranted = false
    @State private var showAdvancedReset = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                livePermissionsSection

                if let result = healthService.lastResetResult {
                    resultSection(result)
                }

                troubleshootingSection
            }
            .padding()
        }
        .frame(minWidth: 500, minHeight: 420)
        .onAppear { refreshPermissionStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissionStatus()
        }
        .alert("Reset All TidalDrift Permissions?", isPresented: $showConfirmation) {
            Button("Reset Now", role: .destructive) {
                Task {
                    let result = await healthService.fixAllPermissions()
                    resultMessage = result.message
                    refreshPermissionStatus()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This resets macOS permission grants for:\n"
                + "• Screen Recording\n• Local Network\n• Accessibility\n• Input Monitoring\n\n"
                + "Quit and reopen TidalDrift afterward to re-grant permissions cleanly."
            )
        }
    }

    private var livePermissionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("macOS Permissions")
                        .font(.headline)
                    Text("Live status of the permissions TidalDrift uses for hosting, remote input, and LAN discovery.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    refreshPermissionStatus()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            VStack(spacing: 0) {
                PermissionStatusRow(
                    icon: "video.fill",
                    iconColor: .blue,
                    title: "Screen Recording",
                    detail: "Required to host LocalCast streams",
                    state: screenRecordingGranted ? .granted : .missing,
                    actionTitle: "Open Settings"
                ) {
                    openSystemPreferences("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                }

                Divider().padding(.leading, 40)

                PermissionStatusRow(
                    icon: "hand.raised.fill",
                    iconColor: .purple,
                    title: "Accessibility",
                    detail: "Required on host for remote mouse, keyboard, and Finder file drops",
                    state: accessibilityGranted ? .granted : .missing,
                    actionTitle: "Grant"
                ) {
                    AppWindowPresentation.requestAccessibilityAndOpenSettings()
                    refreshPermissionStatus()
                }

                Divider().padding(.leading, 40)

                PermissionStatusRow(
                    icon: "keyboard",
                    iconColor: .indigo,
                    title: "Input Monitoring",
                    detail: "Optional on viewer: forwards system shortcuts while streaming",
                    state: inputMonitoringGranted ? .granted : .optionalMissing,
                    actionTitle: "Open Settings"
                ) {
                    openSystemPreferences("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
                }

                Divider().padding(.leading, 40)

                PermissionStatusRow(
                    icon: "network",
                    iconColor: .teal,
                    title: "Local Network",
                    detail: "Required to discover nearby Macs and Linux peers on your LAN",
                    state: .systemManaged,
                    actionTitle: "Open Settings"
                ) {
                    openSystemPreferences(NetworkCheckView.localNetworkSettingsURL)
                }

                Divider().padding(.leading, 40)

                PermissionStatusRow(
                    icon: "stethoscope",
                    iconColor: .orange,
                    title: "Network Check",
                    detail: "See why discovery or LocalCast hosting is blocked on this network",
                    state: .systemManaged,
                    actionTitle: "Open"
                ) {
                    NetworkCheckWindow.shared.show()
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
        }
    }

    private var troubleshootingSection: some View {
        DisclosureGroup("Troubleshooting & Permission Reset", isExpanded: $showAdvancedReset) {
            VStack(alignment: .leading, spacing: 14) {
                Text("If macOS permissions become stuck after an update or reinstall, resetting clears cached TCC entries so you can re-grant them cleanly.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    Button {
                        showConfirmation = true
                    } label: {
                        HStack(spacing: 8) {
                            if healthService.isResetting {
                                ProgressView().scaleEffect(0.7)
                            } else {
                                Image(systemName: "wrench.and.screwdriver.fill")
                            }
                            Text("Reset All Permissions…")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(healthService.isResetting)

                    Button {
                        openSystemPreferences("x-apple.systempreferences:com.apple.preference.sharing")
                    } label: {
                        Label("Open Sharing Settings", systemImage: "rectangle.on.rectangle")
                    }
                    .buttonStyle(.bordered)
                }

                if let message = resultMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 8)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    @ViewBuilder
    private func resultSection(_ result: PermissionHealthService.ResetResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Last Reset Attempt")
                .font(.headline)

            Text("At \(result.timestamp.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                ResultRow(label: "Screen Recording Reset", success: result.screenRecordingReset)
                ResultRow(label: "Local Network Reset", success: result.localNetworkReset)
                ResultRow(label: "Accessibility Reset", success: result.accessibilityReset)
                ResultRow(label: "Input Monitoring Reset", success: result.inputMonitoringReset)
            }
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private func refreshPermissionStatus() {
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        accessibilityGranted = AXIsProcessTrusted()
        inputMonitoringGranted = CGPreflightListenEventAccess()
    }

    private func openSystemPreferences(_ url: String) {
        AppWindowPresentation.openSystemSettings(urlString: url)
    }
}

private struct PermissionStatusRow: View {
    enum State {
        case granted
        case missing
        case optionalMissing
        case systemManaged
    }

    let icon: String
    let iconColor: Color
    let title: String
    let detail: String
    let state: State
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(iconColor)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            switch state {
            case .granted:
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.green)
            case .missing:
                HStack(spacing: 8) {
                    Label("Needed", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.orange)
                    Button(actionTitle, action: action)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            case .optionalMissing:
                HStack(spacing: 8) {
                    Text("Optional")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button(actionTitle, action: action)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            case .systemManaged:
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

struct ResultRow: View {
    let label: String
    let success: Bool

    var body: some View {
        HStack {
            Image(systemName: success ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(success ? .green : .red)
            Text(label)
                .font(.subheadline)
            Spacer()
        }
    }
}

struct PermissionDiagnosticView_Previews: PreviewProvider {
    static var previews: some View {
        PermissionDiagnosticView()
    }
}
