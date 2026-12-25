import Foundation
import IOKit.pwr_mgt
import OSLog

/// Abstraction over macOS IOKit power assertions so Keep Awake lifecycle logic
/// can be unit-tested without acquiring real OS sleep assertions.
protocol PowerAssertionBackend {
    func createAssertion(type: String, name: String) -> IOPMAssertionID?
    func releaseAssertion(_ id: IOPMAssertionID)
}

/// Live IOKit backend backed by `IOPMAssertionCreateWithName` and `IOPMAssertionRelease`.
struct IOKitPowerAssertionBackend: PowerAssertionBackend {
    func createAssertion(type: String, name: String) -> IOPMAssertionID? {
        var assertionID = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            type as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            name as CFString,
            &assertionID
        )
        guard result == kIOReturnSuccess else {
            return nil
        }
        return assertionID
    }

    func releaseAssertion(_ id: IOPMAssertionID) {
        IOPMAssertionRelease(id)
    }
}

/// Owns the active assertion handles and ensures they are released on deinit
/// without touching MainActor-isolated state from a nonisolated deinitializer.
private final class ActiveAssertionStore {
    private let backend: PowerAssertionBackend
    private(set) var systemSleepID: IOPMAssertionID?
    private(set) var displaySleepID: IOPMAssertionID?

    init(backend: PowerAssertionBackend) {
        self.backend = backend
    }

    func acquireSystemSleep(name: String) -> Bool {
        if systemSleepID != nil {
            return true
        }
        guard let id = backend.createAssertion(
            type: KeepAwakeService.systemSleepAssertionType,
            name: name
        ) else {
            return false
        }
        systemSleepID = id
        return true
    }

    func releaseSystemSleep() {
        guard let id = systemSleepID else { return }
        systemSleepID = nil
        backend.releaseAssertion(id)
    }

    func acquireDisplaySleep(name: String) -> Bool {
        if displaySleepID != nil {
            return true
        }
        guard let id = backend.createAssertion(
            type: KeepAwakeService.displaySleepAssertionType,
            name: name
        ) else {
            return false
        }
        displaySleepID = id
        return true
    }

    func releaseDisplaySleep() {
        guard let id = displaySleepID else { return }
        displaySleepID = nil
        backend.releaseAssertion(id)
    }

    func releaseAll() {
        releaseDisplaySleep()
        releaseSystemSleep()
    }

    deinit {
        releaseAll()
    }
}

/// Built-in Caffeine/Amphetamine-style sleep prevention backed by macOS IOKit
/// power assertions (`kIOPMAssertionTypePreventUserIdleSystemSleep`, plus
/// optional `kIOPMAssertionTypePreventUserIdleDisplaySleep`).
@MainActor
final class KeepAwakeService: ObservableObject {
    static let shared = KeepAwakeService()

    nonisolated static let enabledPreferenceKey = "keepAwakeEnabled"
    nonisolated static let preventDisplaySleepPreferenceKey = "keepAwakePreventDisplaySleep"

    nonisolated static let systemSleepAssertionType: String = kIOPMAssertionTypePreventUserIdleSystemSleep
    nonisolated static let displaySleepAssertionType: String = kIOPMAssertionTypePreventUserIdleDisplaySleep
    nonisolated static let systemSleepAssertionName = "TidalDrift Keep Awake (prevent idle system sleep)"
    nonisolated static let displaySleepAssertionName = "TidalDrift Keep Awake (prevent idle display sleep)"

    private static let logger = Logger(subsystem: "com.tidaldrift", category: "KeepAwake")

    @Published private(set) var isEnabled: Bool = false
    @Published private(set) var preventDisplaySleep: Bool = false

    private let defaults: UserDefaults
    private let assertions: ActiveAssertionStore

    var hasActiveSystemAssertion: Bool {
        assertions.systemSleepID != nil
    }

    var hasActiveDisplayAssertion: Bool {
        assertions.displaySleepID != nil
    }

    init(
        defaults: UserDefaults = .standard,
        backend: PowerAssertionBackend = IOKitPowerAssertionBackend()
    ) {
        self.defaults = defaults
        self.assertions = ActiveAssertionStore(backend: backend)
        self.preventDisplaySleep = defaults.bool(forKey: Self.preventDisplaySleepPreferenceKey)
        if defaults.bool(forKey: Self.enabledPreferenceKey) {
            applyEnabledState(true, persist: false)
        }
    }

    func setEnabled(_ enabled: Bool) {
        applyEnabledState(enabled, persist: true)
    }

    func enable() {
        setEnabled(true)
    }

    func disable() {
        setEnabled(false)
    }

    func toggle() {
        setEnabled(!isEnabled)
    }

    func setPreventDisplaySleep(_ prevent: Bool) {
        guard preventDisplaySleep != prevent else { return }
        preventDisplaySleep = prevent
        defaults.set(prevent, forKey: Self.preventDisplaySleepPreferenceKey)

        guard isEnabled else { return }
        if prevent {
            if !assertions.acquireDisplaySleep(name: Self.displaySleepAssertionName) {
                Self.logger.warning("Failed to acquire display sleep assertion")
            }
        } else {
            assertions.releaseDisplaySleep()
        }
    }

    /// Re-applies the persisted Keep Awake state if enabled. Idempotent when
    /// assertions are already held.
    func restoreIfNeeded() {
        if defaults.bool(forKey: Self.enabledPreferenceKey) {
            applyEnabledState(true, persist: false)
        }
    }

    /// Releases all active OS power assertions on app termination without
    /// erasing the user's persisted preference for the next launch.
    func releaseAssertionsForTermination() {
        let hadAssertions = hasActiveSystemAssertion || hasActiveDisplayAssertion
        assertions.releaseAll()
        if isEnabled {
            isEnabled = false
        }
        if hadAssertions {
            Self.logger.info("Released Keep Awake assertions for termination")
        }
    }

    /// Disables Keep Awake, releases assertions, and clears saved preferences.
    func reset() {
        assertions.releaseAll()
        isEnabled = false
        preventDisplaySleep = false
        defaults.removeObject(forKey: Self.enabledPreferenceKey)
        defaults.removeObject(forKey: Self.preventDisplaySleepPreferenceKey)
    }

    private func applyEnabledState(_ enabled: Bool, persist: Bool) {
        if enabled {
            guard assertions.acquireSystemSleep(name: Self.systemSleepAssertionName) else {
                Self.logger.warning("Failed to acquire system sleep assertion; leaving Keep Awake off")
                isEnabled = false
                if persist {
                    defaults.set(false, forKey: Self.enabledPreferenceKey)
                }
                return
            }

            if preventDisplaySleep {
                if !assertions.acquireDisplaySleep(name: Self.displaySleepAssertionName) {
                    Self.logger.warning("Failed to acquire display sleep assertion")
                }
            } else {
                assertions.releaseDisplaySleep()
            }

            if !isEnabled {
                isEnabled = true
                Self.logger.info("Keep Awake ON (preventDisplaySleep=\(self.preventDisplaySleep))")
            }
            if persist {
                defaults.set(true, forKey: Self.enabledPreferenceKey)
            }
        } else {
            let wasActive = isEnabled || hasActiveSystemAssertion || hasActiveDisplayAssertion
            assertions.releaseAll()
            if isEnabled {
                isEnabled = false
            }
            if persist {
                defaults.set(false, forKey: Self.enabledPreferenceKey)
            }
            if wasActive {
                Self.logger.info("Keep Awake OFF")
            }
        }
    }
}
