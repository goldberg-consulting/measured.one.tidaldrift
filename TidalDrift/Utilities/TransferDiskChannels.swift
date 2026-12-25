import Foundation

/// Bounded channel from a blocking POSIX disk-reader queue to an async sender task.
final class DiskProducerAsyncConsumer: @unchecked Sendable {
    private let capacity: Int
    private let condition = NSCondition()
    private var buffer: [Data] = []
    private var head = 0
    private var finished = false
    private var cancelled = false
    private var error: Error?
    private var waiter: CheckedContinuation<Data?, Error>?

    init(capacity: Int = 4) {
        self.capacity = max(1, capacity)
    }

    /// Called on the blocking disk-reader DispatchQueue. Returns false if cancelled.
    func push(_ chunk: Data) -> Bool {
        condition.lock()
        while !cancelled && (buffer.count - head) >= capacity {
            condition.wait()
        }
        if cancelled {
            condition.unlock()
            return false
        }
        if let cont = waiter {
            waiter = nil
            condition.unlock()
            cont.resume(returning: chunk)
            return true
        }
        buffer.append(chunk)
        condition.unlock()
        return true
    }

    /// Called on the blocking disk-reader DispatchQueue when reading completes or fails.
    func finish(error: Error? = nil) {
        condition.lock()
        finished = true
        if let error, self.error == nil { self.error = error }
        let cont = waiter
        let storedError = self.error
        let hasBuffered = head < buffer.count
        if cont != nil && !hasBuffered {
            waiter = nil
        }
        condition.broadcast()
        condition.unlock()

        if let cont, !hasBuffered {
            if let storedError {
                cont.resume(throwing: storedError)
            } else {
                cont.resume(returning: nil)
            }
        }
    }

    func cancel() {
        condition.lock()
        cancelled = true
        let cont = waiter
        waiter = nil
        buffer.removeAll()
        head = 0
        condition.broadcast()
        condition.unlock()
        cont?.resume(throwing: CancellationError())
    }

    func next() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                condition.lock()
                if cancelled {
                    condition.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                if head < buffer.count {
                    let item = buffer[head]
                    head += 1
                    if head == buffer.count {
                        buffer.removeAll(keepingCapacity: true)
                        head = 0
                    } else if head >= capacity {
                        buffer.removeFirst(head)
                        head = 0
                    }
                    condition.signal()
                    condition.unlock()
                    cont.resume(returning: item)
                    return
                }
                if finished {
                    let storedError = error
                    condition.unlock()
                    if let storedError {
                        cont.resume(throwing: storedError)
                    } else {
                        cont.resume(returning: nil)
                    }
                    return
                }
                waiter = cont
                condition.unlock()
            }
        } onCancel: {
            self.cancel()
        }
    }
}

/// Bounded channel from an async network-reader task to a blocking POSIX disk-writer queue.
final class AsyncProducerDiskConsumer: @unchecked Sendable {
    private let capacity: Int
    private let condition = NSCondition()
    private var buffer: [Data] = []
    private var head = 0
    private var finished = false
    private var cancelled = false
    private var error: Error?
    private var pushWaiter: CheckedContinuation<Void, Error>?

    init(capacity: Int = 4) {
        self.capacity = max(1, capacity)
    }

    func push(_ chunk: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                condition.lock()
                if let storedError = error {
                    condition.unlock()
                    cont.resume(throwing: storedError)
                    return
                }
                if cancelled {
                    condition.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                if (buffer.count - head) < capacity {
                    buffer.append(chunk)
                    condition.signal()
                    condition.unlock()
                    cont.resume()
                    return
                }
                buffer.append(chunk)
                condition.signal()
                pushWaiter = cont
                condition.unlock()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func finish(error: Error? = nil) {
        condition.lock()
        finished = true
        if let error, self.error == nil { self.error = error }
        let cont = pushWaiter
        pushWaiter = nil
        let storedError = self.error
        condition.broadcast()
        condition.unlock()
        if let cont {
            if let storedError {
                cont.resume(throwing: storedError)
            } else {
                cont.resume()
            }
        }
    }

    func fail(_ error: Error) {
        finish(error: error)
    }

    func cancel() {
        condition.lock()
        cancelled = true
        let cont = pushWaiter
        pushWaiter = nil
        buffer.removeAll()
        head = 0
        condition.broadcast()
        condition.unlock()
        cont?.resume(throwing: CancellationError())
    }

    /// Called on the blocking disk-writer DispatchQueue.
    func pop() -> Result<Data?, Error> {
        condition.lock()
        while head == buffer.count && !finished && !cancelled && error == nil {
            condition.wait()
        }
        if cancelled {
            condition.unlock()
            return .failure(CancellationError())
        }
        if let storedError = error {
            condition.unlock()
            return .failure(storedError)
        }
        if head < buffer.count {
            let item = buffer[head]
            head += 1
            if head == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= capacity {
                buffer.removeFirst(head)
                head = 0
            }
            let cont: CheckedContinuation<Void, Error>?
            if (buffer.count - head) <= capacity, let waiter = pushWaiter {
                pushWaiter = nil
                cont = waiter
            } else {
                cont = nil
            }
            condition.unlock()
            cont?.resume()
            return .success(item)
        }
        condition.unlock()
        return .success(nil)
    }
}
