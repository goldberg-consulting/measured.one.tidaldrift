import Foundation

/// Single-allocation flat reassembly buffer for one fragmented UDP frame.
/// Eliminates per-fragment `[UInt16: Data]` dictionary allocations and the
/// final multi-megabyte concatenation copy: each incoming fragment writes
/// directly into `offset = fragmentIndex * stride` and flips one bit in a
/// compact `[UInt64]` bitset.
struct FragmentReassemblySlab {
    let totalFragments: UInt16
    let droppable: Bool

    private var slab: Data
    private var stride: Int
    private var finalFragmentLength: Int?
    /// Temporary hold only when the final short fragment arrives out of order
    /// before any full-sized fragment (or P parity) has established `stride`.
    private var pendingFinalFragment: Data?
    private var receivedMask: [UInt64]
    private(set) var receivedCount: Int = 0
    private(set) var storedBytes: Int = 0

    var isComplete: Bool {
        receivedCount == Int(totalFragments)
    }

    var knownStride: Int? {
        stride > 0 ? stride : nil
    }

    init(totalFragments: UInt16, droppable: Bool) {
        self.totalFragments = totalFragments
        self.droppable = droppable
        self.slab = Data()
        self.stride = 0
        let wordCount = (Int(totalFragments) + 63) / 64
        self.receivedMask = [UInt64](repeating: 0, count: max(1, wordCount))
    }

    func hasFragment(_ index: UInt16) -> Bool {
        let i = Int(index)
        guard i >= 0, i < Int(totalFragments) else { return false }
        return (receivedMask[i >> 6] & (1 &<< (i & 63))) != 0
    }

    private mutating func markReceived(_ index: UInt16) {
        let i = Int(index)
        let word = i >> 6
        let bit: UInt64 = 1 &<< (i & 63)
        if (receivedMask[word] & bit) == 0 {
            receivedMask[word] |= bit
            receivedCount += 1
        }
    }

    /// Ensure the flat slab is allocated once `fragmentStride` is known.
    /// Returns the delta in tracked `storedBytes` (can be positive when slab
    /// allocates or promotes a pending final fragment).
    @discardableResult
    mutating func ensureStride(_ fragmentStride: Int) -> Int {
        guard stride == 0, fragmentStride > 0 else { return 0 }
        let before = storedBytes
        stride = fragmentStride
        let totalSize = Int(totalFragments) * fragmentStride
        slab = Data(count: totalSize)
        if let pending = pendingFinalFragment {
            let lastIndex = Int(totalFragments) - 1
            let copyLen = min(pending.count, fragmentStride)
            let destOffset = lastIndex * fragmentStride
            slab.withUnsafeMutableBytes { dst in
                pending.withUnsafeBytes { src in
                    guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                    dstBase.advanced(by: destOffset).copyMemory(from: srcBase, byteCount: copyLen)
                }
            }
            finalFragmentLength = copyLen
            pendingFinalFragment = nil
        }
        storedBytes = totalSize
        return storedBytes - before
    }

    /// Store one incoming data fragment. Returns `(accepted, byteDelta)`.
    /// Rejects conflicting duplicates or out-of-range indices.
    mutating func insertData(index: UInt16, payload: Data.SubSequence) -> (accepted: Bool, byteDelta: Int) {
        payload.withUnsafeBytes { insertData(index: index, bytes: $0) }
    }

    /// Store one incoming data fragment directly from a raw receive buffer
    /// (e.g. BSD `recvmsg_x` slab) without allocating an intermediate `Data`.
    mutating func insertData(index: UInt16, bytes payload: UnsafeRawBufferPointer) -> (accepted: Bool, byteDelta: Int) {
        guard index < totalFragments, !payload.isEmpty else { return (false, 0) }
        let lastIndex = totalFragments - 1
        let isLast = index == lastIndex
        let beforeBytes = storedBytes

        if hasFragment(index) {
            let matches = equalsExisting(index: index, bytes: payload)
            return (matches, 0)
        }

        if stride == 0 {
            if isLast && totalFragments > 1 {
                pendingFinalFragment = Data(payload)
                finalFragmentLength = payload.count
                markReceived(index)
                storedBytes += payload.count
                return (true, storedBytes - beforeBytes)
            }
            ensureStride(payload.count)
        }

        guard payload.count <= stride, isLast || payload.count == stride else {
            return (false, 0)
        }

        let offset = Int(index) * stride
        slab.withUnsafeMutableBytes { dst in
            guard let dstBase = dst.baseAddress, let srcBase = payload.baseAddress else { return }
            dstBase.advanced(by: offset).copyMemory(from: srcBase, byteCount: payload.count)
        }
        if isLast { finalFragmentLength = payload.count }
        markReceived(index)
        return (true, storedBytes - beforeBytes)
    }

    /// Store one FEC-recovered fragment directly into the flat slab.
    mutating func insertRecovered(index: UInt16, bytes: [UInt8], length: Int) -> Int {
        guard index < totalFragments, length > 0, length <= bytes.count, !hasFragment(index) else { return 0 }
        let beforeBytes = storedBytes
        if stride == 0 {
            ensureStride(bytes.count)
        }
        guard length <= stride else { return 0 }
        let offset = Int(index) * stride
        slab.withUnsafeMutableBytes { dst in
            bytes.withUnsafeBytes { src in
                guard let dstBase = dst.baseAddress, let srcBase = src.baseAddress else { return }
                dstBase.advanced(by: offset).copyMemory(from: srcBase, byteCount: length)
            }
        }
        if index == totalFragments - 1 { finalFragmentLength = length }
        markReceived(index)
        return storedBytes - beforeBytes
    }

    /// Length of a received fragment (nil if not yet present).
    func fragmentLength(_ index: UInt16) -> Int? {
        guard hasFragment(index) else { return nil }
        if index == totalFragments - 1 {
            return finalFragmentLength ?? (stride > 0 ? stride : nil)
        }
        return stride > 0 ? stride : nil
    }

    /// Read a received fragment's bytes without allocating a `Data` copy.
    func withFragmentBytes<R>(_ index: UInt16, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R? {
        guard hasFragment(index) else { return nil }
        if stride == 0 {
            guard index == totalFragments - 1, let pending = pendingFinalFragment else { return nil }
            return pending.withUnsafeBytes { raw in
                body(raw.bindMemory(to: UInt8.self))
            }
        }
        let length = (index == totalFragments - 1) ? (finalFragmentLength ?? stride) : stride
        let offset = Int(index) * stride
        guard offset + length <= slab.count else { return nil }
        return slab.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return body(UnsafeBufferPointer(start: nil, count: 0))
            }
            return body(UnsafeBufferPointer(start: base.advanced(by: offset), count: length))
        }
    }

    /// Finalize and hand out the contiguous frame buffer with zero concatenation copy.
    mutating func takeCompletedData() -> Data {
        guard isComplete else { return Data() }
        if stride == 0, let pending = pendingFinalFragment {
            pendingFinalFragment = nil
            storedBytes = 0
            return pending
        }
        let exactCount = (Int(totalFragments) - 1) * stride + (finalFragmentLength ?? stride)
        if exactCount < slab.count {
            slab.count = exactCount
        }
        var output = Data()
        swap(&output, &slab)
        storedBytes = 0
        return output
    }

    private func equalsExisting(index: UInt16, bytes payload: UnsafeRawBufferPointer) -> Bool {
        withFragmentBytes(index) { existing in
            guard existing.count == payload.count else { return false }
            guard let a = existing.baseAddress, let b = payload.baseAddress else { return existing.isEmpty }
            return memcmp(a, b, existing.count) == 0
        } ?? false
    }
}
