import Foundation
import AppKit
import CoreGraphics

/// Process-wide weak-observer hub for `CGDisplayRegisterReconfigurationCallback`.
/// Registers a single C callback with `userInfo: nil` so short-lived `HostSession`
/// instances never risk a dangling pointer dereference across `deinit`.
private final class DisplayReconfigurationHub {
    static let shared = DisplayReconfigurationHub()
    private let lock = NSLock()
    private var handlers: [UUID: (CGDirectDisplayID, CGDisplayChangeSummaryFlags) -> Void] = [:]
    private var registered = false

    func add(_ handler: @escaping (CGDirectDisplayID, CGDisplayChangeSummaryFlags) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        handlers[id] = handler
        if !registered {
            registered = CGDisplayRegisterReconfigurationCallback(Self.callback, nil) == .success
        }
        lock.unlock()
        return id
    }

    func remove(_ id: UUID) {
        lock.lock()
        handlers.removeValue(forKey: id)
        lock.unlock()
    }

    private static let callback: CGDisplayReconfigurationCallBack = { displayID, flags, _ in
        guard !flags.contains(.beginConfigurationFlag) else { return }
        let snapshot = shared.lock.withLock { Array(shared.handlers.values) }
        for handler in snapshot {
            handler(displayID, flags)
        }
    }
}

// MARK: - Display sleep/wake & reconfiguration lifecycle

extension HostSession {
    static let relevantDisplayReconfigurationFlags: CGDisplayChangeSummaryFlags = [
        .addFlag, .removeFlag, .enabledFlag, .disabledFlag,
        .setModeFlag, .setMainFlag, .desktopShapeChangedFlag,
        .mirrorFlag, .unMirrorFlag
    ]

    func observeDisplayChanges() {
        displayChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleDisplayChangeRestart()
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        screensDidSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleScreensDidSleep()
        }
        screensDidWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleScreensDidWake()
        }

        displayReconfigurationToken = DisplayReconfigurationHub.shared.add { [weak self] displayID, flags in
            self?.handleDisplayReconfiguration(displayID: displayID, flags: flags)
        }
    }

    func removeDisplayObservers() {
        if let observer = displayChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            displayChangeObserver = nil
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if let observer = screensDidSleepObserver {
            workspaceCenter.removeObserver(observer)
            screensDidSleepObserver = nil
        }
        if let observer = screensDidWakeObserver {
            workspaceCenter.removeObserver(observer)
            screensDidWakeObserver = nil
        }
        if let token = displayReconfigurationToken {
            DisplayReconfigurationHub.shared.remove(token)
            displayReconfigurationToken = nil
        }
        displayChangeQueue.async { [workItem = displayChangeRestartWorkItem] in
            workItem?.cancel()
        }
        displayChangeRestartWorkItem = nil
    }

    /// Proactively suspend capture before display sleep so lid close does not
    /// burn the failure budget or stall an in-flight SCStream.
    func handleScreensDidSleep() {
        guard isRunning else { return }
        displayChangeQueue.async { [weak self] in
            self?.displayChangeRestartWorkItem?.cancel()
            self?.displayChangeRestartWorkItem = nil
        }
        let state = withCaptureState { () -> (hadCapture: Bool, viewerEpoch: UInt64) in
            captureFailurePolicy.recordDisplaySleep()
            return (captureActive, captureViewerEpoch)
        }
        logger.info("🖥️ Displays went to sleep — suspending LocalCast capture cleanly")
        guard state.hadCapture else { return }
        captureTransitions.enqueue { [weak self] in
            guard let self else { return }
            self.stopWindowTracking()
            self.refiner.cancel()
            await self.captureManager.stopCapture()
            self.encoder.invalidate()
            self.transport.resetMediaPacing()
            self.pictureHealth.reset()
            self.endStreamActivity()
            self.withCaptureState {
                if self.captureViewerEpoch == state.viewerEpoch {
                    self.captureActive = false
                }
            }
        }
    }

    /// Resume capture and tear down any temporary headless virtual display when
    /// physical displays wake (for example, reopening a MacBook lid).
    func handleScreensDidWake() {
        guard isRunning else { return }
        virtualDisplay.resetHeadlessPolicy()
        let resumed = withCaptureState { captureFailurePolicy.resumeFromSystemInterruption() }
        logger.info("🖥️ Displays woke (cleared interruption: \(resumed)) — scheduling capture resume")
        releaseIdleHeadlessVirtualDisplayIfPhysicalAwake()
        scheduleDisplayChangeRestart(forceWakeResume: true)
    }

    func handleDisplayReconfiguration(displayID: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        guard isRunning else { return }
        guard !flags.isDisjoint(with: Self.relevantDisplayReconfigurationFlags) else { return }
        if displayID == virtualDisplay.displayID,
           ProcessInfo.processInfo.systemUptime - lastVirtualDisplayAttachUptime < 2.5 {
            return
        }
        let displayAppeared = flags.contains(.addFlag) || flags.contains(.enabledFlag)
        if displayAppeared {
            virtualDisplay.resetHeadlessPolicy()
            _ = withCaptureState { captureFailurePolicy.resumeFromSystemInterruption() }
            if displayID != virtualDisplay.displayID {
                releaseIdleHeadlessVirtualDisplayIfPhysicalAwake()
            }
        }
        scheduleDisplayChangeRestart(forceWakeResume: displayAppeared)
    }

    /// Synchronous pre-sleep cleanup invoked on `kIOMessageSystemWillSleep`
    /// before `IOAllowPowerChange` lets macOS suspend the process.
    func prepareForSystemSleep() {
        withCaptureState {
            captureFailurePolicy.recordDisplaySleep()
            captureActive = false
        }
        cancelDimensionUpdate()
        clientIdleTimer?.cancel()
        clientIdleTimer = nil
        endStreamActivity()
        releaseUserActivityAssertion()
        stopWindowTracking()
        transport.stopListening()
        _ = encoder.tryInvalidateNow()
    }

    private func releaseIdleHeadlessVirtualDisplayIfPhysicalAwake() {
        guard !configuration.matchViewerDisplay,
              !hasActiveClient,
              let virtualID = virtualDisplay.displayID,
              Self.hasUsablePhysicalDisplay(excluding: virtualID) else { return }
        captureTransitions.enqueue { [weak self] in
            guard let self, !self.configuration.matchViewerDisplay, !self.hasActiveClient else { return }
            self.lastVirtualDisplayAttachUptime = ProcessInfo.processInfo.systemUptime
            self.virtualDisplay.destroy()
        }
    }

    /// Debounced: Screen Sharing connect/disconnect and lid reopen fire several
    /// parameter changes in quick succession (mode switch, color profile,
    /// safe-area), so coalesce them into a single capture rebuild once settled.
    func scheduleDisplayChangeRestart(forceWakeResume: Bool = false) {
        displayChangeQueue.async { [weak self] in
            guard let self else { return }
            self.displayChangeRestartWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.performDebouncedDisplayRestart(forceWakeResume: forceWakeResume)
            }
            self.displayChangeRestartWorkItem = work
            self.displayChangeQueue.asyncAfter(deadline: .now() + Self.displayChangeDebounce, execute: work)
        }
    }

    private func performDebouncedDisplayRestart(forceWakeResume: Bool) {
        guard isRunning else { return }
        if !forceWakeResume,
           ProcessInfo.processInfo.systemUptime - lastVirtualDisplayAttachUptime < 2.5 {
            return
        }
        releaseIdleHeadlessVirtualDisplayIfPhysicalAwake()
        guard hasActiveClient else { return }

        if forceWakeResume || Self.hasUsablePhysicalDisplay(excluding: virtualDisplay.displayID) {
            _ = withCaptureState { captureFailurePolicy.resumeFromSystemInterruption() }
        }
        if withCaptureState({ captureActive }) {
            logger.info("🖥️ Display parameters changed — rebuilding capture at the new mode")
            Task { [weak self] in
                guard let self else { return }
                await self.retarget(to: self.captureTarget)
            }
        } else if authState == .authenticated, !isCapturePaused {
            logger.info("🖥️ Display appeared with a waiting viewer — starting capture")
            encoder.invalidate()
            beginCaptureForClient()
            encoder.forceKeyFrame()
        }
    }
}
