import Foundation
import CoreGraphics
import OSLog

/// A clamshelled MacBook panel can linger in `CGGetOnlineDisplayList` or
/// `SCShareableContent.displays` as an inactive/asleep display while offering
/// zero usable (active & awake) displays. Require two matching, successful
/// inventories reporting zero usable displays before attaching a virtual display.
struct HeadlessDisplayPolicy {
    static let preferenceKey = "localCastAllowHeadlessDisplay"
    static let defaultEnabled = true

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: preferenceKey) as? Bool ?? defaultEnabled
    }

    struct Inventory: Equatable {
        /// Active, awake displays visible to ScreenCaptureKit.
        let usableShareableCount: Int
        /// Active, awake online Quartz displays, or `nil` if CoreGraphics failed.
        let usableOnlineCount: UInt32?
        /// Total displays reported by ScreenCaptureKit (including asleep/inactive).
        let totalShareableCount: Int
        /// Total online Quartz displays (including asleep/inactive), or `nil` if query failed.
        let totalOnlineCount: UInt32?

        var isHeadless: Bool { usableShareableCount == 0 && usableOnlineCount == 0 }

        init(
            usableShareableCount: Int,
            usableOnlineCount: UInt32?,
            totalShareableCount: Int? = nil,
            totalOnlineCount: UInt32? = nil
        ) {
            self.usableShareableCount = usableShareableCount
            self.usableOnlineCount = usableOnlineCount
            self.totalShareableCount = totalShareableCount ?? usableShareableCount
            self.totalOnlineCount = totalOnlineCount ?? usableOnlineCount
        }
    }

    private(set) var attempted = false

    mutating func reserveCreation(enabled: Bool, before: Inventory, after: Inventory) -> Bool {
        guard enabled, !attempted, before.isHeadless, after.isHeadless else { return false }
        attempted = true
        return true
    }
}

/// Validated geometry and refresh target for a CGVirtualDisplay mode.
struct VirtualDisplaySpec: Equatable, Sendable {
    let pixelsWide: Int
    let pixelsHigh: Int
    let refreshRate: Double
    let hiDPI: Bool

    /// Fallback 16:9 Retina-friendly logical size when no viewer profile is known.
    static let `default` = VirtualDisplaySpec(pixelsWide: 2560, pixelsHigh: 1440, refreshRate: 60.0, hiDPI: true)

    init(pixelsWide: Int, pixelsHigh: Int, refreshRate: Double, hiDPI: Bool) {
        self.pixelsWide = min(max(pixelsWide, 640), 6144) & ~1
        self.pixelsHigh = min(max(pixelsHigh, 480), 3456) & ~1
        let clampedHz = refreshRate.isFinite ? min(max(refreshRate, 30.0), 120.0) : 60.0
        self.refreshRate = Double(Self.harmonicRefreshRate(clampedHz))
        self.hiDPI = hiDPI
    }

    /// Snap virtual-display refresh rate to a display-harmonic cadence (30/60/120 Hz).
    static func harmonicRefreshRate(_ hz: Double) -> Int {
        guard hz.isFinite else { return 60 }
        if hz >= 90.0 { return 120 }
        if hz >= 45.0 { return 60 }
        return 30
    }

    init(profile: ViewerDisplayProfile) {
        let clean = profile.sanitized ?? ViewerDisplayProfile(
            pixelWidth: 2560, pixelHeight: 1440, scaleFactor: 2.0, maxRefreshRate: 60,
            supportsHEVCMain10: false, supportsHEVCMain42210: false
        )
        self.init(
            pixelsWide: clean.pixelWidth,
            pixelsHigh: clean.pixelHeight,
            refreshRate: Double(clean.maxRefreshRate),
            hiDPI: clean.scaleFactor >= 1.5
        )
    }

    /// Approximate physical panel dimensions preserving exact aspect ratio so
    /// WindowServer computes natural DPI/scaling heuristics.
    var sizeInMillimeters: CGSize {
        let heightMm = 340.0
        let aspect = Double(pixelsWide) / Double(max(1, pixelsHigh))
        return CGSize(width: (heightMm * aspect).rounded(), height: heightMm)
    }
}

/// Creates a software display via CoreGraphics' private CGVirtualDisplay
/// classes so a lid-closed or headless host (or a host opted into viewer
/// display matching) has an exact-resolution display for ScreenCaptureKit.
///
/// With the lid closed and no external monitor, the built-in panel drops out
/// of `SCShareableContent.displays` entirely and full-display capture fails
/// with "no display available"; Apple's own Screen Sharing solves this with
/// virtual displays created through a private SkyLight entitlement. The
/// CGVirtualDisplay route is the established third-party equivalent
/// (DeskPad, BetterDisplay, Jump Desktop, Splashtop all ship it) and needs
/// no entitlement for a Developer-ID app.
///
/// Everything is resolved at runtime through the ObjC runtime: these classes
/// have no SDK header, and a signature change in a future macOS must degrade
/// to "no virtual display" (capture fails as before), never a crash. The
/// display lives exactly as long as `display` is strongly retained.
final class VirtualDisplayController {
    private let logger = Logger(subsystem: "com.tidaldrift", category: "VirtualDisplay")

    /// Serializes create/destroy across the capture-transition contexts that
    /// call them (session stop, idle suspend, capture start).
    private let lock = NSLock()
    private var policy = HeadlessDisplayPolicy()

    /// Strong reference keeping the WindowServer display alive.
    private var display: AnyObject?

    /// The Quartz display ID of the live virtual display, or nil.
    private(set) var displayID: CGDirectDisplayID?

    /// Spec of the currently attached virtual display, if any.
    private(set) var activeSpec: VirtualDisplaySpec?

    var mayAttemptCreation: Bool {
        lock.lock(); defer { lock.unlock() }
        return !policy.attempted
    }

    /// Whether this macOS exposes the private classes at the expected shape.
    static var isSupported: Bool {
        NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
            && NSClassFromString("CGVirtualDisplayMode") != nil
    }

    /// The caller owns the viewer lifecycle and waits for registration. A
    /// failed creation consumes this viewer's attempt too, so a heartbeat
    /// cannot repeatedly attach and detach monitors during display changes.
    func createIfHeadless(enabled: Bool, before: HeadlessDisplayPolicy.Inventory,
                          after: HeadlessDisplayPolicy.Inventory,
                          spec: VirtualDisplaySpec = .default) -> CGDirectDisplayID? {
        lock.lock(); defer { lock.unlock() }
        guard policy.reserveCreation(enabled: enabled, before: before, after: after) else { return nil }
        return createDisplayLocked(spec: spec)
    }

    /// Attach (or reuse if identical) a virtual display sized 1:1 to the
    /// connecting viewer's backing pixels, HiDPI scale, and refresh rate.
    /// Returns `(displayID, newlyCreated)` so callers wait for WindowServer
    /// registration only when a fresh display was attached.
    func ensureViewerMatched(spec: VirtualDisplaySpec) -> (displayID: CGDirectDisplayID, newlyCreated: Bool)? {
        lock.lock(); defer { lock.unlock() }
        if let existing = displayID, display != nil, activeSpec == spec {
            return (existing, false)
        }
        if display != nil {
            display = nil
            displayID = nil
            activeSpec = nil
        }
        guard let created = createDisplayLocked(spec: spec) else { return nil }
        return (created, true)
    }

    private func createDisplayLocked(spec: VirtualDisplaySpec) -> CGDirectDisplayID? {
        guard Self.isSupported else {
            logger.warning("CGVirtualDisplay classes unavailable on this macOS — cannot create a virtual display")
            return nil
        }

        guard
            let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
            let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
            let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
            let displayClass = NSClassFromString("CGVirtualDisplay")
        else { return nil }

        // Descriptor: plain init + KVC property sets (all declared @objc
        // properties on the private class, so KVC resolves the setters).
        let descriptor = descriptorClass.init()
        descriptor.setValue("TidalDrift Virtual Display", forKey: "name")
        descriptor.setValue(spec.pixelsWide, forKey: "maxPixelsWide")
        descriptor.setValue(spec.pixelsHigh, forKey: "maxPixelsHigh")
        descriptor.setValue(spec.sizeInMillimeters, forKey: "sizeInMillimeters")
        // Arbitrary but stable identity so macOS reuses display settings.
        descriptor.setValue(0x54_44, forKey: "vendorID")   // "TD"
        descriptor.setValue(0x56_44, forKey: "productID")  // "VD"
        descriptor.setValue(1, forKey: "serialNum")
        descriptor.setValue(DispatchQueue.main, forKey: "queue")

        // CGVirtualDisplay: alloc + initWithDescriptor:. The init consumes
        // alloc's +1 and returns +1, so claim exactly one retain.
        let allocSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString("initWithDescriptor:")
        guard
            let allocated = (displayClass as AnyObject).perform(allocSel)?.takeUnretainedValue(),
            allocated.responds(to: initSel),
            let instance = allocated.perform(initSel, with: descriptor)?.takeRetainedValue()
        else {
            logger.error("CGVirtualDisplay allocation failed")
            return nil
        }

        // Mode: initWithWidth:height:refreshRate: takes three arguments, so
        // it goes through the raw IMP instead of perform(_:with:with:).
        let modeInitSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let modeMethod = class_getInstanceMethod(modeClass, modeInitSel) else {
            logger.error("CGVirtualDisplayMode init unavailable")
            return nil
        }
        typealias ModeInit = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> Unmanaged<AnyObject>?
        let modeInit = unsafeBitCast(method_getImplementation(modeMethod), to: ModeInit.self)
        func makeMode(refreshRate: Double) -> AnyObject? {
            guard let alloc = (modeClass as AnyObject).perform(allocSel)?.takeUnretainedValue() else { return nil }
            return modeInit(alloc, modeInitSel, UInt(spec.pixelsWide), UInt(spec.pixelsHigh), refreshRate)?.takeRetainedValue()
        }

        // applySettings: returns BOOL; go through the IMP for the result.
        let applySel = NSSelectorFromString("applySettings:")
        guard let applyMethod = class_getInstanceMethod(object_getClass(instance), applySel) else {
            logger.error("CGVirtualDisplay applySettings: unavailable")
            return nil
        }
        typealias ApplySettings = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let apply = unsafeBitCast(method_getImplementation(applyMethod), to: ApplySettings.self)

        // Request 120 Hz first when the viewer supports ProMotion, falling back
        // to 60 Hz if this macOS/GPU rejects 120 Hz on a virtual display.
        var appliedHz = spec.refreshRate
        guard let primaryMode = makeMode(refreshRate: spec.refreshRate) else {
            logger.error("CGVirtualDisplayMode creation failed")
            return nil
        }
        let modes: [AnyObject]
        if spec.refreshRate > 60.0, let fallback60 = makeMode(refreshRate: 60.0) {
            modes = [primaryMode, fallback60]
        } else {
            modes = [primaryMode]
        }

        let settings = settingsClass.init()
        settings.setValue(modes, forKey: "modes")
        settings.setValue(spec.hiDPI ? 1 : 0, forKey: "hiDPI")

        if !apply(instance, applySel, settings) {
            guard spec.refreshRate > 60.0, let fallbackMode = makeMode(refreshRate: 60.0) else {
                logger.error("CGVirtualDisplay applySettings: rejected")
                return nil
            }
            let fallbackSettings = settingsClass.init()
            fallbackSettings.setValue([fallbackMode], forKey: "modes")
            fallbackSettings.setValue(spec.hiDPI ? 1 : 0, forKey: "hiDPI")
            guard apply(instance, applySel, fallbackSettings) else {
                logger.error("CGVirtualDisplay applySettings: rejected (60 Hz fallback)")
                return nil
            }
            appliedHz = 60.0
            logger.warning("🖥️ Virtual display 120 Hz mode rejected; fell back to 60 Hz")
        }

        guard let idNumber = instance.value(forKey: "displayID") as? NSNumber else {
            logger.error("CGVirtualDisplay has no displayID")
            return nil
        }

        let id = CGDirectDisplayID(idNumber.uint32Value)
        let appliedSpec = VirtualDisplaySpec(
            pixelsWide: spec.pixelsWide,
            pixelsHigh: spec.pixelsHigh,
            refreshRate: appliedHz,
            hiDPI: spec.hiDPI
        )
        display = instance
        displayID = id
        activeSpec = appliedSpec
        logger.info("🖥️ Virtual display created: ID \(id) (\(appliedSpec.pixelsWide)x\(appliedSpec.pixelsHigh)@\(Int(appliedSpec.refreshRate))Hz, hiDPI=\(appliedSpec.hiDPI))")
        return id
    }

    /// Re-arm headless virtual display creation after a display reconfiguration
    /// or wake cycle when no virtual display is currently attached.
    func resetHeadlessPolicy() {
        lock.lock(); defer { lock.unlock() }
        guard display == nil else { return }
        policy = HeadlessDisplayPolicy()
    }

    /// Release the display; WindowServer tears it down when the last
    /// reference drops.
    func destroy() {
        lock.lock(); defer { lock.unlock() }
        policy = HeadlessDisplayPolicy()
        activeSpec = nil
        guard display != nil else { return }
        display = nil
        displayID = nil
        logger.info("🖥️ Virtual display released")
    }

    deinit {
        display = nil
    }
}
