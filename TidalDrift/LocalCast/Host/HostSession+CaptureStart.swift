import Foundation
import AppKit
import CoreGraphics
import ScreenCaptureKit

// MARK: - Capture-target resolution and start
//
// Split from HostSession.swift for file size; these resolve the capture
// target (display, window, or app), configure the encoder, and start the
// SCStream. Called from beginCaptureForClient and the recovery paths, always
// inside a CaptureTransitionQueue operation.

extension HostSession {

    /// Negotiated color profile for the active viewer, codec, and host hardware.
    var effectiveColorProfile: VideoColorProfile {
        let mode: LocalCastConfiguration.ColorMode =
            (configuration.colorSpaceMode == .hdr10 && configuration.colorMode == .standard8Bit)
            ? .highColor10Bit
            : configuration.colorMode
        return VideoColorProfile.negotiate(
            codec: effectiveCodec,
            mode: mode,
            viewerProfile: viewerDisplayProfile,
            viewerAuthenticated: access == .authenticated
        )
    }

    var effectiveColorSpaceMode: LocalCastConfiguration.ColorSpaceMode {
        let requested = configuration.colorSpaceMode
        guard requested == .hdr10 else { return requested }
        if #available(macOS 15.0, *), effectiveCodec == .hevc, effectiveColorProfile.is10Bit {
            return .hdr10
        }
        return .displayP3
    }

    func prepareVideo(width: Int, height: Int, frameRate: Int) throws -> (width: Int, height: Int, fps: Int) {
        // A previous stream may have finished a callback while it was
        // being detached. Only this new encoder can satisfy startup.
        pictureHealth.reset()
        let preferred = effectiveCodec
        let negotiatedColor = effectiveColorProfile
        let negotiatedSpace = effectiveColorSpaceMode
        let tuning = streamingParameters
        let thermal = StreamingThermalPolicy(state: ProcessInfo.processInfo.thermalState,
                                             enabled: configuration.thermalThrottle)
        let viewerHz = viewerDisplayProfile?.maxRefreshRate ?? 120
        let fastLAN = profileLock.withLock { _fastLANActive }
        let baseRequested: Int
        if let tuning {
            baseRequested = tuning.fps
        } else if fastLAN && viewerHz >= 120 {
            baseRequested = 120
        } else {
            baseRequested = frameRate
        }
        let harmonicTarget = StreamingTuning.harmonicFps(requested: baseRequested, displayRefreshRate: viewerHz)
        let requested = min(harmonicTarget, thermal.frameRateCap)
        let bitrate = max(5, Int(Double(effectiveBitrateMbps) * thermal.bitrateScale))
        let quality = tuning?.quality ?? configuration.encoderQuality
        for codec in preferred == .hevc ? [preferred, .h264] : [preferred] {
            let (w, h) = VideoStreamPolicy.fit(width: width, height: height,
                limit: effectiveMaxCaptureDimension, codec: codec)
            let fpsLimit = VideoStreamPolicy.fps(120, codec: codec, width: w, height: h)
            let fps = min(requested, fpsLimit)
            let colorProfile: VideoColorProfile = codec == .hevc ? negotiatedColor : .sdr8Bit420
            let spaceMode: LocalCastConfiguration.ColorSpaceMode =
                (codec == .hevc || negotiatedSpace != .hdr10) ? negotiatedSpace : .displayP3
            let started: Bool
            if colorProfile == .sdr8Bit420 && spaceMode == .srgb {
                started = encoder.setup(width: w, height: h, codec: codec, bitrateMbps: bitrate,
                                        fps: fps, quality: quality, allowDimensionFallback: false)
            } else {
                started = encoder.setup(width: w, height: h, codec: codec, bitrateMbps: bitrate,
                                        fps: fps, quality: quality, allowDimensionFallback: false,
                                        colorProfile: colorProfile, colorSpaceMode: spaceMode)
            }
            guard started else { continue }
            captureManager.colorProfile = codec == .hevc ? encoder.activeColorProfile : .sdr8Bit420
            captureManager.colorSpaceMode = encoder.activeColorSpaceMode
            recordPreparedVideo(width: w, height: h, fpsLimit: fpsLimit, fellBackToH264: codec != preferred)
            forceInitialKeyframes()
            return (w, h, fps)
        }
        throw LocalCastError.encoderInitializationFailed
    }

    /// Displays ScreenCaptureKit can actually deliver frames from. A
    /// clamshelled built-in panel either vanishes from the list or lingers
    /// as an inactive/asleep entry that produces no frames. Excluding it
    /// from capture does not establish that the Mac has no connected display.
    static func usableDisplays(in content: SCShareableContent) -> [SCDisplay] {
        content.displays.filter {
            CGDisplayIsActive($0.displayID) != 0 && CGDisplayIsAsleep($0.displayID) == 0
        }
    }

    static func displayInventory(_ content: SCShareableContent) -> HeadlessDisplayPolicy.Inventory {
        let usableShareable = usableDisplays(in: content).count
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else {
            return .init(
                usableShareableCount: usableShareable,
                usableOnlineCount: nil,
                totalShareableCount: content.displays.count,
                totalOnlineCount: nil
            )
        }
        guard count > 0 else {
            return .init(
                usableShareableCount: usableShareable,
                usableOnlineCount: 0,
                totalShareableCount: content.displays.count,
                totalOnlineCount: 0
            )
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        var actual: UInt32 = 0
        guard CGGetOnlineDisplayList(count, &displays, &actual) == .success else {
            return .init(
                usableShareableCount: usableShareable,
                usableOnlineCount: nil,
                totalShareableCount: content.displays.count,
                totalOnlineCount: nil
            )
        }
        let usableOnline = displays.prefix(Int(actual)).reduce(UInt32(0)) { total, id in
            let usable = CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0
            return total + (usable ? 1 : 0)
        }
        return .init(
            usableShareableCount: usableShareable,
            usableOnlineCount: usableOnline,
            totalShareableCount: content.displays.count,
            totalOnlineCount: actual
        )
    }

    /// True when at least one active, awake Quartz display other than
    /// `virtualDisplayID` is currently online.
    static func hasUsablePhysicalDisplay(excluding virtualDisplayID: CGDirectDisplayID?) -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        var actual: UInt32 = 0
        guard CGGetOnlineDisplayList(count, &displays, &actual) == .success else { return false }
        return displays.prefix(Int(actual)).contains { id in
            id != virtualDisplayID && CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0
        }
    }

    /// Update the input injector with the current capture bounds
    func updateInputBounds() {
        inputInjector.captureBounds = captureManager.captureBounds

        if let bounds = captureManager.captureBounds {
            logger.info("🎯 Input bounds set to: \(NSStringFromRect(bounds))")
        } else {
            logger.info("🎯 Input bounds set to full screen")
        }
    }

    /// Start full display capture (original behavior)
    func startFullDisplayCapture() async throws {
        targetPID = nil  // No window to resize in full display mode

        // Resolve the display from what ScreenCaptureKit can actually see.
        // CGMainDisplayID() returns a stale or detached ID while the lid is
        // closed or immediately after a network wake, and hardcoding it
        // failed lid-closed sessions with "Display 1 not found in available
        // displays" even when another display (external, or a virtual one)
        // was capturable. Prefer the main display when present, otherwise
        // capture the first usable one.
        var content = try await ScreenCaptureManager.fetchShareableContent(excludingDesktopWindows: false, onScreenWindowsOnly: true)
        var usable = Self.usableDisplays(in: content)
        let viewerSpec = viewerDisplayProfile.map(VirtualDisplaySpec.init(profile:)) ?? .default
        var preferredDisplayID: CGDirectDisplayID?

        // Opt-in 1:1 viewer display matching: attach a temporary HiDPI virtual
        // display sized to the viewer's native backing pixels and refresh rate.
        // Skip on loopback so we do not shift the local user's own desktop.
        if configuration.matchViewerDisplay, !isLoopbackConnection, let profile = viewerDisplayProfile {
            let spec = VirtualDisplaySpec(profile: profile)
            if let result = virtualDisplay.ensureViewerMatched(spec: spec) {
                preferredDisplayID = result.displayID
                if result.newlyCreated {
                    lastVirtualDisplayAttachUptime = ProcessInfo.processInfo.systemUptime
                    try await Task.sleep(for: .milliseconds(700))
                    content = try await ScreenCaptureManager.fetchShareableContent(excludingDesktopWindows: false, onScreenWindowsOnly: true)
                    usable = Self.usableDisplays(in: content)
                }
            }
        } else if !usable.isEmpty, let existingVirtual = virtualDisplay.displayID,
                  usable.contains(where: { $0.displayID != existingVirtual }) {
            // A physical display is active and awake (or viewer-matching was
            // turned off); release the temporary virtual display and return to
            // the physical one.
            lastVirtualDisplayAttachUptime = ProcessInfo.processInfo.systemUptime
            virtualDisplay.destroy()
            try await Task.sleep(for: .milliseconds(350))
            content = try await ScreenCaptureManager.fetchShareableContent(excludingDesktopWindows: false, onScreenWindowsOnly: true)
            usable = Self.usableDisplays(in: content).filter { $0.displayID != existingVirtual }
        }

        if usable.isEmpty, allowHeadlessDisplay, virtualDisplay.mayAttemptCreation {
            let before = Self.displayInventory(content)
            if before.isHeadless {
                // Let a wake or a Screen Sharing display-mode switch settle.
                try await Task.sleep(for: .milliseconds(700))
                content = try await ScreenCaptureManager.fetchShareableContent(excludingDesktopWindows: false, onScreenWindowsOnly: true)
                guard isRunning, hasActiveClient, authState == .authenticated else { throw CancellationError() }
                if let created = virtualDisplay.createIfHeadless(enabled: allowHeadlessDisplay, before: before,
                                                                 after: Self.displayInventory(content),
                                                                 spec: viewerSpec) {
                    preferredDisplayID = created
                    lastVirtualDisplayAttachUptime = ProcessInfo.processInfo.systemUptime
                    // Keep the display until this viewer leaves or a physical
                    // display wakes, even when WindowServer registration takes
                    // longer than this probe.
                    try await Task.sleep(for: .milliseconds(700))
                    content = try await ScreenCaptureManager.fetchShareableContent(excludingDesktopWindows: false, onScreenWindowsOnly: true)
                }
                usable = Self.usableDisplays(in: content)
            }
        }

        let mainID = CGMainDisplayID()
        let preferred = preferredDisplayID.flatMap { id in usable.first(where: { $0.displayID == id }) }
        guard let display = preferred ?? usable.first(where: { $0.displayID == mainID }) ?? usable.first else {
            logger.info("Waiting for a display available to ScreenCaptureKit")
            throw LocalCastError.noDisplayAvailable
        }
        let displayID = display.displayID
        if displayID != mainID {
            logger.warning("Main display \(mainID) not capturable — falling back to display \(displayID) (\(display.width)x\(display.height) points)")
        } else {
            logger.info("Using display ID: \(displayID)")
        }

        // Get display mode for native resolution info. Fall back to the
        // SCDisplay point size (better than 0x0) if Core Graphics has no mode
        // for the resolved display.
        let mode = CGDisplayCopyDisplayMode(displayID)
        var nativeWidth = mode?.pixelWidth ?? CGDisplayPixelsWide(displayID)
        var nativeHeight = mode?.pixelHeight ?? CGDisplayPixelsHigh(displayID)
        if nativeWidth == 0 || nativeHeight == 0 {
            nativeWidth = display.width
            nativeHeight = display.height
        }

        let (width, height) = VideoStreamPolicy.fit(width: nativeWidth, height: nativeHeight,
            limit: effectiveMaxCaptureDimension, codec: effectiveCodec)
        try await captureManager.startCapture(
            displayID: displayID,
            width: width,
            height: height,
            frameRate: configuration.targetFrameRate
        )
    }

    /// Start window-specific capture
    func startWindowCapture(windowID: CGWindowID) async throws {
        // Look up the owning PID so we can resize the window later via Accessibility
        if let infoList = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
           let info = infoList.first,
           let pid = info[kCGWindowOwnerPID as String] as? pid_t {
            targetPID = pid
            logger.info("📐 Stored target PID \(pid) for window resize")
        }

        try await captureManager.startWindowCapture(
            windowID: windowID,
            frameRate: configuration.targetFrameRate,
            maxDimension: effectiveMaxCaptureDimension
        )
    }

    /// Start app-specific capture
    func startAppCapture(processID: pid_t) async throws {
        targetPID = processID

        try await captureManager.startAppCapture(
            processID: processID,
            frameRate: configuration.targetFrameRate,
            maxDimension: effectiveMaxCaptureDimension
        )
    }
}
