import AppKit
import SwiftUI

/// Starts at most one new session for a disconnected viewer, through the
/// same connect path the menu uses.
@MainActor
final class ViewerReconnectController: ObservableObject {
    struct Environment {
        /// Runs while the old window is still open, so a failure can be shown there.
        var preflight: @MainActor () async throws -> Void
        var resolve: @MainActor (DiscoveredDevice) -> DiscoveredDevice
        /// Must retire the old viewer; `LocalCastService.connect` closes it.
        var connect: @MainActor (DiscoveredDevice) async throws -> Void
        var isClosed: @MainActor () -> Bool
        var close: @MainActor () -> Void
        var reportDetachedFailure: @MainActor (DiscoveredDevice, Error) -> Void
    }

    @Published private(set) var isReconnecting = false
    @Published private(set) var errorMessage: String?
    private(set) var didReconnect = false
    private let device: DiscoveredDevice
    var environment: Environment?

    init(device: DiscoveredDevice, environment: Environment? = nil) {
        self.device = device
        self.environment = environment
    }

    @discardableResult
    func reconnect() -> Task<Void, Never>? {
        guard let environment, !isReconnecting, !didReconnect, !environment.isClosed() else { return nil }
        isReconnecting = true
        errorMessage = nil
        // The task keeps this controller alive after the old window closes.
        return Task { @MainActor in
            defer { isReconnecting = false }
            var started = false
            do {
                try await environment.preflight()
                guard !environment.isClosed() else { return }
                started = true
                try await environment.connect(environment.resolve(device))
                didReconnect = true
                if !environment.isClosed() { environment.close() }
            } catch is CancellationError {
                return
            } catch {
                if environment.isClosed() {
                    if started { environment.reportDetachedFailure(device, error) }
                } else {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    func close() {
        environment?.close()
    }

    /// Prefer the current discovery record so a changed address is used.
    nonisolated static func currentDevice(for device: DiscoveredDevice, in devices: [DiscoveredDevice]) -> DiscoveredDevice {
        devices.first { $0.identityKey == device.identityKey && $0.supportsLocalCast } ?? device
    }

    static func liveEnvironment(for viewer: LocalCastViewerWindowController) -> Environment {
        Environment(
            preflight: { try await TrustedNetworks.shared.requireTrust() },
            resolve: { currentDevice(for: $0, in: NetworkDiscoveryService.shared.discoveredDevices) },
            connect: { device in
                await WakeOnLANService.shared.prepareForConnection(to: device, service: .localCast)
                let controller = try await LocalCastService.shared.connect(to: device)
                controller.showWindow(nil)
                controller.window?.orderFrontRegardless()
            },
            isClosed: { [weak viewer] in viewer?.didCleanup ?? true },
            close: { [weak viewer] in viewer?.close() },
            reportDetachedFailure: { device, error in
                MenuBarStatusAlert.present(title: "Couldn’t reconnect to \(device.displayName)",
                                           error: error, context: .localCast, device: device)
            }
        )
    }
}

struct ViewerReconnectActions: View {
    @ObservedObject var controller: ViewerReconnectController
    var shortcutsEnabled = true

    var body: some View {
        VStack(spacing: 10) {
            if let error = controller.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button("Close") { controller.close() }
                    .keyboardShortcut(shortcutsEnabled ? .cancelAction : nil)
                Button(controller.isReconnecting ? "Reconnecting…" : "Reconnect") { controller.reconnect() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(shortcutsEnabled ? .defaultAction : nil)
                    .disabled(controller.isReconnecting)
            }
            .controlSize(.large)
        }
    }
}

struct ViewerReconnectOverlay: View {
    let reason: String
    let controller: ViewerReconnectController
    var shortcutsEnabled = true

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(spacing: 8) {
                Text("Disconnected")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(reason)
                    .font(.system(.body, design: .rounded))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewerReconnectActions(controller: controller, shortcutsEnabled: shortcutsEnabled)
        }
        .padding(32)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .frame(maxWidth: 420)
    }
}
