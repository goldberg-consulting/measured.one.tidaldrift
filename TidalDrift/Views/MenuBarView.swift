import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var localCast = LocalCastService.shared
    @ObservedObject private var trust = TrustedNetworks.shared
    @ObservedObject private var clipboardPreferences = ClipboardSyncPreferences.shared
    @ObservedObject private var discovery = NetworkDiscoveryService.shared
    @ObservedObject private var transferInbox = TidalTransferInbox.shared
    @AppStorage(TidalDropService.legacyPreference) private var allowLegacyDrops = false
    @State private var isTogglingLocalCast = false
    @State private var isEditingName = false
    @State private var editingNameText = ""
    @State private var hostApps: [RemoteAppInfo] = []
    @State private var isLoadingHostApps = false

    @AppStorage("menuPinnedDevices") private var pinnedDevices = Data()
    @AppStorage("menuBarDevicesExpanded") private var isDevicesExpanded = false
    @State private var deviceSearch = ""
    @FocusState private var isSearchFocused: Bool
    var availableScreenHeight: CGFloat = 900
    @ObservedObject var keyboard = MenuBarKeyboardController()

    private var otherDevices: [DiscoveredDevice] {
        appState.discoveredDevices.filter { !$0.isCurrentDevice }
    }

    private var currentDeviceIndex: DeviceMenuIndex {
        DeviceMenuIndex(data: pinnedDevices)
    }

    private var currentDevicePresentation: MenuBarDeviceListPresentation<DiscoveredDevice> {
        MenuBarDeviceListPolicy.default.presentation(
            allDevices: otherDevices,
            menuIndex: currentDeviceIndex,
            searchQuery: deviceSearch,
            isExpanded: isDevicesExpanded,
            screenVisibleHeight: availableScreenHeight
        )
    }

    private var visibleDeviceIDs: [UUID] {
        currentDevicePresentation.visibleDevices.map(\.id)
    }
    
    private var localDisplayName: String {
        let custom = appState.settings.tidalDriftDisplayName
        return custom.isEmpty ? appState.computerName : custom
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            Divider().padding(.vertical, 6)

            devicesSection

            Divider().padding(.vertical, 6)

            localCastSection

            Divider().padding(.vertical, 6)

            KeepAwakeMenuBox()

            Divider().padding(.vertical, 6)

            actionsSection
        }
        .padding(12)
        // Fill the panel width, but keep the natural vertical size. AppDelegate
        // asks the hosting view for `fittingSize` and sizes the NSPanel to
        // match; forcing maxHeight here reintroduces a blank tail.
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            syncKeyboardBindings()
            focusSearchOnOpen()
        }
        .onChange(of: keyboard.openToken) { _ in
            syncKeyboardBindings()
            focusSearchOnOpen()
        }
        .onChange(of: visibleDeviceIDs) { ids in
            keyboard.updateVisibleDeviceIDs(ids)
        }
        .onChange(of: isEditingName) { editing in
            keyboard.isEditingLocalName = editing
        }
    }

    private func syncKeyboardBindings() {
        keyboard.updateVisibleDeviceIDs(visibleDeviceIDs)
        keyboard.onCancelLocalNameEdit = {
            isEditingName = false
        }
        keyboard.onConnectSelected = { deviceID in
            guard let device = currentDevicePresentation.visibleDevices.first(where: { $0.id == deviceID }) else {
                return
            }
            MenuBarDeviceConnector.connectPrimary(to: device)
        }
    }

    private func focusSearchOnOpen() {
        guard !isEditingName else { return }
        DispatchQueue.main.async {
            isSearchFocused = true
        }
    }
    
    // MARK: - Header
    
    private var headerSection: some View {
        HStack(spacing: 10) {
            Image(systemName: "desktopcomputer")
                .font(.title3)
                .foregroundColor(.accentColor)
            
            VStack(alignment: .leading, spacing: 2) {
                if isEditingName {
                    HStack(spacing: 4) {
                        TextField("Display name", text: $editingNameText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                            .frame(maxWidth: 160)
                            .onSubmit { commitNameEdit() }
                        Button(action: { commitNameEdit() }) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                                .font(.system(size: 14))
                        }
                        .buttonStyle(.plain)
                        Button(action: { isEditingName = false }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                                .font(.system(size: 14))
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    HStack(spacing: 4) {
                        Text(localDisplayName)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Button(action: {
                            editingNameText = appState.settings.tidalDriftDisplayName.isEmpty
                                ? appState.computerName
                                : appState.settings.tidalDriftDisplayName
                            isEditingName = true
                        }) {
                            Image(systemName: "pencil")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Rename this Mac on the TidalDrift network")
                    }
                }
                Text(appState.localIPAddress)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            HStack(spacing: 6) {
                StatusDot(
                    on: appState.screenSharingEnabled,
                    label: "Screen",
                    tooltip: appState.screenSharingEnabled
                        ? "macOS Screen Sharing is on — click to open Network settings"
                        : "macOS Screen Sharing is off — click to open Network settings"
                ) {
                    (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                        UserDefaults.standard.set(SettingsTab.network.rawValue, forKey: "settingsSelectedTab")
                        (NSApp.delegate as? AppDelegate)?.showSettingsWindow(nil)
                    }
                }
                StatusDot(
                    on: appState.fileSharingEnabled,
                    label: "File",
                    tooltip: appState.fileSharingEnabled
                        ? "macOS File Sharing is on — click to open Network settings"
                        : "macOS File Sharing is off — click to open Network settings"
                ) {
                    (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                        UserDefaults.standard.set(SettingsTab.network.rawValue, forKey: "settingsSelectedTab")
                        (NSApp.delegate as? AppDelegate)?.showSettingsWindow(nil)
                    }
                }
                let transferReady = transferInbox.enabled || allowLegacyDrops
                StatusDot(
                    on: transferReady,
                    label: "Transfer",
                    tooltip: transferReady
                        ? "Tidal Transfer is accepting incoming files — click to open"
                        : "Tidal Transfer inbox is paused — click to open and allow incoming batches"
                ) {
                    (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                        TidalTransferWindow.shared.show()
                    }
                }
            }
        }
    }
    
    private func commitNameEdit() {
        let trimmed = editingNameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDefault = trimmed.isEmpty || trimmed == appState.computerName
        appState.settings.tidalDriftDisplayName = isDefault ? "" : trimmed
        isEditingName = false
        if appState.settings.peerDiscoveryEnabled {
            TidalDriftPeerService.shared.restartAdvertising()
        }
        LocalCastService.shared.refreshAdvertisementIfHosting()
    }
    
    // MARK: - LocalCast
    
    private var localCastSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.fill")
                    .foregroundColor(localCast.isHosting ? .yellow : .secondary)
                    .font(.system(size: 12))
                Text("LocalCast Host")
                    .font(.system(size: 12, weight: .medium))
                Spacer()

                Menu {
                    Button {
                        editHostPasswordFromMenu()
                    } label: {
                        Label(
                            localCast.isHosting ? "Change Host Password…" : "Set Host Password…",
                            systemImage: "key"
                        )
                    }
                    .disabled(localCast.isStartingHosting || isTogglingLocalCast)

                    Button {
                        (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                            UserDefaults.standard.set(SettingsTab.security.rawValue, forKey: "settingsSelectedTab")
                            (NSApp.delegate as? AppDelegate)?.showSettingsWindow(nil)
                        }
                    } label: {
                        Label("Manage Trusted Networks…", systemImage: "lock.shield")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Host password and network options")
                .accessibilityLabel("Host options")
                
                if isTogglingLocalCast || localCast.isStartingHosting {
                    ProgressView().scaleEffect(0.6).frame(width: 36)
                } else {
                    Toggle("", isOn: Binding(
                        get: { localCast.isHosting },
                        set: { newValue in
                            if newValue {
                                (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                                    startMetalHosting()
                                }
                            } else {
                                localCast.stopHosting()
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .scaleEffect(0.65)
                    .labelsHidden()
                    .disabled(!localCast.isHosting && (trust.checking || trust.active == nil))
                }
            }

            MetalNetworkStatus()
                .padding(.leading, 18)

            if localCast.isHosting {
                shareTargetPicker
                localCastAuthControl

                Text(localCast.viewerStatus)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .padding(.leading, 20)
            }

            HStack {
                Image(systemName: "doc.on.clipboard")
                    .frame(width: 14)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Text("Clipboard Sync")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                Toggle("", isOn: $clipboardPreferences.isEnabled)
                    .toggleStyle(.switch)
                    .scaleEffect(0.58)
                    .labelsHidden()
            }
            .padding(.leading, 18)
            .help("Sync copied text, images, and files during password-protected streaming sessions")
        }
    }

    private func editHostPasswordFromMenu() {
        (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
            Task { @MainActor in
                let alert = NSAlert()
                do {
                    try await localCast.editHostPassword()
                    alert.messageText = "Host password saved"
                    alert.informativeText = localCast.isHosting
                        ? "Reconnect your devices using the new password."
                        : "Turn on LocalCast Host on a trusted network to connect."
                } catch is CancellationError {
                    return
                } catch {
                    alert.messageText = "LocalCast"
                    alert.informativeText = error.localizedDescription
                }
                alert.runModal()
            }
        }
    }

    private func startMetalHosting() {
        isTogglingLocalCast = true
        Task { @MainActor in
            defer { isTogglingLocalCast = false }
            do {
                try await localCast.startHostingInteractively()
            } catch is CancellationError {
                return
            } catch LocalCastError.permissionDenied(let permission) {
                let message = LocalCastError.permissionDenied(permission).localizedDescription
                (NSApp.delegate as? AppDelegate)?.showMetalStreamingPermissionAlert(message: message)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn’t start LocalCast"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    private var localCastAuthControl: some View {
        Label("Encrypted · Password protected", systemImage: "lock.fill")
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .padding(.leading, 20)
            .help("All LocalCast sessions use AES-256-GCM encryption. Use the options menu above or Settings → Security to change the host password.")
    }

    /// Host-side picker: choose whether to share the whole desktop or a single
    /// app or individual window. Enumeration requires Screen Recording.
    private var shareTargetPicker: some View {
        Menu {
            Button {
                Task { await localCast.shareEntireDesktop() }
            } label: {
                Label("Entire Desktop", systemImage: "display")
            }

            if !hostApps.isEmpty {
                Divider()
                ForEach(hostApps) { app in
                    Menu(app.name) {
                        Button("Share App") {
                            Task { await localCast.shareApp(processID: app.processID, appName: app.name) }
                        }
                        if !app.windows.isEmpty {
                            Divider()
                            ForEach(app.windows) { window in
                                Button(window.title) {
                                    Task {
                                        await localCast.shareWindow(
                                            windowID: CGWindowID(window.windowID),
                                            windowTitle: "\(app.name) — \(window.title)"
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }

            Divider()
            Button {
                loadHostApps()
            } label: {
                Label(isLoadingHostApps ? "Refreshing…" : "Refresh App List", systemImage: "arrow.clockwise")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.inset.filled.on.rectangle")
                    .font(.system(size: 10))
                Text(localCast.isSharing ? "Sharing \(localCast.shareTargetName)" : "Share \(localCast.shareTargetName)")
                    .font(.system(size: 11))
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8))
                    .foregroundColor(.secondary)
            }
        }
        .menuStyle(.borderlessButton)
        .padding(.leading, 20)
        .padding(.trailing, 4)
        .onAppear { if hostApps.isEmpty { loadHostApps() } }
    }

    private func loadHostApps() {
        guard !isLoadingHostApps else { return }
        isLoadingHostApps = true
        Task {
            let apps = await localCast.listShareableApps()
            await MainActor.run {
                hostApps = apps
                isLoadingHostApps = false
            }
        }
    }
    
    // MARK: - Devices
    
    private var devicesSection: some View {
        let index = currentDeviceIndex
        let nearby = otherDevices
        let presentation = currentDevicePresentation
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Nearby Devices")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)

                Text(presentation.countBadgeText)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
                
                Spacer()

                if presentation.canToggleExpansion {
                    Button {
                        toggleDevicesExpanded()
                    } label: {
                        HStack(spacing: 3) {
                            Text(presentation.isExpanded ? "Collapse" : "Expand")
                                .font(.system(size: 10, weight: .medium))
                            Image(systemName: presentation.isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.secondary.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .help(presentation.isExpanded ? "Show fewer nearby devices" : "Show all \(presentation.totalCount) nearby devices")
                    .accessibilityLabel(presentation.isExpanded ? "Collapse nearby devices" : "Expand nearby devices")
                }

                Button {
                    (NSApp.delegate as? AppDelegate)?.rescanNearbyDevices(nil)
                } label: {
                    if discovery.isScanningSubnet {
                        ProgressView()
                            .scaleEffect(0.5)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .disabled(discovery.isScanningSubnet)
                .help("Rescan nearby devices")
                .accessibilityLabel("Rescan nearby devices")

                Button {
                    (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                        (NSApp.delegate as? AppDelegate)?.showAddDeviceWindow(nil)
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Add device by IP address")
                .accessibilityLabel("Add device by IP address")
            }
            .padding(.bottom, 2)
            
            if !nearby.isEmpty || !deviceSearch.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Name, IP address or service", text: $deviceSearch)
                        .textFieldStyle(.plain)
                        .focused($isSearchFocused)
                        .accessibilityLabel("Search nearby devices")
                    if !deviceSearch.isEmpty {
                        Button { deviceSearch = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear device search")
                    }
                }
                .font(.system(size: 12))
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
            if presentation.visibleDevices.isEmpty {
                HStack {
                    Spacer()
                    VStack(spacing: 6) {
                        Image(systemName: "network.slash")
                            .font(.title3)
                            .foregroundColor(.secondary.opacity(0.5))
                        Text(nearby.isEmpty ? "No devices found" : "No matching devices")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        if nearby.isEmpty {
                            HStack(spacing: 8) {
                                Button("Rescan") {
                                    (NSApp.delegate as? AppDelegate)?.rescanNearbyDevices(nil)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(discovery.isScanningSubnet)

                                Button("Add by IP…") {
                                    (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                                        (NSApp.delegate as? AppDelegate)?.showAddDeviceWindow(nil)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                    .padding(.vertical, 10)
                    Spacer()
                }
            } else {
                if let viewportHeight = presentation.scrollViewportHeight {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVStack(spacing: 2) {
                                ForEach(presentation.visibleDevices) { device in
                                    deviceRow(for: device, index: index)
                                        .id(device.id)
                                }
                            }
                            .padding(.trailing, 2)
                        }
                        .frame(height: viewportHeight)
                        .onChange(of: keyboard.selectedDeviceID) { selectedID in
                            guard let selectedID else { return }
                            withAnimation(.easeInOut(duration: 0.12)) {
                                proxy.scrollTo(selectedID)
                            }
                        }
                    }
                } else {
                    VStack(spacing: 2) {
                        ForEach(presentation.visibleDevices) { device in
                            deviceRow(for: device, index: index)
                        }
                    }
                }

                if presentation.canToggleExpansion {
                    MenuBarDeviceListToggleRow(
                        title: presentation.isExpanded ? "Show fewer" : "Show all \(presentation.filteredCount) devices",
                        detail: presentation.hiddenCount > 0 ? "+\(presentation.hiddenCount) more" : nil,
                        systemImage: presentation.isExpanded ? "chevron.up" : "chevron.down"
                    ) {
                        toggleDevicesExpanded()
                    }
                }
            }
        }
    }

    private func deviceRow(for device: DiscoveredDevice, index: DeviceMenuIndex) -> some View {
        MenuBarDeviceRow(
            device: device,
            isPinned: index.isPinned(device),
            isKeyboardSelected: keyboard.selectedDeviceID == device.id
        ) {
            var updated = DeviceMenuIndex(data: pinnedDevices)
            updated.toggle(device)
            pinnedDevices = updated.data
        }
    }

    private func toggleDevicesExpanded() {
        withAnimation(.easeInOut(duration: 0.16)) {
            isDevicesExpanded.toggle()
        }
    }
    
    // MARK: - Actions
    
    private var actionsSection: some View {
        VStack(spacing: 2) {
            MenuBarActionButton(
                icon: "iphone.gen3.radiowaves.left.and.right",
                label: "Receive iPhone or iPad Screen…"
            ) {
                (NSApp.delegate as? AppDelegate)?.showMobileReceiver(nil)
            }
            MenuBarActionButton(icon: "shippingbox", label: "Tidal Transfer…") {
                (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                    TidalTransferWindow.shared.show()
                }
            }
            MenuBarActionButton(icon: "gearshape", label: "Settings…") {
                (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                    // Route directly to the AppDelegate instead of walking the
                    // responder chain via NSApp.sendAction. On macOS Sonoma+,
                    // SwiftUI synthesises a hidden handler for
                    // `showSettingsWindow:` and pops up a phantom Settings
                    // scene (this app deliberately doesn't declare a SwiftUI
                    // `Settings` scene — we manage the window manually).
                    // That phantom window becomes key and silently absorbs
                    // every subsequent menu-bar click, making the app look
                    // frozen. Direct delegate dispatch bypasses SwiftUI's
                    // interception and always reaches our showSettings().
                    (NSApp.delegate as? AppDelegate)?.showSettingsWindow(nil)
                }
            }
            
            Divider().padding(.vertical, 2)
            
            MenuBarActionButton(icon: "power", label: "Quit TidalDrift") {
                (NSApp.delegate as? AppDelegate)?.requestQuit(nil)
            }
        }
    }
}

// MARK: - Compact Status Dot

struct StatusDot: View {
    let on: Bool
    let label: String
    var tooltip: String = ""
    var action: (() -> Void)?
    
    var body: some View {
        Button {
            action?()
        } label: {
            VStack(spacing: 2) {
                Circle()
                    .fill(on ? Color.green : Color.secondary.opacity(0.3))
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.system(size: 8))
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .help(tooltip)
    }
}

// MARK: - Device List Expand/Collapse Row

private struct MenuBarDeviceListToggleRow: View {
    let title: String
    let detail: String?
    let systemImage: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.primary)
                Spacer()
                if let detail {
                    Text(detail)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isHovering ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Action Button

struct MenuBarActionButton: View {
    let icon: String
    let label: String
    let action: () -> Void
    @State private var isHovering = false
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .frame(width: 16)
                    .font(.system(size: 11))
                Text(label)
                    .font(.system(size: 12))
                Spacer()
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isHovering ? Color.accentColor.opacity(0.1) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Device Row

struct MenuBarDeviceRow: View {
    let device: DiscoveredDevice
    let isPinned: Bool
    var isKeyboardSelected: Bool = false
    let togglePin: () -> Void
    @ObservedObject private var localCast = LocalCastService.shared
    @ObservedObject private var trust = TrustedNetworks.shared
    @State private var isHovering = false
    
    private var showLocalCast: Bool {
        device.supportsLocalCastHost && device.services.contains(.localCast)
    }
    private var showSSH: Bool {
        device.services.contains(.ssh) || device.isTidalDriftPeer
    }
    private var showFileShare: Bool {
        device.supportsFileShare
    }

    private var rowTint: Color {
        .accentColor
    }
    
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: connectPrimary) {
                    HStack(spacing: 8) {
                        ZStack(alignment: .bottomTrailing) {
                            Image(systemName: device.deviceIcon)
                                .font(.system(size: 12))
                                .foregroundColor(rowTint)
                                .frame(width: 18, height: 24)
                            if isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 7))
                                    .foregroundColor(.orange)
                                    .offset(x: 2, y: 1)
                            }
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Text(device.displayName)
                                    .font(.system(size: 12, weight: device.isTidalDriftPeer ? .bold : .medium))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)

                                if let badge = device.peerBadgeLabel {
                                    Text(badge)
                                        .font(.system(size: 8, weight: .bold, design: .rounded))
                                        .foregroundColor(device.isLinuxPeer ? .orange : .accentColor)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(
                                            Capsule()
                                                .fill((device.isLinuxPeer ? Color.orange : Color.accentColor).opacity(0.12))
                                        )
                                }
                            }
                            Text(device.ipAddress)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(showLocalCast ? "Click to connect via LocalCast (fast Mac-to-Mac)" : "Click to open Screen Share (VNC)")
                
                // Inline quick-action buttons (visible on hover)
                if isHovering {
                    HStack(spacing: 4) {
                        QuickActionIcon(icon: "display", color: .blue, tooltip: "Screen Share (VNC)") {
                            connectScreenShare()
                        }
                        
                        if device.supportsLocalCastHost {
                            QuickActionIcon(
                                icon: "bolt.fill",
                                color: .purple,
                                tooltip: showLocalCast
                                    ? "LocalCast (fast Mac-to-Mac)"
                                    : "Start LocalCast (requires LocalCast Host on remote Mac)"
                            ) {
                                (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                                    startMetalStreaming()
                                }
                            }
                        }
                        
                        if showFileShare {
                            QuickActionIcon(icon: "folder", color: .orange, tooltip: "File Share") {
                                connectFileShare()
                            }
                        }
                        
                        if showSSH {
                            QuickActionIcon(icon: "terminal", color: .green, tooltip: "SSH") {
                                connectSSH()
                            }
                        }
                        
                        QuickActionIcon(icon: "info.circle", color: .secondary, tooltip: "Details") {
                            (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                                DeviceDetailWindowManager.shared.showDetail(for: device)
                            }
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                } else {
                    // Always surface the primary connect affordance so rows are
                    // self-explanatory without hovering.
                    HStack(spacing: 5) {
                        if showLocalCast {
                            QuickActionIcon(icon: "bolt.fill", color: .purple, tooltip: "LocalCast (fast Mac-to-Mac)") {
                                (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                                    startMetalStreaming()
                                }
                            }
                        } else {
                            QuickActionIcon(icon: "display", color: .blue, tooltip: "Screen Share (VNC)") {
                                connectScreenShare()
                            }
                        }
                        Circle()
                            .fill(device.isOnline ? Color.green : Color.secondary.opacity(0.3))
                            .frame(width: 6, height: 6)
                    }
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(
                        Color.accentColor.opacity(
                            isKeyboardSelected ? 0.18 : (isHovering ? 0.10 : 0)
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(
                        isKeyboardSelected ? Color.accentColor.opacity(0.55) : Color.clear,
                        lineWidth: 1
                    )
            )
            .accessibilityAddTraits(isKeyboardSelected ? [.isSelected] : [])
            .contentShape(Rectangle())
            .contextMenu {
                if device.supportsLocalCastHost {
                    Button(showLocalCast ? "Connect via LocalCast" : "Try LocalCast…") {
                        (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                            startMetalStreaming()
                        }
                    }
                }
                Button("Screen Share (VNC)") { connectScreenShare() }
                if showFileShare {
                    Button("File Share") { connectFileShare() }
                }
                if showSSH {
                    Button("SSH in Terminal") { connectSSH() }
                }
                if device.services.contains(.tidalDrop) {
                    Button("Send Files (Tidal Transfer)…") {
                        (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                            TidalTransferWindow.shared.show()
                        }
                    }
                }
                Button("Device Details…") {
                    (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                        DeviceDetailWindowManager.shared.showDetail(for: device)
                    }
                }
                Divider()
                Button(isPinned ? "Unpin Device" : "Pin Device", action: togglePin)
                Button("Copy IP Address") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(device.ipAddress, forType: .string)
                }
                if device.isManualDevice {
                    Divider()
                    Button("Remove Saved Device", role: .destructive) {
                        NetworkDiscoveryService.shared.removeDevice(ipAddress: device.ipAddress, manualID: device.id)
                    }
                }
            }
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.15)) { isHovering = hovering }
            }
        }
    }

    private func connectPrimary() {
        MenuBarDeviceConnector.connectPrimary(to: device)
    }

    private func connectScreenShare() {
        MenuBarDeviceConnector.connectScreenShare(to: device)
    }

    private func connectFileShare() {
        MenuBarDeviceConnector.connectFileShare(to: device)
    }

    private func connectSSH() {
        MenuBarDeviceConnector.connectSSH(to: device)
    }

    private func startMetalStreaming() {
        MenuBarDeviceConnector.startLocalCast(to: device)
    }
}

enum MenuBarDeviceConnector {
    static func connectPrimary(to device: DiscoveredDevice) {
        if device.supportsLocalCastHost && device.services.contains(.localCast) {
            (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                startLocalCast(to: device)
            }
        } else {
            connectScreenShare(to: device)
        }
    }

    static func connectScreenShare(to device: DiscoveredDevice) {
        let username = DeviceUsernameStore.rememberedUsername(for: device)
        (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
            Task {
                do {
                    try await ScreenShareConnectionService.shared.connect(to: device, username: username)
                    await recordConnection(for: device, type: .screenShare, successful: true)
                } catch is CancellationError {
                    return
                } catch {
                    await recordConnection(for: device, type: .screenShare, successful: false)
                    await presentConnectionError(error, action: "Screen Share", device: device)
                }
            }
        }
    }

    static func connectFileShare(to device: DiscoveredDevice) {
        let username = DeviceUsernameStore.rememberedUsername(for: device)
        (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
            Task {
                do {
                    await WakeOnLANService.shared.prepareForConnection(to: device, service: .fileSharing)
                    try await ScreenShareConnectionService.shared.connectToFileShare(device: device, username: username)
                    await recordConnection(for: device, type: .fileShare, successful: true)
                } catch is CancellationError {
                    return
                } catch {
                    await recordConnection(for: device, type: .fileShare, successful: false)
                    await presentConnectionError(error, action: "File Share", device: device)
                }
            }
        }
    }

    static func connectSSH(to device: DiscoveredDevice) {
        let username = DeviceUsernameStore.rememberedUsername(for: device)
        (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
            Task {
                await WakeOnLANService.shared.prepareForConnection(to: device, service: .ssh)
                ScreenShareConnectionService.shared.connectToSSH(device: device, username: username)
                await recordConnection(for: device, type: .fileShare, successful: true)
            }
        }
    }

    static func startLocalCast(to device: DiscoveredDevice) {
        Task {
            do {
                await WakeOnLANService.shared.prepareForConnection(to: device, service: .localCast)
                let controller = try await LocalCastService.shared.connect(to: device)
                await MainActor.run {
                    AppState.shared.addConnectionRecord(
                        ConnectionRecord(
                            deviceId: device.id,
                            deviceName: device.displayName,
                            deviceIP: device.ipAddress,
                            connectionType: .screenShare,
                            wasSuccessful: true
                        )
                    )
                    controller.showWindow(nil)
                    controller.window?.orderFrontRegardless()
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    AppState.shared.addConnectionRecord(
                        ConnectionRecord(
                            deviceId: device.id,
                            deviceName: device.displayName,
                            deviceIP: device.ipAddress,
                            connectionType: .screenShare,
                            wasSuccessful: false
                        )
                    )
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = "Couldn’t connect to \(device.displayName)"
                    alert.informativeText = error.localizedDescription
                    alert.window.level = .modalPanel
                    alert.runModal()
                }
            }
        }
    }

    @MainActor
    private static func recordConnection(
        for device: DiscoveredDevice,
        type: ConnectionRecord.ConnectionType,
        successful: Bool
    ) {
        AppState.shared.addConnectionRecord(
            ConnectionRecord(
                deviceId: device.id,
                deviceName: device.displayName,
                deviceIP: device.ipAddress,
                connectionType: type,
                wasSuccessful: successful
            )
        )
    }

    @MainActor
    private static func presentConnectionError(
        _ error: Error,
        action: String,
        device: DiscoveredDevice
    ) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Couldn’t start \(action) with \(device.displayName)"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.window.level = .modalPanel
        alert.runModal()
    }
}

// MARK: - Quick Action Icon Button

struct QuickActionIcon: View {
    let icon: String
    let color: Color
    let tooltip: String
    let action: () -> Void
    @State private var isHovering = false
    
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundColor(isHovering ? .white : color)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isHovering ? color : color.opacity(0.15))
                )
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .onHover { isHovering = $0 }
    }
}

struct MenuBarView_Previews: PreviewProvider {
    static var previews: some View {
        MenuBarView()
            .environmentObject(AppState.shared)
    }
}

private struct MetalNetworkStatus: View {
    @ObservedObject private var trust = TrustedNetworks.shared
    @StateObject private var permission = WiFiNamePermission()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if trust.checking {
                Label("Checking network…", systemImage: "shield")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else if let route = trust.active {
                // On a trusted network, keep the status to a single compact
                // badge so Nearby Devices stays above the fold.
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.green)
                    Text(route.tunnel ? "Trusted VPN · \(route.network.displayName)" : "Trusted network · \(route.network.displayName)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Manage") {
                        (NSApp.delegate as? AppDelegate)?.runAfterMenuDismissed {
                            UserDefaults.standard.set(SettingsTab.security.rawValue, forKey: "settingsSelectedTab")
                            (NSApp.delegate as? AppDelegate)?.showSettingsWindow(nil)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10))
                }
                .help("Allowed via \(route.source) (\(route.network.mac))")
            } else {
                // Only expand full network verification controls when hosting
                // is currently blocked on an untrusted/unverified network.
                ForEach(trust.inventory.networks) { lan in
                    networkRow(lan)
                }
                if trust.inventory.networks.contains(where: { $0.wifi && $0.names.isEmpty }) {
                    if permission.denied {
                        Text("Allow Location Services for TidalDrift to see Wi-Fi names.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Show Wi-Fi names…") {
                            NSApp.activate(ignoringOtherApps: true)
                            permission.request()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .help("macOS requires Location Services permission to show Wi-Fi names.")
                    }
                }
                HStack {
                    if trust.inventory.home.isEmpty {
                        Label("Network unverified · Hosting blocked", systemImage: "shield.slash")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Retry") { trust.refreshForMenu() }
                    } else {
                        Text("Trust a network above to host or connect.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.system(size: 12, weight: .medium))
        .controlSize(.small)
    }

    private func networkRow(_ lan: DetectedLAN) -> some View {
        let saved = trust.saved.first { $0.matches(lan.network) }
        let title = saved?.name ?? (lan.names.isEmpty ? lan.media : lan.title)
        let additionalNames = lan.names.filter { $0 != title }
        return HStack(spacing: 7) {
            Image(systemName: saved == nil ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                .foregroundStyle(saved == nil ? Color.orange : Color.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(2)
                if saved != nil && !additionalNames.isEmpty {
                    Text(additionalNames.joined(separator: " / ")).lineLimit(2)
                }
                Text("\(lan.names.isEmpty && saved?.name == nil ? "" : lan.media + " · ")\(lan.network.gateway) · \(lan.network.mac.suffix(8))")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer()
            if saved == nil {
                Button("Trust") { trust.trust(lan) }
                    .accessibilityLabel("Trust \(lan.title)")
                    .help("Remember this gateway on this Mac until you forget it.")
            } else {
                Text("Trusted").foregroundStyle(.green)
            }
        }
        .help("\(lan.title) · \(lan.network.mac)")
    }
}

private struct KeepAwakeMenuBox: View {
    @ObservedObject private var keepAwake = KeepAwakeService.shared

    private var statusSubtitle: String {
        if !keepAwake.isEnabled {
            return "Prevent idle sleep while TidalDrift runs"
        }
        return keepAwake.preventDisplaySleep
            ? "Staying awake · Display awake"
            : "Staying awake · Display may sleep"
    }

    private var tooltipText: String {
        keepAwake.preventDisplaySleep
            ? "Prevent idle system and display sleep while TidalDrift is running (configure in Settings → General)"
            : "Prevent idle system sleep so this Mac stays reachable for remote connections (display may still sleep)"
    }

    var body: some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { keepAwake.isEnabled },
                set: { keepAwake.setEnabled($0) }
            )) {
                HStack(spacing: 6) {
                    Image(systemName: keepAwake.isEnabled ? "cup.and.saucer.fill" : "cup.and.saucer")
                        .font(.system(size: 11))
                        .foregroundColor(keepAwake.isEnabled ? .orange : .secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Keep Mac Awake")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.primary)
                        Text(statusSubtitle)
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel("Keep Mac Awake")
            .accessibilityValue(keepAwake.isEnabled ? "On" : "Off")
            .accessibilityHint(tooltipText)

            Spacer(minLength: 4)

            if keepAwake.isEnabled {
                Text("Active")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(Color.orange.opacity(0.14))
                    )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(keepAwake.isEnabled ? Color.orange.opacity(0.08) : Color.secondary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    keepAwake.isEnabled ? Color.orange.opacity(0.28) : Color.clear,
                    lineWidth: 1
                )
        )
        .help(tooltipText)
    }
}
