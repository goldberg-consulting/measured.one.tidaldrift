import Foundation

struct NetworkCheckUDPError: Equatable {
    let code: Int32
    let date: Date
    let count: Int

    var message: String { String(cString: strerror(code)) }

    var hint: String? {
        switch code {
        case EHOSTUNREACH, EHOSTDOWN:
            return "The other device may be offline, or Local Network access may be off."
        case ENETUNREACH, ENETDOWN, EADDRNOTAVAIL:
            return "This Mac lost its route to the local network."
        case EPERM, EACCES:
            return "A VPN, firewall, or filter may be blocking local traffic."
        case ECONNREFUSED:
            return "The other device was reachable, but LocalCast was not listening."
        default:
            return nil
        }
    }
}

/// Remembers the most recent LocalCast UDP failure in this app run. Only the
/// error number is kept. Called from send queues, so all access is locked.
final class NetworkCheckUDPErrors: @unchecked Sendable {
    static let shared = NetworkCheckUDPErrors()

    private let lock = NSLock()
    private var latest: NetworkCheckUDPError?

    var last: NetworkCheckUDPError? { lock.withLock { latest } }

    /// Backpressure and oversized path-MTU probes are expected during streaming.
    /// Runs under the socket's send lock, so it must not allocate.
    /// `EWOULDBLOCK` equals `EAGAIN` on Darwin.
    static func isNotable(_ code: Int32) -> Bool {
        switch code {
        case 0, EINTR, EAGAIN, ENOBUFS, EMSGSIZE: return false
        default: return true
        }
    }

    func record(_ code: Int32, at date: Date = Date()) {
        guard Self.isNotable(code) else { return }
        lock.withLock {
            latest = NetworkCheckUDPError(code: code, date: date, count: (latest?.count ?? 0) + 1)
        }
    }

    /// Records the current `errno` and leaves it intact for the caller.
    @inline(__always)
    static func capture() {
        let code = errno
        defer { errno = code }
        guard isNotable(code) else { return }
        shared.record(code)
    }
}
