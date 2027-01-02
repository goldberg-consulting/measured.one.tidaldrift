import AppKit
import SwiftUI

@MainActor
final class NetworkCheckWindow: NSObject, NSWindowDelegate {
    static let shared = NetworkCheckWindow()
    private var window: NSWindow?

    func show() {
        if let window {
            AppWindowPresentation.presentStandardWindow(window)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Network Check"
        window.contentView = NSHostingView(rootView: NetworkCheckView(model: .shared))
        window.contentMinSize = NSSize(width: 460, height: 420)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        self.window = window
        AppWindowPresentation.presentStandardWindow(window)
    }

    func windowWillClose(_ notification: Notification) {
        NetworkCheckModel.shared.panelClosed()
        // Dropping the content cancels the view's refresh task.
        window?.contentView = nil
        window = nil
    }
}

struct NetworkCheckView: View {
    @ObservedObject var model: NetworkCheckModel
    @State private var copied = false
    @State private var manualRefresh: Task<Void, Never>?

    static let localNetworkSettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    summary
                    linkSection
                    serviceSection
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .task {
            await model.refreshPanel()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { model.refreshLiveValues() }
            }
        }
        .onDisappear {
            manualRefresh?.cancel()
            model.panelClosed()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // The user may be coming back from System Settings.
            if model.permission == .denied || model.permission == .unknown { model.probePermission() }
        }
    }

    @ViewBuilder
    private var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.input.inspection == nil {
                Label("Checking network…", systemImage: "network")
            } else if model.statuses.isEmpty {
                if let route = model.input.trustedRoute {
                    Label("Connected to \(route.network.displayName)", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                } else {
                    Label("This network isn’t trusted yet", systemImage: "exclamationmark.shield")
                        .font(.headline)
                    Button("Open Security Settings") { MenuBarStatusActions.openSettings(.security) }
                }
            }
            ForEach(model.statuses) { status in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: status.symbol).foregroundStyle(.orange).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(status.title).font(.headline)
                        Text(status.detail).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private var linkSection: some View {
        section("Local network") {
            let links = model.input.inspection?.links ?? []
            if links.isEmpty {
                NetworkCheckRow(title: "Interface", value: model.input.inspection == nil ? "Checking…" : "No Wi-Fi or Ethernet",
                                level: model.input.inspection == nil ? .neutral : .problem)
                Divider()
                NetworkCheckRow(title: "Gateway", value: "None", level: .neutral)
                Divider()
                NetworkCheckRow(title: "Local subnet route", value: "None", level: .neutral)
            }
            ForEach(links) { link in
                if link.id != links.first?.id { Divider() }
                NetworkCheckRow(title: "Interface", value: "\(link.kind.label) (\(link.interface))",
                                detail: "\(link.address) in \(link.subnet)", level: .good)
                Divider()
                NetworkCheckRow(title: "Gateway", value: link.gateway ?? "Not found",
                                detail: link.gateway != nil && !link.gatewayResolved ? "The router hasn’t answered yet." : nil,
                                level: link.gateway == nil ? .problem : (link.gatewayResolved ? .good : .warning))
                Divider()
                NetworkCheckRow(title: "Local subnet route", value: link.routeSummary,
                                detail: link.tunnelInterface == nil ? nil : "Allow local network access in your VPN app.",
                                level: routeLevel(link.subnetRoute))
            }
            if let inspection = model.input.inspection, !inspection.tunnelInterfaces.isEmpty || inspection.tunnelCarriesDefaultRoute {
                Divider()
                NetworkCheckRow(title: "VPN",
                                value: inspection.tunnelInterfaces.isEmpty ? "Active" : inspection.tunnelInterfaces.joined(separator: ", "),
                                detail: inspection.tunnelCarriesDefaultRoute ? "Internet traffic goes through the VPN." : nil,
                                level: .neutral)
            }
        }
    }

    private func routeLevel(_ route: NetworkCheckLink.SubnetRoute) -> NetworkCheckRow.Level {
        switch route {
        case .direct: return .good
        case .tunnel: return .problem
        case .other: return .warning
        case .unknown: return .neutral
        }
    }

    private var serviceSection: some View {
        section("TidalDrift") {
            NetworkCheckRow(title: "LocalCast Host", value: hostValue, detail: trustDetail,
                            level: model.input.trustedRoute == nil ? .warning : .neutral)
            Divider()
            let bonjour = NetworkCheckBonjourState(model.input)
            NetworkCheckRow(title: "Bonjour registration", value: bonjour.summary,
                            detail: "Peer discovery: \(model.peerBeaconActive ? "on" : "off")",
                            level: bonjour == .registered ? .good : (bonjour == .failed ? .problem : .neutral))
            Divider()
            NetworkCheckRow(title: "Local Network permission", value: model.permission.summary,
                            detail: model.permission.detail, level: permissionLevel,
                            action: model.permission == .denied || model.permission == .unknown
                                ? ("Open Settings", { AppWindowPresentation.openSystemSettings(urlString: Self.localNetworkSettingsURL) })
                                : nil)
            Divider()
            if let error = model.udpError {
                NetworkCheckRow(title: "Last UDP send error", value: error.message,
                                detail: ["\(error.date.formatted(date: .omitted, time: .standard)) · \(error.count) since launch",
                                         error.hint].compactMap { $0 }.joined(separator: "\n"),
                                level: .warning)
            } else {
                NetworkCheckRow(title: "Last UDP send error", value: "None", level: .good)
            }
        }
    }

    private var hostValue: String {
        if model.input.isHosting { return "On" }
        if model.input.isRecoveringHosting { return "Paused" }
        return model.input.isStartingHosting ? "Starting…" : "Off"
    }

    private var trustDetail: String {
        guard let route = model.input.trustedRoute else { return "No trusted network is active" }
        return "Trusted: \(route.network.displayName) · \(route.source)"
    }

    private var permissionLevel: NetworkCheckRow.Level {
        switch model.permission {
        case .allowed, .notRequired: return .good
        case .denied: return .problem
        case .unknown: return .warning
        case .checking: return .neutral
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0, content: content)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2)))
        }
    }

    private var footer: some View {
        HStack {
            Button {
                manualRefresh?.cancel()
                manualRefresh = Task { await model.refreshPanel() }
            } label: {
                Label("Check Again", systemImage: "arrow.clockwise")
            }
            .disabled(model.isRefreshing)
            if model.isRefreshing { ProgressView().controlSize(.small) }
            Spacer()
            Button {
                copied = MenuBarStatusClipboard.copy(model.report().text)
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            } label: {
                Label(copied ? "Copied" : "Copy Diagnostics", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .help("Copies these results, including local IP addresses. Passwords and keys are left out.")
        }
        .padding(12)
    }
}

struct NetworkCheckRow: View {
    enum Level {
        case good, warning, problem, neutral

        var symbol: String {
            switch self {
            case .good: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .problem: return "xmark.octagon.fill"
            case .neutral: return "circle.dashed"
            }
        }

        var color: Color {
            switch self {
            case .good: return .green
            case .warning: return .orange
            case .problem: return .red
            case .neutral: return .secondary
            }
        }
    }

    let title: String
    let value: String
    var detail: String?
    let level: Level
    var action: (title: String, run: () -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: level.symbol)
                .foregroundStyle(level.color)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(title).frame(width: 170, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(value).textSelection(.enabled)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let action {
                    Button(action.title, action: action.run).controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .accessibilityElement(children: .contain)
    }
}
