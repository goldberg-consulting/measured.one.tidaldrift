import XCTest
import CryptoKit
@testable import TidalDrift

final class TidalTransferSecurityTests: XCTestCase {
    private func pair() throws -> (TidalTransferHandshake.Keys, TidalTransferHandshake.Keys) {
        let sender = TidalTransferHandshake()
        let receiver = TidalTransferHandshake()
        return try (sender.asSender(receiver: receiver.publicKey),
                    receiver.asReceiver(sender: sender.publicKey, commitment: sender.commitment))
    }

    func testCodesMatchAndDirectionalKeysAreFresh() throws {
        let (sender, receiver) = try pair()
        XCTAssertEqual(sender.code, receiver.code)
        XCTAssertNotNil(sender.code.range(of: #"^[0-9]{4} [0-9]{4}$"#, options: .regularExpression))
        XCTAssertEqual(sender.outbound, receiver.inbound)
        XCTAssertEqual(sender.inbound, receiver.outbound)
        XCTAssertNotEqual(sender.inbound, sender.outbound)
        XCTAssertNotEqual(sender.outbound, try pair().0.outbound)
        XCTAssertNotEqual(TidalTransferChannel.magic, Data("TTB1".utf8))
    }

    func testReplacedKeyCannotOpenCommitment() throws {
        let sender = TidalTransferHandshake()
        let receiver = TidalTransferHandshake()
        XCTAssertThrowsError(try receiver.asReceiver(sender: TidalTransferHandshake().publicKey, commitment: sender.commitment))
        XCTAssertThrowsError(try sender.asSender(receiver: Data(repeating: 0, count: 32)))
        XCTAssertThrowsError(try sender.asSender(receiver: Data(repeating: 1, count: 31)))
    }

    func testRecordsProtectMetadataContentsAndReceipts() throws {
        let (sender, receiver) = try pair()
        var tx = TidalTransferCipher(key: sender.outbound)
        var rx = TidalTransferCipher(key: receiver.inbound)
        let manifest = Data("quarterly-report.pdf".utf8)
        let sealed = try tx.seal(manifest, as: .manifest)
        XCTAssertNil(sealed.range(of: manifest))
        XCTAssertEqual(try rx.open(sealed, as: .manifest), manifest)
        let file = Data(repeating: 123, count: TidalTransferBatch.chunkBytes)
        let chunk = try tx.seal(file, as: .content)
        XCTAssertEqual(try rx.open(chunk, as: .content), file)
        XCTAssertThrowsError(try rx.open(chunk, as: .content), "Replaying a chunk must fail")
        let saved = Data([TidalTransferChannel.Reply.saved.rawValue])
        var receiptSender = TidalTransferCipher(key: receiver.outbound)
        var receiptReader = TidalTransferCipher(key: sender.inbound)
        let receipt = try receiptSender.seal(saved, as: .receipt)
        XCTAssertEqual(try receiptReader.open(receipt, as: .receipt), saved)
        XCTAssertThrowsError(try receiptReader.open(saved, as: .receipt))
    }

    func testTamperedReorderedReflectedAndCrossSessionRecordsFail() throws {
        let (sender, receiver) = try pair()
        var tx = TidalTransferCipher(key: sender.outbound)
        let first = try tx.seal(Data([1]), as: .approval)
        let second = try tx.seal(Data([1]), as: .approval)
        XCTAssertNotEqual(first, second)
        var bad = first
        bad[bad.startIndex] ^= 1
        for invalid in [bad, second, Data(first.dropLast()), Data(first.prefix(2))] {
            var rx = TidalTransferCipher(key: receiver.inbound)
            XCTAssertThrowsError(try rx.open(invalid, as: .approval))
        }
        var wrongStep = TidalTransferCipher(key: receiver.inbound)
        XCTAssertThrowsError(try wrongStep.open(first, as: .receipt))
        var reflected = TidalTransferCipher(key: sender.inbound)
        XCTAssertThrowsError(try reflected.open(first, as: .approval))
        var stale = TidalTransferCipher(key: try pair().1.inbound)
        XCTAssertThrowsError(try stale.open(first, as: .approval))
    }

    @MainActor
    func testStaleDecisionsAndCancellationCannotApproveAnotherBatch() async throws {
        let gate = TidalTransferVerification()
        let first = Task { await gate.compare(address: "127.0.0.1", code: "1234 5678") }
        for _ in 0..<100 where gate.request == nil { await Task.yield() }
        let id = try XCTUnwrap(gate.request?.id)
        first.cancel()
        let result = await first.value
        XCTAssertFalse(result)
        XCTAssertNil(gate.request)
        let second = Task { await gate.compare(address: "127.0.0.1", code: "8765 4321") }
        for _ in 0..<100 where gate.request == nil { await Task.yield() }
        let active = try XCTUnwrap(gate.request?.id)
        gate.respond(id: id, matches: true)
        XCTAssertEqual(gate.request?.id, active)
        gate.respond(id: active, matches: true)
        let verified = await second.value
        XCTAssertTrue(verified)
        XCTAssertNil(gate.request)
    }
}
