import AppKit
import Combine
import SwiftUI

@MainActor
enum MenuBarStatusActions {
    static func afterMenuCloses(_ action: @escaping @MainActor () -> Void) {
        let run = { MainActor.assumeIsolated { action() } }
        if let delegate = NSApp.delegate as? AppDelegate {
            delegate.runAfterMenuDismissed(run)
        } else {
            run()
        }
    }

    static func openSettings(_ tab: SettingsTab) {
        UserDefaults.standard.set(tab.rawValue, forKey: "settingsSelectedTab")
        (NSApp.delegate as? AppDelegate)?.showSettingsWindow(nil)
    }
}

enum MenuBarStatusClipboard {
    @discardableResult
    static func copy(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}

/// This Mac's address in the menu header. Click to copy.
struct MenuBarStatusAddress: View {
    let address: String
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        content
            // Covers every way the menu panel opens, including the context menu.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                guard let panel = note.object as? NSPanel, panel.level == .statusBar else { return }
                AppState.shared.refreshForMenu()
            }
            .onReceive(TrustedNetworks.shared.$active.removeDuplicates().receive(on: DispatchQueue.main)) { _ in
                AppState.shared.refreshLocalAddress()
            }
    }

    @ViewBuilder
    private var content: some View {
        if NetworkCheckAddress.isCopyable(address) {
            Button(action: copy) {
                HStack(spacing: 4) {
                    Text(address)
                        .font(.system(size: 11, design: .monospaced))
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9))
                        .foregroundColor(copied ? .green : .secondary)
                    if copied {
                        Text("Copied").font(.system(size: 10))
                    }
                }
                .foregroundColor(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copy this Mac’s IP address")
            .accessibilityLabel("IP address \(address)")
            .accessibilityValue(copied ? "Copied" : "")
            .accessibilityHint("Copies the address")
        } else {
            Text("No network address")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private func copy() {
        guard MenuBarStatusClipboard.copy(address) else { return }
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}

/// Explains why LocalCast hosting is blocked, paused, or impaired.
struct MenuBarStatusList: View {
    @ObservedObject private var model = NetworkCheckModel.shared
    @ObservedObject private var trust = TrustedNetworks.shared

    private var isBlocked: Bool { trust.active == nil && trust.inventory.home.isEmpty }

    var body: some View {
        if isBlocked || !model.statuses.isEmpty {
            list
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isBlocked && model.input.inspection == nil {
                Label("Checking network…", systemImage: "shield")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            ForEach(model.statuses) { status in
                row(status)
            }
            HStack(spacing: 10) {
                Button("Network Check…") {
                    MenuBarStatusActions.afterMenuCloses { NetworkCheckWindow.shared.show() }
                }
                .buttonStyle(.link)
                if isBlocked {
                    Button("Retry") {
                        trust.refreshForMenu()
                        model.inspect()
                    }
                    .buttonStyle(.link)
                    .disabled(trust.checking)
                }
            }
            .font(.system(size: 11))
            .padding(.leading, 20)
        }
    }

    private func row(_ status: NetworkCheckStatus) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: status.symbol)
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .frame(width: 14)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(status.title)
                    .font(.system(size: 11, weight: .medium))
                Text(status.detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            if status.isRecovery {
                Button("Cancel") { model.cancelRecovery() }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                    .help("Stop waiting and leave LocalCast Host off")
                    .accessibilityLabel("Cancel resuming LocalCast Host")
            } else if case .hostingError = status {
                Button {
                    model.dismissHostingError()
                } label: {
                    Image(systemName: "xmark").font(.system(size: 9))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Dismiss")
                .accessibilityLabel("Dismiss hosting error")
            }
        }
    }
}
