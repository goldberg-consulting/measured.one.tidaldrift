import Foundation
import Network
import os

/// Shared TCP socket tuning for high-throughput LAN file transfers (10 GbE).
enum TransferTCPParameters {
    static func make() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .responsiveData
        return params
    }
}

/// Reusable connection-scoped deadline watchdog backed by one DispatchSourceTimer.
/// On the steady-state hot path (monotonic deadlines), registering and completing
/// operations performs zero TaskGroup allocations and zero timer syscalls.
final class TCPDeadlineWatchdog: @unchecked Sendable {
    private struct Entry {
        let deadline: UInt64
        let onTimeout: @Sendable () -> Void
    }

    private struct State {
        var nextID: UInt64 = 1
        var entries: [UInt64: Entry] = [:]
        var armedDeadline: UInt64 = .max
        var invalidated = false
    }

    private let timer: DispatchSourceTimer
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(queue: DispatchQueue) {
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .distantFuture)
        timer.setEventHandler { [weak self] in
            self?.fireExpired()
        }
        timer.resume()
    }

    deinit {
        invalidate()
    }

    func register(timeoutSeconds: TimeInterval, onTimeout: @escaping @Sendable () -> Void) -> UInt64 {
        let clamped = max(0.001, timeoutSeconds)
        let now = DispatchTime.now().uptimeNanoseconds
        let delta = UInt64(min(clamped, 86_400) * 1_000_000_000)
        let deadline = now &+ delta

        let (id, shouldSchedule) = state.withLock { current -> (UInt64, Bool) in
            guard !current.invalidated else { return (0, false) }
            let id = current.nextID
            current.nextID &+= 1
            current.entries[id] = Entry(deadline: deadline, onTimeout: onTimeout)
            if deadline < current.armedDeadline {
                current.armedDeadline = deadline
                return (id, true)
            }
            return (id, false)
        }
        if shouldSchedule {
            timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline))
        }
        return id
    }

    func complete(_ id: UInt64) {
        guard id != 0 else { return }
        state.withLock { current in
            current.entries.removeValue(forKey: id)
        }
    }

    func invalidate() {
        let shouldCancel = state.withLock { current -> Bool in
            if current.invalidated { return false }
            current.invalidated = true
            current.entries.removeAll()
            current.armedDeadline = .max
            return true
        }
        if shouldCancel {
            timer.cancel()
        }
    }

    private func fireExpired() {
        let now = DispatchTime.now().uptimeNanoseconds
        let (expired, nextDeadline) = state.withLock { current -> ([@Sendable () -> Void], UInt64) in
            guard !current.invalidated else { return ([], .max) }
            var callbacks: [@Sendable () -> Void] = []
            var earliest: UInt64 = .max
            for (id, entry) in current.entries {
                if entry.deadline <= now {
                    callbacks.append(entry.onTimeout)
                    current.entries.removeValue(forKey: id)
                } else if entry.deadline < earliest {
                    earliest = entry.deadline
                }
            }
            current.armedDeadline = earliest
            return (callbacks, earliest)
        }
        if nextDeadline == .max {
            timer.schedule(deadline: .distantFuture)
        } else {
            timer.schedule(deadline: DispatchTime(uptimeNanoseconds: nextDeadline))
        }
        for callback in expired {
            callback()
        }
    }
}

/// Pipelined NWConnection wrapper with bounded in-flight writes, single-callback
/// bulk reads, and watchdog deadlines without per-chunk TaskGroup overhead.
final class PipelinedTCPConnection: @unchecked Sendable {
    private struct WriteState {
        var inFlight = 0
        var error: Error?
        var cancelled = false
        var creditWaiters: [CheckedContinuation<Void, Error>] = []
        var flushWaiters: [CheckedContinuation<Void, Error>] = []
    }

    private struct OpState<T: Sendable> {
        var completed = false
        var earlyResult: Result<T, Error>?
        var continuation: CheckedContinuation<T, Error>?
    }

    let connection: NWConnection
    let queue: DispatchQueue
    private let maxInFlight: Int
    private let watchdog: TCPDeadlineWatchdog
    private let writeState = OSAllocatedUnfairLock(initialState: WriteState())

    init(connection: NWConnection, queue: DispatchQueue, maxInFlight: Int = 4) {
        self.connection = connection
        self.queue = queue
        self.maxInFlight = max(1, maxInFlight)
        self.watchdog = TCPDeadlineWatchdog(queue: queue)
    }

    func cancel() {
        let (credits, flushes) = writeState.withLock { current -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>]) in
            current.cancelled = true
            if current.error == nil { current.error = CancellationError() }
            let credits = current.creditWaiters
            let flushes = current.flushWaiters
            current.creditWaiters.removeAll()
            current.flushWaiters.removeAll()
            return (credits, flushes)
        }
        watchdog.invalidate()
        connection.cancel()
        for waiter in credits { waiter.resume(throwing: CancellationError()) }
        for waiter in flushes { waiter.resume(throwing: CancellationError()) }
    }

    func awaitReady(timeout: TimeInterval, timeoutError: Error, failureError: Error) async throws {
        try await withWatchdog(seconds: timeout, timeoutError: timeoutError) { resolve in
            self.connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    resolve(.success(()))
                case .failed, .waiting, .cancelled:
                    resolve(.failure(failureError))
                default:
                    break
                }
            }
            self.connection.start(queue: self.queue)
        }
    }

    func write(_ data: Data, timeout: TimeInterval, timeoutError: Error, mapError: @escaping @Sendable (NWError) -> Error) async throws {
        try await writePipelined(data, timeout: timeout, timeoutError: timeoutError, mapError: mapError)
        try await flush()
    }

    func writePipelined(_ data: Data, timeout: TimeInterval, timeoutError: Error, mapError: @escaping @Sendable (NWError) -> Error) async throws {
        try Task.checkCancellation()
        try await acquireWriteCredit()

        let finished = OSAllocatedUnfairLock(initialState: false)
        let opID = watchdog.register(timeoutSeconds: timeout) { [weak self] in
            guard let self else { return }
            let shouldFail = finished.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if shouldFail {
                self.failWrites(with: timeoutError)
            }
        }

        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.watchdog.complete(opID)
            let shouldRelease = finished.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if shouldRelease {
                self.releaseWriteCredit(error: error.map(mapError))
            } else {
                self.decrementInFlightAfterTimeout()
            }
        })
    }

    func flush() async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let immediate: Result<Void, Error>? = writeState.withLock { current in
                    if let error = current.error { return .failure(error) }
                    if current.cancelled { return .failure(CancellationError()) }
                    if current.inFlight == 0 { return .success(()) }
                    current.flushWaiters.append(cont)
                    return nil
                }
                if let immediate { cont.resume(with: immediate) }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func readExactly(
        _ count: Int,
        timeout: TimeInterval,
        eofAllowed: Bool,
        timeoutError: Error,
        eofError: Error,
        mapError: @escaping @Sendable (NWError) -> Error
    ) async throws -> Data? {
        try await withWatchdog(seconds: timeout, timeoutError: timeoutError) { resolve in
            let accumulator = ReadAccumulator(
                connection: self.connection,
                count: count,
                eofAllowed: eofAllowed,
                eofError: eofError,
                mapError: mapError,
                resolve: resolve
            )
            accumulator.receiveNext()
        }
    }

    private func acquireWriteCredit() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let immediate: Result<Void, Error>? = writeState.withLock { current in
                    if let error = current.error { return .failure(error) }
                    if current.cancelled { return .failure(CancellationError()) }
                    if current.inFlight < self.maxInFlight {
                        current.inFlight += 1
                        return .success(())
                    }
                    current.creditWaiters.append(cont)
                    return nil
                }
                if let immediate { cont.resume(with: immediate) }
            }
        } onCancel: {
            self.cancel()
        }
    }

    private struct CreditRelease {
        let nextCredit: CheckedContinuation<Void, Error>?
        let failedCredits: [CheckedContinuation<Void, Error>]
        let flushes: [CheckedContinuation<Void, Error>]
        let failure: Error?
    }

    private func releaseWriteCredit(error: Error?) {
        let action = writeState.withLock { current -> CreditRelease in
            if let error, current.error == nil {
                current.error = error
            }
            if let failure = current.error {
                current.inFlight = max(0, current.inFlight - 1)
                let credits = current.creditWaiters
                current.creditWaiters.removeAll()
                let flushes = current.inFlight == 0 ? current.flushWaiters : []
                if current.inFlight == 0 { current.flushWaiters.removeAll() }
                return CreditRelease(nextCredit: nil, failedCredits: credits, flushes: flushes, failure: failure)
            }
            if !current.creditWaiters.isEmpty {
                let next = current.creditWaiters.removeFirst()
                return CreditRelease(nextCredit: next, failedCredits: [], flushes: [], failure: nil)
            }
            current.inFlight = max(0, current.inFlight - 1)
            let flushes = current.inFlight == 0 ? current.flushWaiters : []
            if current.inFlight == 0 { current.flushWaiters.removeAll() }
            return CreditRelease(nextCredit: nil, failedCredits: [], flushes: flushes, failure: nil)
        }

        if let next = action.nextCredit { next.resume() }
        if let failure = action.failure {
            for waiter in action.failedCredits { waiter.resume(throwing: failure) }
            for waiter in action.flushes { waiter.resume(throwing: failure) }
        } else {
            for waiter in action.flushes { waiter.resume() }
        }
    }

    private func failWrites(with error: Error) {
        let (credits, flushes, finalError) = writeState.withLock { current -> ([CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Error>], Error) in
            if current.error == nil { current.error = error }
            let err = current.error ?? error
            let credits = current.creditWaiters
            let flushes = current.flushWaiters
            current.creditWaiters.removeAll()
            current.flushWaiters.removeAll()
            return (credits, flushes, err)
        }
        connection.cancel()
        for waiter in credits { waiter.resume(throwing: finalError) }
        for waiter in flushes { waiter.resume(throwing: finalError) }
    }

    private func decrementInFlightAfterTimeout() {
        let (flushes, err) = writeState.withLock { current -> ([CheckedContinuation<Void, Error>], Error?) in
            current.inFlight = max(0, current.inFlight - 1)
            guard current.inFlight == 0 else { return ([], nil) }
            let waiters = current.flushWaiters
            current.flushWaiters.removeAll()
            return (waiters, current.error)
        }
        for waiter in flushes {
            if let err { waiter.resume(throwing: err) } else { waiter.resume() }
        }
    }

    private func withWatchdog<T: Sendable>(
        seconds: TimeInterval,
        timeoutError: Error,
        _ start: @escaping (@escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        let opState = OSAllocatedUnfairLock(initialState: OpState<T>())
        let opIDBox = OSAllocatedUnfairLock(initialState: UInt64(0))

        let resolve: @Sendable (Result<T, Error>) -> Void = { [weak self] result in
            let id = opIDBox.withLock { $0 }
            self?.watchdog.complete(id)
            let continuation = opState.withLock { current -> CheckedContinuation<T, Error>? in
                if current.completed { return nil }
                current.completed = true
                if let cont = current.continuation {
                    current.continuation = nil
                    return cont
                }
                current.earlyResult = result
                return nil
            }
            continuation?.resume(with: result)
        }

        let opID = watchdog.register(timeoutSeconds: seconds) { [weak self] in
            self?.connection.cancel()
            resolve(.failure(timeoutError))
        }
        opIDBox.withLock { $0 = opID }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                let early = opState.withLock { current -> Result<T, Error>? in
                    if let result = current.earlyResult {
                        current.earlyResult = nil
                        return result
                    }
                    current.continuation = cont
                    return nil
                }
                if let early {
                    cont.resume(with: early)
                    return
                }
                start(resolve)
            }
        } onCancel: {
            self.connection.cancel()
            resolve(.failure(CancellationError()))
        }
    }
}

private final class ReadAccumulator: @unchecked Sendable {
    private let connection: NWConnection
    private let count: Int
    private let eofAllowed: Bool
    private let eofError: Error
    private let mapError: @Sendable (NWError) -> Error
    private let resolve: @Sendable (Result<Data?, Error>) -> Void
    private var buffer = Data()
    private var emptyReads = 0

    init(
        connection: NWConnection,
        count: Int,
        eofAllowed: Bool,
        eofError: Error,
        mapError: @escaping @Sendable (NWError) -> Error,
        resolve: @escaping @Sendable (Result<Data?, Error>) -> Void
    ) {
        self.connection = connection
        self.count = count
        self.eofAllowed = eofAllowed
        self.eofError = eofError
        self.mapError = mapError
        self.resolve = resolve
    }

    func receiveNext() {
        let remaining = count - buffer.count
        connection.receive(minimumIncompleteLength: remaining, maximumLength: remaining) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                self.emptyReads = 0
                if self.buffer.isEmpty && data.count == self.count {
                    self.resolve(.success(data))
                    return
                }
                if self.buffer.isEmpty {
                    self.buffer.reserveCapacity(self.count)
                }
                self.buffer.append(data)
                if self.buffer.count == self.count {
                    self.resolve(.success(self.buffer))
                    return
                }
                if isComplete {
                    self.resolve(.failure(self.eofError))
                    return
                }
                if let error {
                    self.resolve(.failure(self.mapError(error)))
                    return
                }
                self.receiveNext()
            } else if isComplete {
                if self.buffer.isEmpty && self.eofAllowed {
                    self.resolve(.success(nil))
                } else {
                    self.resolve(.failure(self.eofError))
                }
            } else if let error {
                self.resolve(.failure(self.mapError(error)))
            } else {
                self.emptyReads += 1
                guard self.emptyReads <= 32 else {
                    self.resolve(.failure(self.eofError))
                    return
                }
                self.receiveNext()
            }
        }
    }
}

