#if os(macOS)
import Foundation
import Darwin
import Network

/// C-ABI-exact storage for an array of Darwin `struct msghdr_x` values.
/// In XNU `bsd/sys/socket_private.h`, `struct msghdr_x` is `struct msghdr`
/// followed directly by `size_t msg_datalen` (48 + 8 = 56 bytes on 64-bit).
final class RawMsgHdrXBuffer {
    static let hdrStride = MemoryLayout<Darwin.msghdr>.stride
    static let slotStride = hdrStride + MemoryLayout<Int>.stride

    let capacity: Int
    let base: UnsafeMutableRawPointer

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.base = UnsafeMutableRawPointer.allocate(
            byteCount: self.capacity * Self.slotStride,
            alignment: MemoryLayout<Int>.alignment
        )
        memset(base, 0, self.capacity * Self.slotStride)
    }

    deinit {
        base.deallocate()
    }

    func zero(count: Int) {
        memset(base, 0, min(count, capacity) * Self.slotStride)
    }

    func setHeader(at index: Int, _ header: Darwin.msghdr) {
        base.storeBytes(of: header, toByteOffset: index * Self.slotStride, as: Darwin.msghdr.self)
    }

    func header(at index: Int) -> Darwin.msghdr {
        base.load(fromByteOffset: index * Self.slotStride, as: Darwin.msghdr.self)
    }

    func dataLength(at index: Int) -> Int {
        base.load(fromByteOffset: index * Self.slotStride + Self.hdrStride, as: Int.self)
    }
}

/// Dynamic resolution for Darwin's batched `sendmsg_x` / `recvmsg_x` syscalls
/// exported by `libsystem_kernel.dylib`, with transparent fallback to single-
/// message `sendmsg` / `recvmsg` loops if symbols are unavailable.
enum DarwinBatchUDP {
    typealias SendMsgXFn = @convention(c) (Int32, UnsafeRawPointer, UInt32, Int32) -> Int
    typealias RecvMsgXFn = @convention(c) (Int32, UnsafeMutableRawPointer, UInt32, Int32) -> Int

    private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)

    static let sendMsgX: SendMsgXFn? = {
        guard let sym = dlsym(rtldDefault, "sendmsg_x") else { return nil }
        return unsafeBitCast(sym, to: SendMsgXFn.self)
    }()

    static let recvMsgX: RecvMsgXFn? = {
        guard let sym = dlsym(rtldDefault, "recvmsg_x") else { return nil }
        return unsafeBitCast(sym, to: RecvMsgXFn.self)
    }()

    static var supportsBatchedSyscalls: Bool {
        sendMsgX != nil && recvMsgX != nil
    }

    static func sendBatch(fd: Int32, headers: RawMsgHdrXBuffer, count: Int) -> Int {
        guard count > 0 else { return 0 }
        if let fn = sendMsgX {
            while true {
                let sent = fn(fd, headers.base, UInt32(count), MSG_DONTWAIT)
                if sent < 0 {
                    if errno == EINTR { continue }
                    NetworkCheckUDPErrors.capture()
                }
                return max(0, sent)
            }
        }
        var sent = 0
        for index in 0..<count {
            var hdr = headers.header(at: index)
            let bytes = Darwin.sendmsg(fd, &hdr, MSG_DONTWAIT)
            guard bytes >= 0 else {
                NetworkCheckUDPErrors.capture()
                break
            }
            sent += 1
        }
        return sent
    }

    static func recvBatch(fd: Int32, headers: RawMsgHdrXBuffer, count: Int) -> Int {
        guard count > 0 else { return 0 }
        if let fn = recvMsgX {
            while true {
                let received = fn(fd, headers.base, UInt32(count), MSG_DONTWAIT)
                if received < 0, errno == EINTR { continue }
                return received
            }
        }
        var received = 0
        for index in 0..<count {
            var hdr = headers.header(at: index)
            let bytes = Darwin.recvmsg(fd, &hdr, MSG_DONTWAIT)
            if bytes < 0 {
                return received > 0 ? received : -1
            }
            headers.setHeader(at: index, hdr)
            headers.base.storeBytes(
                of: bytes,
                toByteOffset: index * RawMsgHdrXBuffer.slotStride + RawMsgHdrXBuffer.hdrStride,
                as: Int.self
            )
            received += 1
        }
        return received
    }
}

// MARK: - Socket Setup, Buffer Step-Down & IPv4 Address Utilities

extension BSDUDPSocket {
    struct SocketConfig {
        let sndBuf: Int
        let rcvBuf: Int
        let serviceApplied: Bool
        let boundIf: UInt32
    }

    static func openSocket(
        sourceIPv4: String,
        localPort: UInt16,
        peer: sockaddr_in?,
        targetBufferBytes: Int
    ) throws -> BSDUDPSocket {
        guard sourceIPv4 != "0.0.0.0",
              var bindAddr = makeIPv4SockAddr(host: sourceIPv4, port: localPort) else {
            throw POSIXError(.EINVAL)
        }
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            NetworkCheckUDPErrors.capture()
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var keepOpen = false
        defer { if !keepOpen { Darwin.close(fd) } }

        let config = configureSocketOptions(fd: fd, sourceIPv4: sourceIPv4, targetBufferBytes: targetBufferBytes)

        let bindResult = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            NetworkCheckUDPErrors.capture()
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE)
        }

        if var peerAddr = peer {
            let connectResult = withUnsafePointer(to: &peerAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connectResult == 0 else {
                NetworkCheckUDPErrors.capture()
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENETUNREACH)
            }
        }

        let actualPort = boundPort(of: fd)
        keepOpen = true
        return BSDUDPSocket(
            fd: fd,
            localSourceAddress: sourceIPv4,
            localPort: actualPort,
            config: config,
            connectedPeer: peer
        )
    }

    static func configureSocketOptions(
        fd: Int32,
        sourceIPv4: String,
        targetBufferBytes: Int
    ) -> SocketConfig {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var one: Int32 = 1
        let intSize = socklen_t(MemoryLayout<Int32>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, intSize)
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, intSize)
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, intSize)

        var serviceType = netServiceTypeVI
        let serviceApplied = setsockopt(fd, SOL_SOCKET, soNetServiceTypeOption, &serviceType, intSize) == 0

        let maxSockBuf = kernMaxSockBuf()
        let sndBuf = configureSocketBuffer(fd: fd, option: SO_SNDBUF, targetBytes: targetBufferBytes, maxSockBuf: maxSockBuf)
        let rcvBuf = configureSocketBuffer(fd: fd, option: SO_RCVBUF, targetBytes: targetBufferBytes, maxSockBuf: maxSockBuf)

        let ifIndex = interfaceIndex(forLocalIPv4: sourceIPv4)
        var boundIf: UInt32 = 0
        if ifIndex > 0 {
            var opt = ifIndex
            if setsockopt(fd, IPPROTO_IP, ipBoundIFOption, &opt, socklen_t(MemoryLayout<UInt32>.size)) == 0 {
                boundIf = ifIndex
            }
        }
        return SocketConfig(sndBuf: sndBuf, rcvBuf: rcvBuf, serviceApplied: serviceApplied, boundIf: boundIf)
    }

    static func boundPort(of fd: Int32) -> UInt16 {
        var assigned = sockaddr_in()
        var assignedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &assignedLen)
            }
        }
        return UInt16(bigEndian: assigned.sin_port)
    }

    static func kernMaxSockBuf() -> Int? {
        var length = 0
        guard sysctlbyname("kern.ipc.maxsockbuf", nil, &length, nil, 0) == 0, length > 0 else { return nil }
        if length == MemoryLayout<UInt32>.size {
            var value: UInt32 = 0
            guard sysctlbyname("kern.ipc.maxsockbuf", &value, &length, nil, 0) == 0 else { return nil }
            return Int(value)
        }
        if length == MemoryLayout<UInt64>.size {
            var value: UInt64 = 0
            guard sysctlbyname("kern.ipc.maxsockbuf", &value, &length, nil, 0) == 0 else { return nil }
            return Int(min(value, UInt64(Int.max)))
        }
        return nil
    }

    /// Descending socket-buffer candidates from `targetBytes` down to 256 KB,
    /// inserting XNU-friendly fractions of `kern.ipc.maxsockbuf` (~7/8 and 3/4)
    /// so default macOS limits (~8 MB maxsockbuf -> ~7 MB usable) land close to
    /// the kernel ceiling without stepping all the way down to 4 MB.
    static func bufferCandidates(targetBytes: Int, maxSockBuf: Int?) -> [Int] {
        let clampedTarget = max(65_536, targetBytes)
        var values: [Int] = [
            clampedTarget,
            16 * 1024 * 1024,
            12 * 1024 * 1024,
            8 * 1024 * 1024,
            4 * 1024 * 1024,
            2 * 1024 * 1024,
            1 * 1024 * 1024,
            512 * 1024,
            256 * 1024
        ]
        if let maxSockBuf, maxSockBuf > 65_536 {
            let sevenEighths = ((maxSockBuf * 7) / 8) & ~4095
            let threeQuarters = ((maxSockBuf * 3) / 4) & ~4095
            if sevenEighths >= 65_536 { values.append(sevenEighths) }
            if threeQuarters >= 65_536 { values.append(threeQuarters) }
        }
        let filtered = Set(values.filter { $0 <= clampedTarget && $0 >= 65_536 })
        return filtered.sorted(by: >)
    }

    static func configureSocketBuffer(fd: Int32, option: Int32, targetBytes: Int, maxSockBuf: Int?) -> Int {
        let intSize = socklen_t(MemoryLayout<Int32>.size)
        for candidate in bufferCandidates(targetBytes: targetBytes, maxSockBuf: maxSockBuf) {
            var requested = Int32(clamping: candidate)
            if setsockopt(fd, SOL_SOCKET, option, &requested, intSize) == 0 {
                break
            }
        }
        var actual: Int32 = 0
        var actualLen = intSize
        guard getsockopt(fd, SOL_SOCKET, option, &actual, &actualLen) == 0 else { return 0 }
        return Int(actual)
    }

    static func interfaceIndex(forLocalIPv4 address: String) -> UInt32 {
        var target = in_addr()
        guard inet_pton(AF_INET, address, &target) == 1 else { return 0 }
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return 0 }
        defer { freeifaddrs(first) }
        var cursor = first
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            guard let addr = item.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  (item.ifa_flags & UInt32(IFF_UP)) != 0 else { continue }
            let ifaceAddr = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            if ifaceAddr.s_addr == target.s_addr {
                return if_nametoindex(item.ifa_name)
            }
        }
        return 0
    }

    static func makeIPv4SockAddr(host: String, port: UInt16) -> sockaddr_in? {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return nil }
        return addr
    }

    static func makeIPv4SockAddr(from endpoint: NWEndpoint) -> sockaddr_in? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        let hostString: String
        switch host {
        case .ipv4(let ipv4):
            hostString = String(describing: ipv4).split(separator: "%").first.map(String.init) ?? ""
        case .name(let name, _):
            hostString = name
        default:
            return nil
        }
        return makeIPv4SockAddr(host: hostString, port: port.rawValue)
    }

    static func endpoint(from addr: sockaddr_in) -> (endpoint: NWEndpoint, host: String, port: UInt16)? {
        guard addr.sin_family == sa_family_t(AF_INET) else { return nil }
        var rawAddr = addr.sin_addr.s_addr
        let bytes = withUnsafeBytes(of: &rawAddr) { Array($0) }
        guard bytes.count == 4, let ipv4 = IPv4Address(Data(bytes)) else { return nil }
        let portNumber = UInt16(bigEndian: addr.sin_port)
        guard let nwPort = NWEndpoint.Port(rawValue: portNumber) else { return nil }
        let hostString = "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
        return (.hostPort(host: .ipv4(ipv4), port: nwPort), hostString, portNumber)
    }
}
#endif
