import AppKit
import Combine

/// Calls back once each time the menu panel opens. Every way of opening it
/// (click, context menu, keyboard shortcut) makes the panel key.
@MainActor
final class NetworkCheckMenuOpenObserver {
    private var subscription: AnyCancellable?

    init(center: NotificationCenter = .default, onOpen: @escaping @MainActor () -> Void) {
        subscription = center.publisher(for: NSWindow.didBecomeKeyNotification)
            .sink { note in
                MainActor.assumeIsolated {
                    guard let window = note.object as? NSWindow, Self.isMenuPanel(window) else { return }
                    onOpen()
                }
            }
    }

    static func isMenuPanel(_ window: NSWindow) -> Bool {
        window is NSPanel && window.level == .statusBar && window.canBecomeKey
    }
}

/// Runs one blocking inspection at a time. Requests that arrive meanwhile
/// share its result, or share a single follow-up run when the inputs changed.
@MainActor
final class NetworkCheckInspector<Input: Equatable & Sendable, Output: Sendable> {
    private let work: @Sendable (Input) -> Output
    private let deliver: @MainActor (Output) -> Void
    private var running: Task<Void, Never>?
    private var current: Input?
    private var followUp: Input?

    init(work: @escaping @Sendable (Input) -> Output, deliver: @escaping @MainActor (Output) -> Void) {
        self.work = work
        self.deliver = deliver
    }

    /// Pass `rerun` when the underlying system state changed after the
    /// running inspection started.
    @discardableResult
    func request(_ input: Input, rerun: Bool = false) -> Task<Void, Never> {
        if let running {
            if rerun || followUp != nil || input != current { followUp = input }
            return running
        }
        current = input
        let task = Task { [weak self, work] in
            var next: Input? = input
            while let value = next {
                let output = await Task.detached(priority: .utility) { work(value) }.value
                guard let self else { return }
                self.deliver(output)
                next = self.followUp
                self.followUp = nil
                self.current = next
            }
            self?.running = nil
        }
        running = task
        return task
    }
}

/// Refreshes once on the next main-queue turn after any change to the
/// observed objects. `objectWillChange` fires before the new value is stored
/// and also covers published state this code does not name.
@MainActor
final class NetworkCheckChangeObserver {
    private let refresh: @MainActor () -> Void
    private var queued = false
    private var subscriptions = Set<AnyCancellable>()

    init(_ changes: [AnyPublisher<Void, Never>], refresh: @escaping @MainActor () -> Void) {
        self.refresh = refresh
        Publishers.MergeMany(changes)
            .sink { [weak self] in self?.schedule() }
            .store(in: &subscriptions)
        schedule()
    }

    private func schedule() {
        guard !queued else { return }
        queued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.queued = false
                self.refresh()
            }
        }
    }
}
