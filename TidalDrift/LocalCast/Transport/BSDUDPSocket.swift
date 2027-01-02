#if os(macOS)
import Foundation
import Darwin
import Network

/// High-throughput Darwin BSD IPv4 UDP socket for the macOS LocalCast media
/// plane. Uses `sendmsg_x` / `recvmsg_x` (up to 64 datagrams/syscall), large
/// `SO_SNDBUF` / `SO_RCVBUF` with `kern.ipc.maxsockbuf` step-down, interactive
/// video QoS (`NET_SERVICE_TYPE_VI`), `IP_DONTFRAG` for deterministic Path-MTU
/// probing, and strict `IP_BOUND_IF` + exact source IPv4 binding.
final class BSDUDPSocket {
    struct ScatterFrame {
        let prefixByte: UInt8?
        let payload: Data
        let frameId: UInt32
        let payloadSize: Int
        let totalFragments: UInt16
    }

    private struct CachedPeer {
        let addr: UInt32
        let port: UInt16
        let endpoint: NWEndpoint
        let host: String
        let key: String
    }

    private struct ScatterPointers {
        let payload: UnsafeRawPointer
        let payloadLen: Int
        let prefix: UnsafeMutableRawPointer?
        let dest: UnsafeMutableRawPointer?
    }

    private final class FDStorage {
        private let lock = NSLock()
        private var fd: Int32
        private var completions: [() -> Void] = []

        init(_ fd: Int32) {
            self.fd = fd
        }

        var current: Int32 {
            lock.withLock { fd }
        }

        func addCompletion(_ completion: @escaping () -> Void) {
            lock.withLock { completions.append(completion) }
        }

        func closeAndDrain() {
            let (rawFD, pending): (Int32, [() -> Void]) = lock.withLock {
                let value = fd
                fd = -1
                let callbacks = completions
                completions.removeAll()
                return (value, callbacks)
            }
            if rawFD >= 0 { Darwin.close(rawFD) }
            for callback in pending { callback() }
        }

        deinit {
            if fd >= 0 {
                Darwin.close(fd)
            }
        }
    }

    static let ipBoundIFOption: Int32 = 25            // IP_BOUND_IF (<netinet/in.h>)
    static let ipDontFragOption: Int32 = 28           // IP_DONTFRAG (<netinet/in.h>)
    static let soNetServiceTypeOption: Int32 = 0x1116 // SO_NET_SERVICE_TYPE (<sys/socket.h>)
    static let netServiceTypeVI: Int32 = 3            // NET_SERVICE_TYPE_VI (<sys/socket.h>)

    static let defaultTargetBufferBytes = 16 * 1024 * 1024
    static let batchCapacity = 64
    static let maxReceiveDatagramBytes = 9216
    private static let maxBatchesPerWakeup = 32
    private static let fragmentHeaderBytes = 10

    let localSourceAddress: String
    let localPort: UInt16
    let boundInterfaceIndex: UInt32
    let sendBufferBytes: Int
    let receiveBufferBytes: Int
    let serviceTypeApplied: Bool
    let connectedPeer: sockaddr_in?

    private let fdStorage: FDStorage
    private let sendLock = NSLock()
    private var closed = false
    private var fdClosed = false
    private var cancelInFlight = false
    private var persistentDontFragment = false
    private var readSource: DispatchSourceRead?

    // Pre-allocated send scratch buffers guarded by `sendLock`.
    private let sendMsgHeaders: RawMsgHdrXBuffer
    private let sendIOVs: UnsafeMutablePointer<iovec>
    private let sendFragHeaders: UnsafeMutablePointer<UInt8>

    // Pre-allocated receive scratch buffers owned exclusively by `receiveQueue`.
    private let recvMsgHeaders: RawMsgHdrXBuffer
    private let recvIOVs: UnsafeMutablePointer<iovec>
    private let recvAddrs: UnsafeMutablePointer<sockaddr_in>
    private let recvSlab: UnsafeMutableRawPointer
    private var cachedPeer: CachedPeer?

    var isClosed: Bool {
        sendLock.withLock { closed }
    }

    var dontFragmentEnabled: Bool {
        sendLock.withLock {
            let rawFD = fdStorage.current
            guard !closed, rawFD >= 0 else { return false }
            var value: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(rawFD, IPPROTO_IP, Self.ipDontFragOption, &value, &length) == 0 else {
                return false
            }
            return value != 0
        }
    }

    init(
        fd: Int32,
        localSourceAddress: String,
        localPort: UInt16,
        config: SocketConfig,
        connectedPeer: sockaddr_in?
    ) {
        self.fdStorage = FDStorage(fd)
        self.localSourceAddress = localSourceAddress
        self.localPort = localPort
        self.boundInterfaceIndex = config.boundIf
        self.sendBufferBytes = config.sndBuf
        self.receiveBufferBytes = config.rcvBuf
        self.serviceTypeApplied = config.serviceApplied
        self.connectedPeer = connectedPeer

        self.sendMsgHeaders = RawMsgHdrXBuffer(capacity: Self.batchCapacity)
        self.sendIOVs = .allocate(capacity: Self.batchCapacity * 3)
        self.sendFragHeaders = .allocate(capacity: Self.batchCapacity * Self.fragmentHeaderBytes)

        self.recvMsgHeaders = RawMsgHdrXBuffer(capacity: Self.batchCapacity)
        self.recvIOVs = .allocate(capacity: Self.batchCapacity)
        self.recvAddrs = .allocate(capacity: Self.batchCapacity)
        self.recvSlab = UnsafeMutableRawPointer.allocate(
            byteCount: Self.batchCapacity * Self.maxReceiveDatagramBytes,
            alignment: MemoryLayout<UInt64>.alignment
        )
    }

    deinit {
        sendIOVs.deallocate()
        sendFragHeaders.deallocate()
        recvIOVs.deallocate()
        recvAddrs.deallocate()
        recvSlab.deallocate()
    }

    static func bind(
        sourceIPv4: String,
        port: UInt16,
        targetBufferBytes: Int = defaultTargetBufferBytes
    ) throws -> BSDUDPSocket {
        try openSocket(
            sourceIPv4: sourceIPv4,
            localPort: port,
            peer: nil,
            targetBufferBytes: targetBufferBytes
        )
    }

    static func connect(
        sourceIPv4: String,
        peerIPv4: String,
        peerPort: UInt16,
        targetBufferBytes: Int = defaultTargetBufferBytes
    ) throws -> BSDUDPSocket {
        guard let peerAddr = makeIPv4SockAddr(host: peerIPv4, port: peerPort) else {
            throw POSIXError(.EINVAL)
        }
        return try openSocket(
            sourceIPv4: sourceIPv4,
            localPort: 0,
            peer: peerAddr,
            targetBufferBytes: targetBufferBytes
        )
    }

    @discardableResult
    func setDontFragment(_ enabled: Bool) -> Bool {
        sendLock.withLock {
            let rawFD = fdStorage.current
            guard !closed, rawFD >= 0 else { return false }
            let ok = applyDontFragmentLocked(fd: rawFD, enabled: enabled)
            if ok { persistentDontFragment = enabled }
            return ok
        }
    }

    @discardableResult
    func sendSingle(_ datagram: Data, to destination: sockaddr_in? = nil, dontFragment: Bool = false) -> Bool {
        sendLock.withLock {
            let rawFD = fdStorage.current
            guard !closed, rawFD >= 0 else { return false }
            let toggledDF = dontFragment && !persistentDontFragment
            if toggledDF { _ = applyDontFragmentLocked(fd: rawFD, enabled: true) }
            defer {
                if toggledDF { _ = applyDontFragmentLocked(fd: rawFD, enabled: persistentDontFragment) }
            }
            return datagram.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return datagram.isEmpty }
                if var dest = destination {
                    let sent = withUnsafePointer(to: &dest) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            Darwin.sendto(rawFD, base, raw.count, MSG_DONTWAIT, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                    if sent < 0 { NetworkCheckUDPErrors.capture() }
                    return sent == raw.count
                }
                let sent = Darwin.send(rawFD, base, raw.count, MSG_DONTWAIT)
                if sent < 0 { NetworkCheckUDPErrors.capture() }
                return sent == raw.count
            }
        }
    }

    func sendBatch(_ datagrams: ArraySlice<Data>, to destination: sockaddr_in? = nil) -> Int {
        guard !datagrams.isEmpty else { return 0 }
        return sendLock.withLock {
            let rawFD = fdStorage.current
            guard !closed, rawFD >= 0 else { return 0 }
            var totalSent = 0
            var cursor = datagrams.startIndex
            while cursor < datagrams.endIndex {
                let chunkEnd = min(cursor + Self.batchCapacity, datagrams.endIndex)
                let sent = sendBatchChunkLocked(fd: rawFD, chunk: datagrams[cursor..<chunkEnd], destination: destination)
                totalSent += sent
                if sent < chunkEnd - cursor { break }
                cursor = chunkEnd
            }
            return totalSent
        }
    }

    /// Transmit a fragmented frame directly out of `frame.payload` via
    /// scatter-gather `sendmsg_x` without allocating per-fragment `Data`
    /// objects or copying payload bytes.
    func sendFragmentedScatter(_ frame: ScatterFrame, to destination: sockaddr_in? = nil) -> Int {
        let total = Int(frame.totalFragments)
        guard total > 0, frame.payloadSize > 0 else { return 0 }
        return sendLock.withLock {
            let rawFD = fdStorage.current
            guard !closed, rawFD >= 0 else { return 0 }
            var prefixStorage: UInt8 = frame.prefixByte ?? 0
            var destCopy = destination ?? sockaddr_in()
            let hasDest = destination != nil

            return frame.payload.withUnsafeBytes { payloadRaw in
                guard let payloadBase = payloadRaw.baseAddress else { return 0 }
                return withUnsafeMutableBytes(of: &prefixStorage) { prefixBuf in
                    withUnsafeMutableBytes(of: &destCopy) { destBuf in
                        let destPtr = hasDest ? destBuf.baseAddress : nil
                        var totalSent = 0
                        var fragIndex = 0
                        while fragIndex < total {
                            let chunkCount = min(Self.batchCapacity, total - fragIndex)
                            populateScatterChunkLocked(
                                frame: frame,
                                startIndex: fragIndex,
                                count: chunkCount,
                                pointers: ScatterPointers(
                                    payload: payloadBase,
                                    payloadLen: payloadRaw.count,
                                    prefix: prefixBuf.baseAddress,
                                    dest: destPtr
                                )
                            )
                            let sent = DarwinBatchUDP.sendBatch(fd: rawFD, headers: sendMsgHeaders, count: chunkCount)
                            totalSent += sent
                            if sent < chunkCount { break }
                            fragIndex += chunkCount
                        }
                        return totalSent
                    }
                }
            }
        }
    }

    func startReceiving(
        on queue: DispatchQueue,
        peerFilter: @escaping (String) -> Bool,
        onDatagram: @escaping (UnsafeRawBufferPointer, NWEndpoint, String) -> Void
    ) {
        let source: DispatchSourceRead? = sendLock.withLock {
            let rawFD = fdStorage.current
            guard !closed, !fdClosed, readSource == nil, rawFD >= 0 else { return nil }
            let created = DispatchSource.makeReadSource(fileDescriptor: rawFD, queue: queue)
            readSource = created
            return created
        }
        guard let source else { return }

        source.setEventHandler { [weak self] in
            self?.drainIncoming(peerFilter: peerFilter, onDatagram: onDatagram)
        }
        let storage = fdStorage
        source.setCancelHandler { [weak self] in
            self?.sendLock.withLock {
                self?.fdClosed = true
                self?.cancelInFlight = false
            }
            storage.closeAndDrain()
        }
        source.resume()
    }

    func close(completion: (() -> Void)? = nil) {
        enum Action {
            case invokeNow
            case cancel(DispatchSourceRead)
            case closeNow
            case waitForCancel
        }
        let action: Action = sendLock.withLock {
            closed = true
            if fdClosed { return .invokeNow }
            if let source = readSource {
                readSource = nil
                cancelInFlight = true
                if let completion { fdStorage.addCompletion(completion) }
                return .cancel(source)
            }
            if cancelInFlight {
                if let completion { fdStorage.addCompletion(completion) }
                return .waitForCancel
            }
            fdClosed = true
            if let completion { fdStorage.addCompletion(completion) }
            return .closeNow
        }
        switch action {
        case .invokeNow:
            completion?()
        case .cancel(let source):
            source.cancel()
        case .closeNow:
            fdStorage.closeAndDrain()
        case .waitForCancel:
            break
        }
    }
}

// MARK: - Private Send / Receive Helpers

private extension BSDUDPSocket {
    func applyDontFragmentLocked(fd: Int32, enabled: Bool) -> Bool {
        var value: Int32 = enabled ? 1 : 0
        return setsockopt(fd, IPPROTO_IP, Self.ipDontFragOption, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    func sendBatchChunkLocked(fd: Int32, chunk: ArraySlice<Data>, destination: sockaddr_in?) -> Int {
        let count = chunk.count
        guard count > 0, count <= Self.batchCapacity else { return 0 }
        sendMsgHeaders.zero(count: count)
        var destCopy = destination ?? sockaddr_in()
        let hasDest = destination != nil
        let destLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        func populateAndSend(offset: Int, destPtr: UnsafeMutableRawPointer?) -> Int {
            if offset == count {
                return DarwinBatchUDP.sendBatch(fd: fd, headers: sendMsgHeaders, count: count)
            }
            let datagram = chunk[chunk.startIndex + offset]
            return datagram.withUnsafeBytes { raw in
                sendIOVs[offset] = iovec(
                    iov_base: UnsafeMutableRawPointer(mutating: raw.baseAddress),
                    iov_len: raw.count
                )
                let hdr = Darwin.msghdr(
                    msg_name: destPtr,
                    msg_namelen: hasDest ? destLen : 0,
                    msg_iov: sendIOVs.advanced(by: offset),
                    msg_iovlen: 1,
                    msg_control: nil,
                    msg_controllen: 0,
                    msg_flags: 0
                )
                sendMsgHeaders.setHeader(at: offset, hdr)
                return populateAndSend(offset: offset + 1, destPtr: destPtr)
            }
        }

        if hasDest {
            return withUnsafeMutableBytes(of: &destCopy) { destBuf in
                populateAndSend(offset: 0, destPtr: destBuf.baseAddress)
            }
        }
        return populateAndSend(offset: 0, destPtr: nil)
    }

    private func populateScatterChunkLocked(
        frame: ScatterFrame,
        startIndex: Int,
        count: Int,
        pointers: ScatterPointers
    ) {
        sendMsgHeaders.zero(count: count)
        let prefixLen = frame.prefixByte == nil ? 0 : 1
        let virtualTotal = prefixLen + pointers.payloadLen
        let destLen = pointers.dest == nil ? 0 : socklen_t(MemoryLayout<sockaddr_in>.size)

        for slot in 0..<count {
            let fragIndex = startIndex + slot
            let virtualStart = fragIndex * frame.payloadSize
            let fragLen = min(frame.payloadSize, virtualTotal - virtualStart)
            let hdrPtr = sendFragHeaders.advanced(by: slot * Self.fragmentHeaderBytes)
            Self.writeFragmentHeader(
                into: hdrPtr,
                frameId: frame.frameId,
                fragmentIndex: UInt16(fragIndex),
                totalFragments: frame.totalFragments,
                payloadLength: UInt16(fragLen)
            )

            let iovBase = sendIOVs.advanced(by: slot * 3)
            iovBase[0] = iovec(iov_base: UnsafeMutableRawPointer(hdrPtr), iov_len: Self.fragmentHeaderBytes)
            let iovCount: Int32
            if prefixLen == 1, fragIndex == 0 {
                iovBase[1] = iovec(iov_base: pointers.prefix, iov_len: 1)
                if fragLen > 1 {
                    iovBase[2] = iovec(iov_base: UnsafeMutableRawPointer(mutating: pointers.payload), iov_len: fragLen - 1)
                    iovCount = 3
                } else {
                    iovCount = 2
                }
            } else {
                let payloadOffset = virtualStart - prefixLen
                iovBase[1] = iovec(
                    iov_base: UnsafeMutableRawPointer(mutating: pointers.payload.advanced(by: payloadOffset)),
                    iov_len: fragLen
                )
                iovCount = 2
            }

            let hdr = Darwin.msghdr(
                msg_name: pointers.dest,
                msg_namelen: destLen,
                msg_iov: iovBase,
                msg_iovlen: iovCount,
                msg_control: nil,
                msg_controllen: 0,
                msg_flags: 0
            )
            sendMsgHeaders.setHeader(at: slot, hdr)
        }
    }

    static func writeFragmentHeader(
        into ptr: UnsafeMutablePointer<UInt8>,
        frameId: UInt32,
        fragmentIndex: UInt16,
        totalFragments: UInt16,
        payloadLength: UInt16
    ) {
        ptr[0] = UInt8(truncatingIfNeeded: frameId >> 24)
        ptr[1] = UInt8(truncatingIfNeeded: frameId >> 16)
        ptr[2] = UInt8(truncatingIfNeeded: frameId >> 8)
        ptr[3] = UInt8(truncatingIfNeeded: frameId)
        ptr[4] = UInt8(truncatingIfNeeded: fragmentIndex >> 8)
        ptr[5] = UInt8(truncatingIfNeeded: fragmentIndex)
        ptr[6] = UInt8(truncatingIfNeeded: totalFragments >> 8)
        ptr[7] = UInt8(truncatingIfNeeded: totalFragments)
        ptr[8] = UInt8(truncatingIfNeeded: payloadLength >> 8)
        ptr[9] = UInt8(truncatingIfNeeded: payloadLength)
    }

    func drainIncoming(
        peerFilter: (String) -> Bool,
        onDatagram: (UnsafeRawBufferPointer, NWEndpoint, String) -> Void
    ) {
        let rawFD = fdStorage.current
        guard rawFD >= 0, !isClosed else { return }
        let addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        for _ in 0..<Self.maxBatchesPerWakeup {
            recvMsgHeaders.zero(count: Self.batchCapacity)
            for slot in 0..<Self.batchCapacity {
                let bufPtr = recvSlab.advanced(by: slot * Self.maxReceiveDatagramBytes)
                recvIOVs[slot] = iovec(iov_base: bufPtr, iov_len: Self.maxReceiveDatagramBytes)
                recvAddrs[slot] = sockaddr_in()
                let hdr = Darwin.msghdr(
                    msg_name: UnsafeMutableRawPointer(recvAddrs.advanced(by: slot)),
                    msg_namelen: addrLen,
                    msg_iov: recvIOVs.advanced(by: slot),
                    msg_iovlen: 1,
                    msg_control: nil,
                    msg_controllen: 0,
                    msg_flags: 0
                )
                recvMsgHeaders.setHeader(at: slot, hdr)
            }

            let count = DarwinBatchUDP.recvBatch(fd: rawFD, headers: recvMsgHeaders, count: Self.batchCapacity)
            if count <= 0 { break }

            for slot in 0..<count {
                let hdr = recvMsgHeaders.header(at: slot)
                let length = recvMsgHeaders.dataLength(at: slot)
                guard (hdr.msg_flags & MSG_TRUNC) == 0,
                      length > 0,
                      length <= Self.maxReceiveDatagramBytes else { continue }
                let peerAddr: sockaddr_in
                if hdr.msg_namelen >= addrLen {
                    peerAddr = recvAddrs[slot]
                } else if let connectedPeer {
                    peerAddr = connectedPeer
                } else {
                    continue
                }
                guard let peer = resolvePeer(peerAddr),
                      peerFilter(peer.host) else { continue }
                let bufPtr = recvSlab.advanced(by: slot * Self.maxReceiveDatagramBytes)
                let view = UnsafeRawBufferPointer(start: bufPtr, count: length)
                onDatagram(view, peer.endpoint, peer.key)
            }

            if count < Self.batchCapacity { break }
        }
    }

    private func resolvePeer(_ addr: sockaddr_in) -> CachedPeer? {
        if let cached = cachedPeer,
           cached.addr == addr.sin_addr.s_addr,
           cached.port == addr.sin_port {
            return cached
        }
        guard let parsed = Self.endpoint(from: addr) else { return nil }
        let entry = CachedPeer(
            addr: addr.sin_addr.s_addr,
            port: addr.sin_port,
            endpoint: parsed.endpoint,
            host: parsed.host,
            key: "\(parsed.host):\(parsed.port)"
        )
        cachedPeer = entry
        return entry
    }
}
#endif
