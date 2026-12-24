import SwiftUI
import ApplicationServices
import CoreGraphics

struct LocalCastSetupView: View {
    @ObservedObject var viewModel: OnboardingViewModel
    @ObservedObject private var trust = TrustedNetworks.shared
    @State private var screenRecordingGranted = false
    @State private var accessibilityGranted = false

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                headerSection
                trustedNetworkCard
                permissionsCard
            }
            .padding(.vertical, 8)
        }
        .onAppear {
            refreshPermissions()
            Task { await trust.refresh() }
        }
    }

    private var headerSection: some View {
        VStack(spacing: 10) {
            Image(systemName: "bolt.shield.fill")
                .font(.system(size: 46))
                .foregroundStyle(
                    LinearGradient(
                        colors: [.purple, .blue],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            Text("LocalCast & Permissions")
                .font(.system(size: 26, weight: .bold, design: .rounded))

            Text("Trust your current LAN and grant macOS permissions for fast, encrypted Mac-to-Mac streaming.")
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var trustedNetworkCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Trusted Network", systemImage: "lock.shield")
                    .font(.headline)
                Spacer()
                Button("Refresh") {
                    Task { await trust.refresh() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(trust.checking)
            }

            if trust.checking {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.7)
                    Text("Checking current network…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else if let route = trust.active {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text("Trusted: \(route.network.displayName) (\(route.source))")
                        .font(.subheadline)
                        .foregroundColor(.green)
                }
            } else if !trust.inventory.networks.isEmpty {
                ForEach(trust.inventory.networks) { lan in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(lan.title)
                                .font(.subheadline.weight(.medium))
                            Text("\(lan.media) · Gateway \(lan.network.gateway)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Trust This Network") {
                            trust.trust(lan)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            } else {
                Text("Connect to your local Wi-Fi or Ethernet network to trust its gateway for LocalCast.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private var permissionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("macOS Permissions", systemImage: "hand.raised")
                    .font(.headline)
                Spacer()
                Button("Check Again") {
                    refreshPermissions()
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundColor(.accentColor)
            }

            permissionRow(
                icon: "video.fill",
                color: .blue,
                title: "Screen Recording",
                subtitle: "Needed if you want to host LocalCast from this Mac",
                granted: screenRecordingGranted
            ) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }

            Divider()

            permissionRow(
                icon: "hand.raised.fill",
                color: .purple,
                title: "Accessibility",
                subtitle: "Needed on host for remote mouse, keyboard, and file drops",
                granted: accessibilityGranted
            ) {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                AXIsProcessTrustedWithOptions(options)
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }

            Text("You can skip permissions now if this Mac will only view other computers, and enable them anytime in Settings → Diagnostics.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private func permissionRow(
        icon: String,
        color: Color,
        title: String,
        subtitle: String,
        granted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundColor(color)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(subtitle).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.green)
            } else {
                Button("Grant", action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func refreshPermissions() {
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        accessibilityGranted = AXIsProcessTrusted()
    }
}
