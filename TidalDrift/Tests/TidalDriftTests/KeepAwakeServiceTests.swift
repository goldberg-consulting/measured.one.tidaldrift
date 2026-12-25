import XCTest
import IOKit.pwr_mgt
@testable import TidalDrift

@MainActor
final class KeepAwakeServiceTests: XCTestCase {
    private final class MockPowerAssertionBackend: PowerAssertionBackend {
        struct CreatedAssertion: Equatable {
            let id: IOPMAssertionID
            let type: String
            let name: String
        }

        var nextID: IOPMAssertionID = 100
        var failingTypes: Set<String> = []
        private(set) var created: [CreatedAssertion] = []
        private(set) var released: [IOPMAssertionID] = []

        var activeIDs: [IOPMAssertionID] {
            let releasedSet = Set(released)
            return created.map(\.id).filter { !releasedSet.contains($0) }
        }

        func createAssertion(type: String, name: String) -> IOPMAssertionID? {
            if failingTypes.contains(type) {
                return nil
            }
            let id = nextID
            nextID += 1
            created.append(CreatedAssertion(id: id, type: type, name: name))
            return id
        }

        func releaseAssertion(_ id: IOPMAssertionID) {
            released.append(id)
        }
    }

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.tidaldrift.tests.keepawake.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func test_enableAndDisable_acquiresAndReleasesSystemSleepAssertion() {
        let backend = MockPowerAssertionBackend()
        let service = KeepAwakeService(defaults: defaults, backend: backend)

        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(service.hasActiveSystemAssertion)
        XCTAssertTrue(backend.created.isEmpty)

        service.enable()

        XCTAssertTrue(service.isEnabled)
        XCTAssertTrue(service.hasActiveSystemAssertion)
        XCTAssertFalse(service.hasActiveDisplayAssertion)
        XCTAssertEqual(backend.created.count, 1)
        XCTAssertEqual(backend.created[0].type, KeepAwakeService.systemSleepAssertionType)
        XCTAssertTrue(defaults.bool(forKey: KeepAwakeService.enabledPreferenceKey))

        service.disable()

        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(service.hasActiveSystemAssertion)
        XCTAssertEqual(backend.released, [backend.created[0].id])
        XCTAssertTrue(backend.activeIDs.isEmpty)
        XCTAssertFalse(defaults.bool(forKey: KeepAwakeService.enabledPreferenceKey))
    }

    func test_enableAndDisable_areIdempotent() {
        let backend = MockPowerAssertionBackend()
        let service = KeepAwakeService(defaults: defaults, backend: backend)

        // Disabling when already disabled should not release anything.
        service.disable()
        service.setEnabled(false)
        XCTAssertTrue(backend.released.isEmpty)

        // Enabling repeatedly should create only one assertion.
        service.enable()
        service.enable()
        service.setEnabled(true)
        service.restoreIfNeeded()

        XCTAssertTrue(service.isEnabled)
        XCTAssertEqual(backend.created.count, 1)
        XCTAssertTrue(backend.released.isEmpty)

        // Disabling repeatedly should release that assertion exactly once.
        service.disable()
        service.disable()
        service.setEnabled(false)

        XCTAssertFalse(service.isEnabled)
        XCTAssertEqual(backend.released, [backend.created[0].id])
    }

    func test_displaySleepPreference_togglesDisplayAssertionWithoutDroppingSystemAssertion() {
        let backend = MockPowerAssertionBackend()
        let service = KeepAwakeService(defaults: defaults, backend: backend)

        // Changing display option while disabled only persists preference.
        service.setPreventDisplaySleep(true)
        XCTAssertTrue(service.preventDisplaySleep)
        XCTAssertTrue(defaults.bool(forKey: KeepAwakeService.preventDisplaySleepPreferenceKey))
        XCTAssertTrue(backend.created.isEmpty)

        // Enabling now acquires both system and display sleep assertions.
        service.enable()
        XCTAssertEqual(backend.created.count, 2)
        XCTAssertEqual(backend.created[0].type, KeepAwakeService.systemSleepAssertionType)
        XCTAssertEqual(backend.created[1].type, KeepAwakeService.displaySleepAssertionType)
        XCTAssertTrue(service.hasActiveSystemAssertion)
        XCTAssertTrue(service.hasActiveDisplayAssertion)

        // Turning off display sleep prevention releases only the display assertion.
        service.setPreventDisplaySleep(false)
        XCTAssertTrue(service.isEnabled)
        XCTAssertTrue(service.hasActiveSystemAssertion)
        XCTAssertFalse(service.hasActiveDisplayAssertion)
        XCTAssertEqual(backend.released, [backend.created[1].id])
        XCTAssertEqual(backend.activeIDs, [backend.created[0].id])

        // Turning display sleep prevention back on acquires a display assertion without touching system sleep.
        service.setPreventDisplaySleep(true)
        XCTAssertEqual(backend.created.count, 3)
        XCTAssertEqual(backend.created[2].type, KeepAwakeService.displaySleepAssertionType)
        XCTAssertEqual(backend.activeIDs, [backend.created[0].id, backend.created[2].id])

        // Disabling releases both assertions.
        service.disable()
        XCTAssertTrue(backend.activeIDs.isEmpty)
        XCTAssertEqual(Set(backend.released), Set(backend.created.map(\.id)))
    }

    func test_releaseAssertionsForTermination_releasesAssertionsAndPreservesPersistenceAcrossRelaunch() {
        let firstBackend = MockPowerAssertionBackend()
        let firstService = KeepAwakeService(defaults: defaults, backend: firstBackend)
        firstService.setPreventDisplaySleep(true)
        firstService.enable()

        XCTAssertEqual(firstBackend.activeIDs.count, 2)

        firstService.releaseAssertionsForTermination()
        // Calling a second time must be a no-op.
        firstService.releaseAssertionsForTermination()

        XCTAssertFalse(firstService.isEnabled)
        XCTAssertFalse(firstService.hasActiveSystemAssertion)
        XCTAssertFalse(firstService.hasActiveDisplayAssertion)
        XCTAssertTrue(firstBackend.activeIDs.isEmpty)
        XCTAssertEqual(firstBackend.released.count, 2)
        XCTAssertTrue(defaults.bool(forKey: KeepAwakeService.enabledPreferenceKey))
        XCTAssertTrue(defaults.bool(forKey: KeepAwakeService.preventDisplaySleepPreferenceKey))

        // Simulate relaunching the app with the same UserDefaults.
        let relaunchBackend = MockPowerAssertionBackend()
        let relaunchedService = KeepAwakeService(defaults: defaults, backend: relaunchBackend)

        XCTAssertTrue(relaunchedService.isEnabled)
        XCTAssertTrue(relaunchedService.preventDisplaySleep)
        XCTAssertTrue(relaunchedService.hasActiveSystemAssertion)
        XCTAssertTrue(relaunchedService.hasActiveDisplayAssertion)
        XCTAssertEqual(relaunchBackend.created.count, 2)
        XCTAssertEqual(relaunchBackend.created[0].type, KeepAwakeService.systemSleepAssertionType)
        XCTAssertEqual(relaunchBackend.created[1].type, KeepAwakeService.displaySleepAssertionType)

        relaunchedService.releaseAssertionsForTermination()
    }

    func test_deinit_releasesActiveAssertionsAutomatically() {
        let backend = MockPowerAssertionBackend()
        do {
            let service = KeepAwakeService(defaults: defaults, backend: backend)
            service.enable()
            XCTAssertEqual(backend.activeIDs.count, 1)
        }

        XCTAssertTrue(backend.activeIDs.isEmpty)
        XCTAssertEqual(backend.released.count, 1)
    }

    func test_reset_releasesAssertionsAndClearsPersistedPreferences() {
        let backend = MockPowerAssertionBackend()
        let service = KeepAwakeService(defaults: defaults, backend: backend)
        service.setPreventDisplaySleep(true)
        service.enable()

        service.reset()

        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(service.preventDisplaySleep)
        XCTAssertTrue(backend.activeIDs.isEmpty)
        XCTAssertNil(defaults.object(forKey: KeepAwakeService.enabledPreferenceKey))
        XCTAssertNil(defaults.object(forKey: KeepAwakeService.preventDisplaySleepPreferenceKey))
    }

    func test_backendFailure_systemAssertionFailureLeavesKeepAwakeDisabled() {
        let backend = MockPowerAssertionBackend()
        backend.failingTypes = [KeepAwakeService.systemSleepAssertionType]
        let service = KeepAwakeService(defaults: defaults, backend: backend)
        service.setPreventDisplaySleep(true)

        service.enable()

        XCTAssertFalse(service.isEnabled)
        XCTAssertFalse(service.hasActiveSystemAssertion)
        XCTAssertFalse(service.hasActiveDisplayAssertion)
        XCTAssertTrue(backend.created.isEmpty)
        XCTAssertFalse(defaults.bool(forKey: KeepAwakeService.enabledPreferenceKey))
    }

    func test_backendFailure_displayAssertionFailureStillKeepsSystemAwake() {
        let backend = MockPowerAssertionBackend()
        backend.failingTypes = [KeepAwakeService.displaySleepAssertionType]
        let service = KeepAwakeService(defaults: defaults, backend: backend)
        service.setPreventDisplaySleep(true)

        service.enable()

        XCTAssertTrue(service.isEnabled)
        XCTAssertTrue(service.hasActiveSystemAssertion)
        XCTAssertFalse(service.hasActiveDisplayAssertion)
        XCTAssertEqual(backend.created.count, 1)
        XCTAssertEqual(backend.created[0].type, KeepAwakeService.systemSleepAssertionType)

        service.releaseAssertionsForTermination()
    }
}
