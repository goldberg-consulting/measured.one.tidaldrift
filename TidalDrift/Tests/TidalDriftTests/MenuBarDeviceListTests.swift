import CoreGraphics
import XCTest
@testable import TidalDrift

final class MenuBarDeviceListTests: XCTestCase {
    private let policy = MenuBarDeviceListPolicy.default

    private func makeDevices(count: Int) -> [DiscoveredDevice] {
        (1...max(1, count)).prefix(count).map { index in
            DiscoveredDevice(
                name: "Host \(index)",
                hostname: "host-\(index).local",
                ipAddress: "192.168.1.\(10 + index)",
                services: index.isMultiple(of: 2) ? [.localCast, .ssh] : [.screenSharing]
            )
        }
    }

    func test_compactState_showsAllDevicesAtOrBelowCollapseThresholdWithoutToggle() {
        for count in [0, 1, 4, 5] {
            let devices = makeDevices(count: count)
            let state = policy.presentation(
                allDevices: devices,
                menuIndex: DeviceMenuIndex(),
                searchQuery: "",
                isExpanded: false,
                screenVisibleHeight: 1000
            )
            XCTAssertEqual(state.visibleDevices.count, count)
            XCTAssertEqual(state.hiddenCount, 0)
            XCTAssertFalse(state.canToggleExpansion)
            XCTAssertFalse(state.isExpanded)
            XCTAssertFalse(state.usesScrollView)
            XCTAssertEqual(state.countBadgeText, "\(count)")
        }
    }

    func test_compactState_aboveThresholdShowsPreviewAndHiddenCount() {
        let devices = makeDevices(count: 14)
        let state = policy.presentation(
            allDevices: devices,
            menuIndex: DeviceMenuIndex(),
            searchQuery: "",
            isExpanded: false,
            screenVisibleHeight: 1000
        )

        XCTAssertEqual(state.visibleDevices.count, policy.compactVisibleLimit)
        XCTAssertEqual(state.visibleDevices.map(\.name), ["Host 1", "Host 2", "Host 3", "Host 4"])
        XCTAssertEqual(state.hiddenCount, 10)
        XCTAssertTrue(state.canToggleExpansion)
        XCTAssertFalse(state.isExpanded)
        XCTAssertFalse(state.usesScrollView)
        XCTAssertEqual(state.countBadgeText, "14")
    }

    func test_compactState_keepsPinnedDevicesVisibleInPreview() {
        let devices = makeDevices(count: 10)
        var index = DeviceMenuIndex()
        index.toggle(devices[8]) // Host 9
        index.toggle(devices[9]) // Host 10

        let state = policy.presentation(
            allDevices: devices,
            menuIndex: index,
            searchQuery: "",
            isExpanded: false,
            screenVisibleHeight: 1000
        )

        XCTAssertEqual(state.visibleDevices.count, policy.compactVisibleLimit)
        XCTAssertEqual(state.visibleDevices.prefix(2).map(\.name), ["Host 9", "Host 10"])
        XCTAssertEqual(state.hiddenCount, 6)
    }

    func test_expandedState_showsAllDevicesWithoutScrollWhenUnderMaxHeight() {
        let devices = makeDevices(count: 8)
        let state = policy.presentation(
            allDevices: devices,
            menuIndex: DeviceMenuIndex(),
            searchQuery: "",
            isExpanded: true,
            screenVisibleHeight: 1000
        )

        XCTAssertEqual(state.visibleDevices.count, 8)
        XCTAssertEqual(state.hiddenCount, 0)
        XCTAssertTrue(state.canToggleExpansion)
        XCTAssertTrue(state.isExpanded)
        XCTAssertFalse(state.usesScrollView)
        XCTAssertNil(state.scrollViewportHeight)
    }

    func test_expandedState_activatesScreenSafeScrollViewportForLargeDeviceLists() {
        let devices = makeDevices(count: 30)

        let largeDisplay = policy.presentation(
            allDevices: devices,
            menuIndex: DeviceMenuIndex(),
            searchQuery: "",
            isExpanded: true,
            screenVisibleHeight: 1200
        )
        XCTAssertEqual(largeDisplay.visibleDevices.count, 30)
        XCTAssertTrue(largeDisplay.usesScrollView)
        XCTAssertEqual(largeDisplay.scrollViewportHeight, policy.expandedMaxListHeight)

        let compactLaptop = policy.presentation(
            allDevices: devices,
            menuIndex: DeviceMenuIndex(),
            searchQuery: "",
            isExpanded: true,
            screenVisibleHeight: 740
        )
        XCTAssertTrue(compactLaptop.usesScrollView)
        XCTAssertEqual(compactLaptop.scrollViewportHeight, 380)

        let tinyDisplay = policy.presentation(
            allDevices: devices,
            menuIndex: DeviceMenuIndex(),
            searchQuery: "",
            isExpanded: true,
            screenVisibleHeight: 500
        )
        XCTAssertTrue(tinyDisplay.usesScrollView)
        XCTAssertEqual(tinyDisplay.scrollViewportHeight, policy.expandedMinListHeight)
    }

    func test_activeSearch_autoExpandsMatchesAndFormatsCountBadge() {
        let devices = makeDevices(count: 20)
        let state = policy.presentation(
            allDevices: devices,
            menuIndex: DeviceMenuIndex(),
            searchQuery: "  ssh  ",
            isExpanded: false,
            screenVisibleHeight: 1000
        )

        XCTAssertTrue(state.hasActiveSearch)
        XCTAssertEqual(state.filteredCount, 10)
        XCTAssertEqual(state.visibleDevices.count, 10)
        XCTAssertEqual(state.hiddenCount, 0)
        XCTAssertFalse(state.canToggleExpansion)
        XCTAssertEqual(state.countBadgeText, "10/20")
    }

    func test_whitespaceOnlySearch_treatedAsInactive() {
        let devices = makeDevices(count: 10)
        let state = policy.presentation(
            allDevices: devices,
            menuIndex: DeviceMenuIndex(),
            searchQuery: "   \t\n ",
            isExpanded: false,
            screenVisibleHeight: 1000
        )

        XCTAssertFalse(state.hasActiveSearch)
        XCTAssertEqual(state.visibleDevices.count, policy.compactVisibleLimit)
        XCTAssertEqual(state.hiddenCount, 6)
        XCTAssertTrue(state.canToggleExpansion)
        XCTAssertEqual(state.countBadgeText, "10")
    }

    func test_clampedPanelHeight_respectsMinMaxAndScreenCap() {
        XCTAssertEqual(policy.clampedPanelHeight(contentHeight: 120, screenVisibleHeight: 1000), 280)
        XCTAssertEqual(policy.clampedPanelHeight(contentHeight: 512.2, screenVisibleHeight: 1000), 513)
        XCTAssertEqual(policy.clampedPanelHeight(contentHeight: 1200, screenVisibleHeight: 1200), 860)
        XCTAssertEqual(policy.clampedPanelHeight(contentHeight: 900, screenVisibleHeight: 740), 716)
    }

    func test_panelFrame_anchorsBelowButtonAndClampsToScreenEdges() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let rightEdgeButton = CGRect(x: 1380, y: 875, width: 28, height: 25)

        let compactFrame = policy.panelFrame(width: 360, height: 420, below: rightEdgeButton, in: screen)
        let expandedFrame = policy.panelFrame(width: 360, height: 760, below: rightEdgeButton, in: screen)

        // Right edge clamped inside screen margin (1440 - 360 - 8 = 1072)
        XCTAssertEqual(compactFrame.origin.x, 1072)
        XCTAssertEqual(expandedFrame.origin.x, 1072)

        // Top edge stays anchored at the same screen-top position while expanding downward
        XCTAssertEqual(compactFrame.maxY, expandedFrame.maxY)
        XCTAssertLessThan(expandedFrame.minY, compactFrame.minY)
        XCTAssertGreaterThanOrEqual(expandedFrame.minY, 8)
    }
}
