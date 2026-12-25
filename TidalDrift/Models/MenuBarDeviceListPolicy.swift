import CoreGraphics
import Foundation

/// Presentation state produced by `MenuBarDeviceListPolicy` for rendering
/// the menu-bar Nearby Devices list and sizing its scrollable viewport.
struct MenuBarDeviceListPresentation<Device: Equatable>: Equatable {
    let visibleDevices: [Device]
    let totalCount: Int
    let filteredCount: Int
    let hiddenCount: Int
    let isExpanded: Bool
    let canToggleExpansion: Bool
    let hasActiveSearch: Bool
    let scrollViewportHeight: CGFloat?

    var usesScrollView: Bool {
        scrollViewportHeight != nil
    }

    var countBadgeText: String {
        hasActiveSearch ? "\(filteredCount)/\(totalCount)" : "\(totalCount)"
    }
}

/// Pure visibility, filtering, and viewport-sizing policy for the menu-bar
/// Nearby Devices list.
struct MenuBarDeviceListPolicy: Equatable {
    /// Number of rows shown in the collapsed compact preview.
    let compactVisibleLimit: Int
    /// Maximum device count shown in full before offering collapse/expand.
    let collapseThreshold: Int
    /// Estimated height (pt) of one device row including inter-row spacing.
    let estimatedRowHeight: CGFloat
    /// Maximum height (pt) of the expanded device list scroll viewport on large displays.
    let expandedMaxListHeight: CGFloat
    /// Minimum height (pt) of the expanded device list scroll viewport on compact displays.
    let expandedMinListHeight: CGFloat
    /// Vertical headroom (pt) reserved for header, search, LocalCast, and action rows.
    let chromeHeightReserve: CGFloat
    /// Minimum height (pt) of the menu bar NSPanel.
    let minPanelHeight: CGFloat
    /// Maximum height (pt) of the menu bar NSPanel on large displays.
    let maxPanelHeightCap: CGFloat
    /// Vertical margin (pt) kept clear relative to the screen's visible frame.
    let screenVerticalMargin: CGFloat

    static let `default` = MenuBarDeviceListPolicy(
        compactVisibleLimit: 4,
        collapseThreshold: 5,
        estimatedRowHeight: 39,
        expandedMaxListHeight: 480,
        expandedMinListHeight: 220,
        chromeHeightReserve: 360,
        minPanelHeight: 280,
        maxPanelHeightCap: 860,
        screenVerticalMargin: 24
    )

    static func normalizedSearchQuery(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Screen-safe maximum height for the expanded device list scroll viewport.
    func expandedListMaxHeight(forScreenVisibleHeight screenVisibleHeight: CGFloat) -> CGFloat {
        let usable = floor(screenVisibleHeight - chromeHeightReserve)
        return min(expandedMaxListHeight, max(expandedMinListHeight, usable))
    }

    /// Screen-safe maximum height for the menu bar NSPanel.
    func maxPanelHeight(forScreenVisibleHeight screenVisibleHeight: CGFloat) -> CGFloat {
        let screenCap = max(minPanelHeight, floor(screenVisibleHeight - screenVerticalMargin))
        return min(maxPanelHeightCap, screenCap)
    }

    /// Clamps a measured SwiftUI menu content height into valid panel bounds.
    func clampedPanelHeight(contentHeight: CGFloat, screenVisibleHeight: CGFloat) -> CGFloat {
        let cap = maxPanelHeight(forScreenVisibleHeight: screenVisibleHeight)
        return max(minPanelHeight, min(ceil(contentHeight), cap))
    }

    /// Computes a screen-clamped panel frame anchored below the menu-bar button.
    func panelFrame(
        width: CGFloat,
        height: CGFloat,
        below buttonFrame: CGRect,
        in screenFrame: CGRect
    ) -> CGRect {
        let edgePadding: CGFloat = 8
        let verticalGap: CGFloat = 4

        let minX = screenFrame.minX + edgePadding
        let maxX = max(minX, screenFrame.maxX - width - edgePadding)
        let desiredX = buttonFrame.midX - width / 2
        let clampedX = min(max(desiredX, minX), maxX)

        let minY = screenFrame.minY + edgePadding
        let maxY = max(minY, screenFrame.maxY - height - edgePadding)
        let desiredY = buttonFrame.minY - height - verticalGap
        let clampedY = min(max(desiredY, minY), maxY)

        return CGRect(x: clampedX, y: clampedY, width: width, height: height)
    }

    /// Resolves visible rows, toggle availability, and scroll viewport sizing
    /// for a pre-filtered list of devices.
    func presentation<Device: Equatable>(
        allDevices: [Device],
        filteredDevices: [Device],
        searchQuery: String,
        isExpanded: Bool,
        screenVisibleHeight: CGFloat
    ) -> MenuBarDeviceListPresentation<Device> {
        let hasActiveSearch = !Self.normalizedSearchQuery(searchQuery).isEmpty
        let totalCount = allDevices.count
        let filteredCount = filteredDevices.count
        let canToggleExpansion = !hasActiveSearch && filteredCount > collapseThreshold
        let effectiveExpanded = hasActiveSearch || isExpanded || !canToggleExpansion

        let visibleDevices: [Device]
        let hiddenCount: Int
        if effectiveExpanded {
            visibleDevices = filteredDevices
            hiddenCount = 0
        } else {
            let limit = max(1, min(compactVisibleLimit, filteredCount))
            visibleDevices = Array(filteredDevices.prefix(limit))
            hiddenCount = filteredCount - visibleDevices.count
        }

        let scrollViewportHeight: CGFloat?
        if effectiveExpanded && !visibleDevices.isEmpty {
            let maxListHeight = expandedListMaxHeight(forScreenVisibleHeight: screenVisibleHeight)
            let estimatedTotalHeight = CGFloat(visibleDevices.count) * estimatedRowHeight
            scrollViewportHeight = estimatedTotalHeight > maxListHeight ? maxListHeight : nil
        } else {
            scrollViewportHeight = nil
        }

        return MenuBarDeviceListPresentation(
            visibleDevices: visibleDevices,
            totalCount: totalCount,
            filteredCount: filteredCount,
            hiddenCount: hiddenCount,
            isExpanded: canToggleExpansion ? isExpanded : false,
            canToggleExpansion: canToggleExpansion,
            hasActiveSearch: hasActiveSearch,
            scrollViewportHeight: scrollViewportHeight
        )
    }

    /// Filters and orders `allDevices` with `menuIndex` before computing presentation.
    func presentation(
        allDevices: [DiscoveredDevice],
        menuIndex: DeviceMenuIndex,
        searchQuery: String,
        isExpanded: Bool,
        screenVisibleHeight: CGFloat
    ) -> MenuBarDeviceListPresentation<DiscoveredDevice> {
        let filtered = menuIndex.devices(allDevices, matching: searchQuery)
        return presentation(
            allDevices: allDevices,
            filteredDevices: filtered,
            searchQuery: searchQuery,
            isExpanded: isExpanded,
            screenVisibleHeight: screenVisibleHeight
        )
    }
}
