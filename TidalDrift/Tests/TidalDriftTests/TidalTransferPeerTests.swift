import XCTest
import Network
import Combine
@testable import TidalDrift

final class TidalTransferPeerTests: XCTestCase {
    private typealias Handler = @Sendable (TidalTransferChannel) async -> Void

    /// Paired in-memory links exercise the real protocol and disk staging even
    /// if the test process cannot bind a socket. A read must consume exactly one
    /// complete write, so the test also verifies record sizes and boundaries.
    private struct MemoryLink: TidalTransferLink {
        let input: AsyncStream<Data>
        let output: AsyncStream<Data>.Continuation

        func connect() async throws {}
        func cancel() { output.finish() }
        func write(_ data: Data) async throws {
            if case .terminated = output.yield(data) { throw CancellationError() }
        }
        func read(_ count: Int, seconds: Int) async throws -> Data {
            try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    for await next in input {
                        guard next.count == count else { throw TidalTransferChannel.Failure("Mismatched record length.") }
                        return next
                    }
                    throw CancellationError()
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(min(seconds, 4)))
                    throw TidalTransferChannel.Failure("Test link timed out.")
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw CancellationError() }
                return result
            }
        }
    }

    private func memoryClient(_ handler: @escaping Handler) -> TidalTransferChannel {
        let (requests, send) = AsyncStream<Data>.makeStream()
        let (responses, reply) = AsyncStream<Data>.makeStream()
        let server = TidalTransferChannel(link: MemoryLink(input: requests, output: reply))
        Task {
            do {
                guard try await server.read(4) == TidalTransferChannel.magic else { server.cancel(); return }
                await handler(server)
            } catch { server.cancel() }
        }
        return TidalTransferChannel(link: MemoryLink(input: responses, output: send))
    }

    /// Same four-byte dispatch as the app's TidalDrop listener, bound only
    /// to loopback so tests cannot offer a real user's Mac any files.
    private func listener(_ handler: @escaping Handler) async throws -> (NWListener, NWEndpoint.Port) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0, errno == EPERM || errno == EACCES { throw XCTSkip("TCP sockets unavailable in this sandbox.") }
        if fd >= 0 {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            let reason = errno
            Darwin.close(fd)
            if result < 0, reason == EPERM || reason == EACCES { throw XCTSkip("Loopback binding unavailable in this sandbox.") }
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "tidaltransfer.test.listener")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            let stream = TidalTransferChannel(connection)
            Task {
                do {
                    guard try await stream.read(4) == TidalTransferChannel.magic else { stream.cancel(); return }
                    await handler(stream)
                } catch { stream.cancel() }
            }
        }
        listener.start(queue: queue)
        for _ in 0..<200 {
            if case .ready = listener.state, let port = listener.port, port.rawValue > 0 { return (listener, port) }
            try await Task.sleep(for: .milliseconds(10))
        }
        listener.cancel()
        throw TidalTransferChannel.Failure("Test listener did not start.")
    }

    private func client(_ port: NWEndpoint.Port) async throws -> TidalTransferChannel {
        let stream = TidalTransferChannel(NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        try await stream.connect()
        return stream
    }

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testLegacyHeaderAndNewMagicAreUnambiguous() {
        XCTAssertEqual(TidalTransferChannel.length(0x01020304), Data([1, 2, 3, 4]))
        XCTAssertGreaterThan(TidalTransferChannel.magic.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }, 1_048_576)
    }

    func testUsesOnlyTheAddressShownForTheSelectedPeer() throws {
        var peer = DiscoveredDevice(name: "Peer", hostname: "peer.local", ipAddress: "192.168.1.10")
        peer.lastConnectedAddress = "192.168.1.99"
        XCTAssertEqual(try TidalTransferService.selectedAddress(for: peer), "192.168.1.10")
        peer.ipAddress = "1.1.1.1"
        XCTAssertThrowsError(try TidalTransferService.selectedAddress(for: peer))
    }

    @MainActor
    func testReceivingRequiresToggleAndConsentAndAcknowledgesSavedBytes() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample")
        let bytes = Data(repeating: 0xD3, count: TidalTransferBatch.chunkBytes + 17)
        try bytes.write(to: file)
        let plan = try TidalTransferBatch.plan([file])
        let destination = root.appendingPathComponent("incoming")
        let inbox = TidalTransferInbox { destination }
        let receive: Handler = { channel in await inbox.accept(channel, peer: "127.0.0.1") }
        let disabled = memoryClient(receive)
        try await disabled.write(TidalTransferChannel.magic)
        let disabledReply = try await disabled.read(1)
        XCTAssertEqual(disabledReply.first, TidalTransferChannel.Reply.unavailable.rawValue)
        disabled.cancel()
        inbox.enabled = true
        for accept in [false, true] {
            let observer = inbox.$offer.compactMap { $0 }.sink { offer in
                XCTAssertEqual(offer.bytes, plan.total)
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
                Task { @MainActor in inbox.respond(accept: accept) }
            }
            let stream = memoryClient(receive)
            do {
                try await stream.send(plan: plan, verify: { _ in true }) { _, _ in }
                XCTAssertTrue(accept)
            } catch {
                guard !accept else { XCTFail("Sender failed: \(error), inbox: \(inbox.status ?? "unset")"); return }
                XCTAssertTrue(error.localizedDescription.contains("accept"), "\(error)")
            }
            stream.cancel()
            observer.cancel()
            // Allow the receive task's defer to relinquish its slot.
            for _ in 0..<100 where inbox.status == nil { try await Task.sleep(for: .milliseconds(5)) }
        }
        let copies = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
        XCTAssertEqual(copies.count, 1)
        let saved = try XCTUnwrap(copies.first).appendingPathComponent("sample")
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
    }

    func testSenderRefusesCodeEvenAfterRemoteApproval() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("private")
        try Data([42]).write(to: file)
        let plan = try TidalTransferBatch.plan([file])
        let declined = expectation(description: "Sender declined before sending a manifest")
        let (approval, sent) = AsyncStream<Void>.makeStream()
        defer { sent.finish() }
        let stream = memoryClient { channel in
            defer { sent.finish(); channel.cancel(); declined.fulfill() }
            do {
                let peer = try await channel.receiverStream()
                _ = try await peer.read(12, as: .summary)
                try await peer.reply(.accepted, as: .approval)
                sent.yield()
                try await peer.expect(.declined, as: .approval)
            } catch { XCTFail("Sender did not decline: \(error)") }
        }
        defer { stream.cancel() }
        do {
            try await stream.send(plan: plan, verify: { _ in
                for await _ in approval { break }
                return false
            }) { _, _ in }
            XCTFail("A sender must explicitly verify the peer")
        } catch { XCTAssertTrue(error.localizedDescription.contains("wasn’t confirmed"), "\(error)") }
        await fulfillment(of: [declined], timeout: 3)
    }

    func testSummaryMustMatchManifestBeforeStaging() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("received")
        let file = root.appendingPathComponent("private")
        try Data([42]).write(to: file)
        let plan = try TidalTransferBatch.plan([file])
        let stream = memoryClient { channel in
            defer { channel.cancel() }
            do {
                _ = try await channel.receive(authorize: { _, _, _ in destination }, progress: { _, _ in })
                XCTFail("Accepted a larger manifest than advertised")
            } catch { XCTAssertTrue(error.localizedDescription.contains("didn’t match"), "\(error)") }
        }
        defer { stream.cancel() }
        let peer = try await stream.senderStream()
        try await peer.write(TidalTransferChannel.summary(count: 1, total: 0), as: .summary)
        try await peer.reply(.accepted, as: .approval)
        try await peer.expect(.accepted, as: .approval)
        try await peer.write(TidalTransferChannel.length(plan.manifest.count), as: .length)
        try await peer.write(plan.manifest, as: .manifest)
        try await peer.expect(.failed, as: .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testBadTrailerCleansStagingWithoutPublishing() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("inbox")
        let file = root.appendingPathComponent("file")
        try Data([1, 2, 3]).write(to: file)
        let plan = try TidalTransferBatch.plan([file])
        let cleanup = expectation(description: "Receiver cleaned its staging directory")
        let stream = memoryClient { channel in
            defer { cleanup.fulfill() }
            do { _ = try await channel.receive(authorize: { _, _, _ in destination }, progress: { _, _ in }); XCTFail("Bad digest accepted") }
            catch { XCTAssertTrue(error.localizedDescription.contains("integrity check"), "\(error)") }
            channel.cancel()
        }
        defer { stream.cancel() }
        let secure = try await stream.senderStream()
        try await secure.write(TidalTransferChannel.summary(count: plan.count, total: plan.total), as: .summary)
        try await secure.reply(.accepted, as: .approval)
        try await secure.expect(.accepted, as: .approval)
        try await secure.write(TidalTransferChannel.length(plan.manifest.count), as: .length)
        try await secure.write(plan.manifest, as: .manifest)
        try await secure.expect(.ready, as: .ready)
        try await secure.write(Data([1, 2, 3]), as: .content)
        try await secure.write(Data(repeating: 0, count: 36), as: .commit)
        try await secure.expect(.failed, as: .receipt)
        await fulfillment(of: [cleanup], timeout: 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    func testCancelAfterCommitMarkerKeepsReceiptUnconfirmed() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("small")
        try Data([42]).write(to: file)
        let plan = try TidalTransferBatch.plan([file])
        let committed = expectation(description: "Receiver has the complete commit marker")
        let (gate, finish) = AsyncStream<Void>.makeStream()
        let channel = memoryClient { channel in
            defer { channel.cancel() }
            do {
                let secure = try await channel.receiverStream()
                _ = try await secure.read(12, as: .summary)
                try await secure.reply(.accepted, as: .approval)
                try await secure.expect(.accepted, as: .approval)
                let size = try await secure.read(4, as: .length).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
                _ = try await secure.read(size, as: .manifest)
                try await secure.reply(.ready, as: .ready)
                _ = try await secure.read(1, as: .content)
                _ = try await secure.read(36, as: .commit)
                committed.fulfill()
                for await _ in gate {}
            } catch { XCTFail("Test peer stopped too early: \(error)") }
        }
        defer { channel.cancel(); finish.finish() }
        let task = Task { try await channel.send(plan: plan, verify: { _ in true }) { _, _ in } }
        await fulfillment(of: [committed], timeout: 5)
        task.cancel()
        do { try await task.value; XCTFail("Expected an unconfirmed receipt") }
        catch { XCTAssertTrue(error is TidalTransferChannel.Unconfirmed, "\(error)") }
    }

    func testEncryptedTCPLoopback() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample")
        let bytes = Data(repeating: 0xA5, count: TidalTransferBatch.chunkBytes + 17)
        try bytes.write(to: file)
        let plan = try TidalTransferBatch.plan([file])
        let destination = root.appendingPathComponent("received")
        let (server, port) = try await listener { channel in
            defer { channel.cancel() }
            do { _ = try await channel.receive(authorize: { _, _, _ in destination }, progress: { _, _ in }) }
            catch { XCTFail("Loopback transfer failed: \(error)") }
        }
        defer { server.cancel() }
        let channel = try await client(port)
        defer { channel.cancel() }
        try await channel.send(plan: plan, verify: { _ in true }) { _, _ in }
        let batches = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
        let received = try XCTUnwrap(batches.first).appendingPathComponent("sample")
        XCTAssertEqual(try Data(contentsOf: received), bytes)
    }

    /// Controlled comparison of one accepted batch versus repeated single-file
    /// transfers through the same copy/commit protocol. Not a Finder/SMB benchmark.
    func testManyFileLoopbackBenchmark() async throws {
        guard ProcessInfo.processInfo.environment["TIDAL_TRANSFER_BENCH"] == "1" else {
            throw XCTSkip("Set TIDAL_TRANSFER_BENCH=1 to time the peer path.")
        }
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = (0..<300).map { root.appendingPathComponent("sample-\($0).bin") }
        let payload = Data(repeating: 0xAB, count: 4096)
        for file in files { try payload.write(to: file) }
        // Fresh output folders remove timestamp-name collision work from the timing.
        let destinations = (0..<302).map { root.appendingPathComponent("delivery-\($0)") }
        for url in destinations { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        actor Slots {
            var next = 0
            func take() -> Int { defer { next += 1 }; return next }
        }
        let slots = Slots()
        let (server, port) = try await listener { channel in
            do { _ = try await channel.receive(authorize: { _, _, _ in destinations[await slots.take()] }, progress: { _, _ in }) }
            catch { XCTFail("\(error)") }
            channel.cancel()
        }
        defer { server.cancel() }
        for groups in [[files], files.map { [$0] }, [files]] {
            let start = ProcessInfo.processInfo.systemUptime
            for group in groups {
                let plan = try TidalTransferBatch.plan(group)
                let channel = try await client(port)
                defer { channel.cancel() }
                try await channel.send(plan: plan, verify: { _ in true }) { _, _ in }
            }
            print("TIDAL_TRANSFER_BENCH files=300 bytesPerFile=4096 connections=\(groups.count) seconds=\(ProcessInfo.processInfo.systemUptime-start)")
        }
        let batches = try destinations.flatMap { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
        XCTAssertEqual(batches.count, 302)
        var checked = 0
        for batch in batches {
            for file in try FileManager.default.contentsOfDirectory(at: batch, includingPropertiesForKeys: nil) {
                XCTAssertEqual(try Data(contentsOf: file), payload)
                checked += 1
            }
        }
        XCTAssertEqual(checked, 900)
    }
}
