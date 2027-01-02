import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Identifies when an unmodified remote left-click lands on a non-frontmost
/// regular-app window and explicitly activates the owning app and raises that
/// window before the synthetic `CGEvent` is posted.
enum RemoteWindowActivator {
    struct WindowInfo: Equatable {
        let id: CGWindowID
        let ownerPID: pid_t
        let bounds: CGRect
        let alpha: Double
        let layer: Int
        let bundleIdentifier: String?
        let isRegularApp: Bool
    }

    struct ActivationQuery {
        let point: CGPoint
        let button: Int
        let modifiers: CGEventFlags
        let hasHeldButtons: Bool
        let windows: [WindowInfo]
        let frontmostPID: pid_t?
        let ownPID: pid_t
    }

    struct ActivationDecision: Equatable {
        let targetPID: pid_t
        let targetWindowID: CGWindowID
        let needsAppActivation: Bool
        let needsWindowRaise: Bool
    }

    /// Modifiers that suppress explicit click-to-activate (most notably Command,
    /// which interacts with background windows without raising them on macOS).
    static let suppressingModifiers: CGEventFlags = [
        .maskCommand, .maskControl, .maskAlternate, .maskShift
    ]

    /// System UI processes that must never be forcibly activated/raised as
    /// ordinary windows even if they own a layer-0 surface.
    static let excludedBundleIdentifiers: Set<String> = [
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.WindowManager",
        "com.apple.loginwindow",
        "com.apple.Spotlight"
    ]

    private static let excludedAXRoles: Set<String> = [
        "AXMenuBar",
        "AXMenuBarItem",
        "AXMenu",
        "AXMenuItem",
        "AXDockItem"
    ]

    static let minimumWindowDimension: CGFloat = 10
    static let minimumVisibleAlpha: Double = 0.01
    static let axMessagingTimeoutSeconds: Float = 0.08
    private static let maxAXParentHops = 24

    static func shouldConsiderActivation(
        at point: CGPoint,
        button: Int,
        modifiers: CGEventFlags,
        hasHeldButtons: Bool
    ) -> Bool {
        button == 0
            && !hasHeldButtons
            && modifiers.intersection(suppressingModifiers).isEmpty
            && point.x.isFinite
            && point.y.isFinite
    }

    /// Pure front-to-back window stacking decision. Returns nil when the click
    /// is modified, targets system chrome / Desktop / TidalDrift, or lands on
    /// the window that is already frontmost.
    static func decideActivation(for query: ActivationQuery) -> ActivationDecision? {
        guard shouldConsiderActivation(
            at: query.point,
            button: query.button,
            modifiers: query.modifiers,
            hasHeldButtons: query.hasHeldButtons
        ) else {
            return nil
        }

        // Test the topmost visible window across ALL layers first so clicks on
        // the menu bar, Dock, Control Center, pop-up menus, Spotlight, or
        // floating panels never reach through to activate a window underneath.
        guard let hit = query.windows.first(where: { isVisibleWindow($0) && $0.bounds.contains(query.point) }) else {
            return nil
        }
        guard isActivatableNormalWindow(hit, ownPID: query.ownPID) else {
            return nil
        }

        let needsAppActivation = query.frontmostPID != hit.ownerPID
        let frontNormalWindow = query.windows.first(where: { window in
            guard isActivatableNormalWindow(window, ownPID: query.ownPID) else {
                return false
            }
            if let frontmostPID = query.frontmostPID {
                return window.ownerPID == frontmostPID
            }
            return true
        })

        let needsWindowRaise = needsAppActivation || frontNormalWindow?.id != hit.id
        guard needsAppActivation || needsWindowRaise else {
            return nil
        }
        return ActivationDecision(
            targetPID: hit.ownerPID,
            targetWindowID: hit.id,
            needsAppActivation: needsAppActivation,
            needsWindowRaise: needsWindowRaise
        )
    }

    /// Hit-test `point` on the host and synchronously activate/raise the target
    /// window when it is behind another app or another window of the same app.
    /// Returns true if an activation or raise was initiated so the caller can
    /// keep `clickState = 1` on the activating click.
    static func activateWindowIfNeeded(
        at point: CGPoint,
        button: Int,
        modifiers: CGEventFlags,
        hasHeldButtons: Bool,
        hasAccessibility: Bool
    ) -> Bool {
        guard hasAccessibility,
              shouldConsiderActivation(
                  at: point,
                  button: button,
                  modifiers: modifiers,
                  hasHeldButtons: hasHeldButtons
              ) else {
            return false
        }

        let windows = visibleWindows()
        guard !windows.isEmpty else { return false }

        let query = ActivationQuery(
            point: point,
            button: button,
            modifiers: modifiers,
            hasHeldButtons: hasHeldButtons,
            windows: windows,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            ownPID: ProcessInfo.processInfo.processIdentifier
        )
        guard let decision = decideActivation(for: query) else {
            return false
        }

        return performActivation(decision, at: point)
    }

    private static func performActivation(_ decision: ActivationDecision, at point: CGPoint) -> Bool {
        let hitResult = lookupAXWindow(at: point, expectedPID: decision.targetPID)
        if hitResult.isExcludedChrome {
            return false
        }

        if decision.needsAppActivation {
            let appElement = AXUIElementCreateApplication(decision.targetPID)
            AXUIElementSetMessagingTimeout(appElement, axMessagingTimeoutSeconds)
            _ = AXUIElementSetAttributeValue(
                appElement,
                kAXFrontmostAttribute as CFString,
                true as CFBoolean
            )
            let pid = decision.targetPID
            DispatchQueue.main.async {
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier != pid,
                      let app = NSRunningApplication(processIdentifier: pid) else { return }
                _ = app.activate(options: [.activateIgnoringOtherApps])
            }
        }

        if decision.needsWindowRaise, let axWindow = hitResult.window {
            AXUIElementSetMessagingTimeout(axWindow, axMessagingTimeoutSeconds)
            _ = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        }

        return decision.needsAppActivation || hitResult.window != nil
    }

    private struct AXWindowLookup {
        let window: AXUIElement?
        let isExcludedChrome: Bool
    }

    private static func lookupAXWindow(at point: CGPoint, expectedPID: pid_t) -> AXWindowLookup {
        guard abs(point.x) <= CGFloat(Float.greatestFiniteMagnitude),
              abs(point.y) <= CGFloat(Float.greatestFiniteMagnitude) else {
            return AXWindowLookup(window: nil, isExcludedChrome: false)
        }

        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, axMessagingTimeoutSeconds)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let hitElement = hit else {
            return AXWindowLookup(window: nil, isExcludedChrome: false)
        }

        if let role = axStringAttribute(kAXRoleAttribute, of: hitElement),
           excludedAXRoles.contains(role) {
            return AXWindowLookup(window: nil, isExcludedChrome: true)
        }

        var hitPID: pid_t = 0
        guard AXUIElementGetPid(hitElement, &hitPID) == .success, hitPID == expectedPID else {
            return AXWindowLookup(window: nil, isExcludedChrome: false)
        }

        if axStringAttribute(kAXRoleAttribute, of: hitElement) == kAXWindowRole as String {
            return AXWindowLookup(window: hitElement, isExcludedChrome: false)
        }

        if let directWindow = axElementAttribute(kAXWindowAttribute, of: hitElement) {
            return AXWindowLookup(window: directWindow, isExcludedChrome: false)
        }

        var current: AXUIElement? = hitElement
        for _ in 0..<maxAXParentHops {
            guard let element = current else { break }
            var ownerPID: pid_t = 0
            guard AXUIElementGetPid(element, &ownerPID) == .success, ownerPID == expectedPID else { break }
            if axStringAttribute(kAXRoleAttribute, of: element) == kAXWindowRole as String {
                return AXWindowLookup(window: element, isExcludedChrome: false)
            }
            current = axElementAttribute(kAXParentAttribute, of: element)
        }
        return AXWindowLookup(window: nil, isExcludedChrome: false)
    }

    private static func visibleWindows() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var appCache: [pid_t: (bundleID: String?, isRegular: Bool)] = [:]
        var result: [WindowInfo] = []
        result.reserveCapacity(list.count)

        for entry in list {
            guard let id = entry[kCGWindowNumber as String] as? NSNumber,
                  let owner = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  let alpha = entry[kCGWindowAlpha as String] as? NSNumber,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            let pid = owner.int32Value
            let appMeta: (bundleID: String?, isRegular: Bool)
            if let cached = appCache[pid] {
                appMeta = cached
            } else {
                let app = NSRunningApplication(processIdentifier: pid)
                let meta = (app?.bundleIdentifier, app?.activationPolicy == .regular)
                appCache[pid] = meta
                appMeta = meta
            }
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            result.append(WindowInfo(
                id: id.uint32Value,
                ownerPID: pid,
                bounds: bounds,
                alpha: alpha.doubleValue,
                layer: layer,
                bundleIdentifier: appMeta.bundleID,
                isRegularApp: appMeta.isRegular
            ))
        }
        return result
    }

    private static func isVisibleWindow(_ window: WindowInfo) -> Bool {
        window.alpha.isFinite
            && window.alpha >= minimumVisibleAlpha
            && window.bounds.origin.x.isFinite
            && window.bounds.origin.y.isFinite
            && window.bounds.width.isFinite
            && window.bounds.height.isFinite
            && window.bounds.width >= minimumWindowDimension
            && window.bounds.height >= minimumWindowDimension
    }

    private static func isActivatableNormalWindow(_ window: WindowInfo, ownPID: pid_t) -> Bool {
        guard isVisibleWindow(window),
              window.layer == 0,
              window.ownerPID != ownPID,
              window.isRegularApp else {
            return false
        }
        if let bundleID = window.bundleIdentifier, excludedBundleIdentifiers.contains(bundleID) {
            return false
        }
        return true
    }

    private static func axStringAttribute(_ name: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func axElementAttribute(_ name: String, of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }
}
