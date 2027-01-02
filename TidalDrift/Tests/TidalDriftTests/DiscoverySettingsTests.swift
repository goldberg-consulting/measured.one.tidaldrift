import UserNotifications
import XCTest
@testable import TidalDrift

final class DiscoverySettingsTests: XCTestCase {
    func test_localCastNameMatching_whenNameIsPrefixOrEmpty_doesNotMatchDifferentMac() {
        XCTAssertFalse(NetworkDiscoveryService.localCastNameMatches("Eli", deviceName: "Elis MacBook Pro", hostname: "elis-macbook-pro.local"))
        XCTAssertFalse(NetworkDiscoveryService.localCastNameMatches("", deviceName: "Studio", hostname: "studio.local"))
        XCTAssertFalse(NetworkDiscoveryService.localCastNameMatches("Studio Pro", deviceName: "Studio", hostname: "studio.local"))
        XCTAssertTrue(NetworkDiscoveryService.localCastNameMatches("Studio Mac", deviceName: "Other Name", hostname: "studio-mac.local."))
    }

    func test_discoveryLineBuffer_whenUTF8AndLinesSplit_reassemblesWholeLines() {
        let buffer = DiscoveryLineBuffer()
        let first = "21:46 Add _tidaldrift-cast._udp. José’s Mac"
        var lines: [String] = []
        for byte in Data((first + "\nsecond\r\n").utf8) {
            lines.append(contentsOf: buffer.append(Data([byte])))
        }
        XCTAssertEqual(lines, [first, "second"])
        XCTAssertTrue(buffer.append(Data("partial".utf8)).isEmpty)
        XCTAssertEqual(buffer.append(Data(" line\n".utf8)), ["partial line"])
    }

    func test_discoveryLineBuffer_whenLineExceedsLimit_discardsItAndRecovers() {
        let buffer = DiscoveryLineBuffer(maximumLineBytes: 4)
        XCTAssertTrue(buffer.append(Data("oversized".utf8)).isEmpty)
        XCTAssertEqual(buffer.append(Data(" suffix\nok\n".utf8)), ["ok"])
    }

    func test_settingsDecode_whenOlderFileOmitsNewFields_preservesExistingPreferences() throws {
        let data = Data(#"{"showNotifications":false,"theme":"dark","useBiometrics":true}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertFalse(settings.showNotifications)
        XCTAssertTrue(settings.useBiometrics)
        XCTAssertEqual(settings.theme, .dark)
        XCTAssertTrue(settings.peerDiscoveryEnabled)
        XCTAssertEqual(settings.wakeOnLANPort, 9)
    }

    func test_settingsDecode_whenNumericValuesAreUnsafe_usesSafeDefaults() throws {
        let data = Data(#"{"scanIntervalSeconds":0,"wakeOnLANPort":65536,"wakeOnLANRetries":-1,"theme":"future"}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(settings.scanIntervalSeconds, 30)
        XCTAssertEqual(settings.wakeOnLANPort, 9)
        XCTAssertEqual(settings.wakeOnLANRetries, 3)
        XCTAssertEqual(settings.theme, .system)
    }

    func test_settingsDecode_whenFieldHasWrongType_rejectsFile() {
        let data = Data(#"{"useBiometrics":"false"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(AppSettings.self, from: data))
    }

    func test_settingsRoundTrip_preservesAllFields() throws {
        let settings = AppSettings(
            launchAtLogin: true, scanIntervalSeconds: 120, showNotifications: false,
            useBiometrics: true, enableConnectionLogging: false, showMenuBarIcon: false,
            autoConnectTrustedDevices: true, peerDiscoveryEnabled: false,
            sshDiscoveryEnabled: false, showExperimentalFeatures: true, theme: .dark,
            wakeOnLANEnabled: false, wakeOnLANPort: 7, wakeOnLANRetries: 10,
            autoWakeBeforeConnect: false, tidalDropDestination: "/tmp/received",
            tidalDropDestinationBookmark: Data([1, 2, 3]), tidalDriftDisplayName: "Studio")
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
    }

    func test_resetDestination_whenCustomBookmarkExists_clearsBothOverrides() {
        var settings = AppSettings(tidalDropDestination: "/tmp/received", tidalDropDestinationBookmark: Data([1]))
        settings.resetTidalDropDestination()
        XCTAssertEqual(settings.tidalDropDestination, "")
        XCTAssertNil(settings.tidalDropDestinationBookmark)
        XCTAssertEqual(settings.tidalDropFolder, AppSettings.default.tidalDropFolder)
    }

    func test_vncPort_whenOtherServicesArrive_preservesScreenSharingDestination() {
        for service in [DiscoveredDevice.ServiceType.fileSharing, .afp, .ssh, .localCast] {
            XCTAssertEqual(NetworkDiscoveryService.screenSharingPort(existing: 5901, incoming: 22, service: service), 5901)
            XCTAssertEqual(NetworkDiscoveryService.screenSharingPort(existing: nil, incoming: 22, service: service), 5900)
        }
        XCTAssertEqual(NetworkDiscoveryService.screenSharingPort(existing: 5900, incoming: 5902, service: .screenSharing), 5902)
    }

    func test_advertisedIP_whenMalformedOrUnusable_rejectsTXT() {
        for value in ["999.1.1.1", "192.168.1.1oops", "0.0.0.0", "127.0.0.1", "::1", "255.255.255.255"] {
            XCTAssertNil(NetworkDiscoveryService.advertisedIPAddress(in: "ip=\(value) auth=1"), value)
        }
        XCTAssertNil(NetworkDiscoveryService.advertisedIPAddress(in: "otherip=192.168.1.2"))
        XCTAssertEqual(NetworkDiscoveryService.advertisedIPAddress(in: "ip=192.168.1.2 auth=1"), "192.168.1.2")
        XCTAssertEqual(NetworkDiscoveryService.advertisedIPAddress(in: "ip=fd12::1 auth=1"), "fd12::1")
    }

    @MainActor
    func test_startPeerServicesIfEnabled_respectsPeerDiscoverySetting() {
        var advertised = 0
        var discovered = 0
        var stoppedAdvertising = 0
        var stoppedDiscovery = 0
        let lifecycle = SettingsService.PeerDiscoveryLifecycle(
            actions: .init(
                startAdvertising: { advertised += 1 },
                startDiscovery: { discovered += 1 },
                stopAdvertising: { stoppedAdvertising += 1 },
                stopDiscovery: { stoppedDiscovery += 1 }
            )
        )

        // Launching with Peer Discovery off starts neither advertising nor discovery.
        let disabled = AppSettings(peerDiscoveryEnabled: false)
        AppDelegate.startPeerServicesIfEnabled(settings: disabled, lifecycle: lifecycle)
        XCTAssertEqual(advertised, 0)
        XCTAssertEqual(discovered, 0)
        XCTAssertEqual(stoppedAdvertising, 0)
        XCTAssertEqual(stoppedDiscovery, 0)
        XCTAssertFalse(lifecycle.isActive)

        // Launching with Peer Discovery on starts both.
        let enabled = AppSettings(peerDiscoveryEnabled: true)
        AppDelegate.startPeerServicesIfEnabled(settings: enabled, lifecycle: lifecycle)
        XCTAssertEqual(advertised, 1)
        XCTAssertEqual(discovered, 1)
        XCTAssertTrue(lifecycle.isActive)
    }

    @MainActor
    func test_peerDiscoveryLifecycle_enablingInSettingsAfterColdLaunchOffStartsServices() {
        var advertised = 0
        var discovered = 0
        var stoppedAdvertising = 0
        var stoppedDiscovery = 0
        let lifecycle = SettingsService.PeerDiscoveryLifecycle(
            actions: .init(
                startAdvertising: { advertised += 1 },
                startDiscovery: { discovered += 1 },
                stopAdvertising: { stoppedAdvertising += 1 },
                stopDiscovery: { stoppedDiscovery += 1 }
            )
        )

        // Cold launch with Peer Discovery off, followed by initial debounced saveSettings(false).
        let disabled = AppSettings(peerDiscoveryEnabled: false)
        AppDelegate.startPeerServicesIfEnabled(settings: disabled, lifecycle: lifecycle)
        SettingsService.applyPeerDiscovery(from: disabled, lifecycle: lifecycle)
        XCTAssertEqual(advertised, 0)
        XCTAssertEqual(discovered, 0)
        XCTAssertEqual(stoppedAdvertising, 0)
        XCTAssertEqual(stoppedDiscovery, 0)

        // Turning Peer Discovery on in Settings starts advertising and discovery without relaunch.
        let enabled = AppSettings(peerDiscoveryEnabled: true)
        SettingsService.applyPeerDiscovery(from: enabled, lifecycle: lifecycle)
        XCTAssertEqual(advertised, 1)
        XCTAssertEqual(discovered, 1)
        XCTAssertTrue(lifecycle.isActive)

        // Repeated unrelated settings saves while enabled stay idempotent.
        SettingsService.applyPeerDiscovery(from: enabled, lifecycle: lifecycle)
        XCTAssertEqual(advertised, 1)
        XCTAssertEqual(discovered, 1)

        // Turning Peer Discovery back off stops both advertising and discovery.
        SettingsService.applyPeerDiscovery(from: disabled, lifecycle: lifecycle)
        XCTAssertEqual(stoppedAdvertising, 1)
        XCTAssertEqual(stoppedDiscovery, 1)
        XCTAssertFalse(lifecycle.isActive)

        // Turning Peer Discovery back on starts both again.
        SettingsService.applyPeerDiscovery(from: enabled, lifecycle: lifecycle)
        XCTAssertEqual(advertised, 2)
        XCTAssertEqual(discovered, 2)
        XCTAssertTrue(lifecycle.isActive)
    }

    func test_notificationGate_suppressesWhenDisabledAndDeliversWhenEnabled() {
        let content = UNMutableNotificationContent()
        content.title = "Test"
        let request = UNNotificationRequest(identifier: "gate-test", content: content, trigger: nil)

        var deliveredCount = 0
        let blocked = NotificationGate.post(
            request,
            isEnabled: { false },
            deliver: { _, handler in
                deliveredCount += 1
                handler?(nil)
            }
        )
        XCTAssertFalse(blocked)
        XCTAssertEqual(deliveredCount, 0)
        XCTAssertEqual(
            NotificationGate.foregroundPresentationOptions(settings: AppSettings(showNotifications: false)),
            []
        )

        let allowed = NotificationGate.post(
            request,
            isEnabled: { true },
            deliver: { _, handler in
                deliveredCount += 1
                handler?(nil)
            }
        )
        XCTAssertTrue(allowed)
        XCTAssertEqual(deliveredCount, 1)
        XCTAssertEqual(
            NotificationGate.foregroundPresentationOptions(settings: AppSettings(showNotifications: true)),
            [.banner, .list, .sound]
        )
    }

    func test_addConnectionRecord_gatesOnEnableConnectionLogging() {
        var history: [ConnectionRecord] = []
        let deviceID = UUID()
        let record = ConnectionRecord(
            deviceId: deviceID,
            deviceName: "Studio Mac",
            deviceIP: "192.168.1.42",
            connectionType: .screenShare,
            wasSuccessful: true
        )

        let loggingOff = AppSettings(enableConnectionLogging: false)
        XCTAssertFalse(AppState.appendConnectionRecord(record, to: &history, settings: loggingOff))
        XCTAssertTrue(history.isEmpty)

        let loggingOn = AppSettings(enableConnectionLogging: true)
        XCTAssertTrue(AppState.appendConnectionRecord(record, to: &history, settings: loggingOn))
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.first?.deviceId, deviceID)
    }

    func test_settingsDecode_globalShortcutDefaultsOffAndRejectsInvalidShortcut() throws {
        let legacyData = Data(#"{"showNotifications":true}"#.utf8)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: legacyData)
        XCTAssertFalse(legacy.globalShortcutEnabled)
        XCTAssertNil(legacy.globalShortcut)

        // Shift-only shortcut without ⌘/⌥/⌃ is rejected on decode.
        let invalidData = Data(#"{"globalShortcutEnabled":true,"globalShortcut":{"keyCode":17,"modifiers":512}}"#.utf8)
        let sanitized = try JSONDecoder().decode(AppSettings.self, from: invalidData)
        XCTAssertFalse(sanitized.globalShortcutEnabled)
        XCTAssertNil(sanitized.globalShortcut)

        let custom = AppSettings(
            globalShortcutEnabled: true,
            globalShortcut: GlobalHotKeyShortcut.defaultShortcut
        )
        let roundTripped = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(custom))
        XCTAssertTrue(roundTripped.globalShortcutEnabled)
        XCTAssertEqual(roundTripped.globalShortcut, .defaultShortcut)
    }

    @MainActor
    func test_globalHotKeyService_offByDefaultAndTracksRegistrationLifecycle() {
        final class FakeHotKeyBackend: GlobalHotKeyBackend {
            var registered: [GlobalHotKeyShortcut] = []
            var unregisterCount = 0
            var nextStatus: OSStatus = noErr
            var handler: (() -> Void)?

            func register(shortcut: GlobalHotKeyShortcut, handler: @escaping () -> Void) -> OSStatus {
                if nextStatus == noErr {
                    registered.append(shortcut)
                    self.handler = handler
                }
                return nextStatus
            }

            func unregister() {
                unregisterCount += 1
                handler = nil
            }
        }

        let backend = FakeHotKeyBackend()
        let service = GlobalHotKeyService(backend: backend)

        // Off by default: applying default settings does not register.
        service.apply(settings: .default)
        XCTAssertTrue(backend.registered.isEmpty)
        XCTAssertNil(service.activeShortcut)
        XCTAssertNil(service.registrationError)

        // Turning on registers default shortcut and invokes onTrigger.
        let enabled = AppSettings(globalShortcutEnabled: true, globalShortcut: nil)
        service.apply(settings: enabled)
        XCTAssertEqual(backend.registered, [.defaultShortcut])
        XCTAssertEqual(service.activeShortcut, .defaultShortcut)

        // Pausing for recording unregisters, resuming re-registers.
        service.setRecordingPaused(true)
        XCTAssertNil(service.activeShortcut)
        service.setRecordingPaused(false)
        XCTAssertEqual(service.activeShortcut, .defaultShortcut)

        // Registration error surfaces message without setting activeShortcut.
        let failingBackend = FakeHotKeyBackend()
        failingBackend.nextStatus = -9868
        let failingService = GlobalHotKeyService(backend: failingBackend)
        failingService.apply(settings: enabled)
        XCTAssertNil(failingService.activeShortcut)
        XCTAssertNotNil(failingService.registrationError)
    }
}
