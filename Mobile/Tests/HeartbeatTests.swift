import XCTest
import Foundation

final class HeartbeatTests: XCTestCase {
    private func deserializeHeartbeat(_ rawPayload: [UInt8]) throws -> LocalCastPacket {
        let wire = LocalCastPacket(
            type: .heartbeat,
            sequenceNumber: 42,
            timestamp: 1_700_000_000.25,
            payload: Data(rawPayload)
        ).serialize()
        let packet = try XCTUnwrap(LocalCastPacket.deserialize(wire))
        XCTAssertEqual(packet.type, .heartbeat)
        XCTAssertEqual(packet.payload.startIndex, LocalCastPacket.headerSize)
        XCTAssertEqual(packet.payload.count, rawPayload.count)
        return packet
    }

    func testDeserializedHeartbeatSliceFastLANAndControlEnabled() throws {
        let packet = try deserializeHeartbeat([0x01, 0x01])
        let status = Pairing.parseHeartbeat(packet.payload)
        XCTAssertEqual(status, Pairing.HeartbeatStatus(fastLAN: true, controlEnabled: true))
    }

    func testDeserializedHeartbeatSliceNormalLANAndControlEnabled() throws {
        let packet = try deserializeHeartbeat([0x00, 0x01])
        let status = Pairing.parseHeartbeat(packet.payload)
        XCTAssertEqual(status, Pairing.HeartbeatStatus(fastLAN: false, controlEnabled: true))
    }

    func testDeserializedHeartbeatSlicePausedDisablesControl() throws {
        let packet = try deserializeHeartbeat([0x03, 0x01])
        let status = Pairing.parseHeartbeat(packet.payload)
        XCTAssertEqual(status, Pairing.HeartbeatStatus(fastLAN: true, controlEnabled: false, capturePaused: true))
    }

    func testDeserializedHeartbeatSliceNoAccessibilityDisablesControl() throws {
        let packet = try deserializeHeartbeat([0x01, 0x00])
        let status = Pairing.parseHeartbeat(packet.payload)
        XCTAssertEqual(status, Pairing.HeartbeatStatus(fastLAN: true, controlEnabled: false))
    }

    func testDeserializedHeartbeatSliceWithIdleSequenceTail() throws {
        let packet = try deserializeHeartbeat([0x05, 0x0F, 0x00, 0x00, 0x00, 0x2A])
        let status = Pairing.parseHeartbeat(packet.payload)
        XCTAssertEqual(status, Pairing.HeartbeatStatus(fastLAN: true, controlEnabled: true))
        XCTAssertTrue(IdlePicture.confirms(packet.payload, sequence: 42))
    }

    func testDeserializedHeartbeatShortAndEmptySlices() throws {
        let empty = try deserializeHeartbeat([])
        XCTAssertEqual(Pairing.parseHeartbeat(empty.payload), Pairing.HeartbeatStatus(fastLAN: nil, controlEnabled: false))

        let oneByte = try deserializeHeartbeat([0x01])
        XCTAssertEqual(Pairing.parseHeartbeat(oneByte.payload), Pairing.HeartbeatStatus(fastLAN: true, controlEnabled: false))
    }

    func testLocalCastConfigurationDefaultsAndOverrides() {
        let suiteName = "TidalDriftMobile.HeartbeatTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(LocalCastConfiguration.dropToNewestEnabled(in: defaults))
        XCTAssertTrue(LocalCastConfiguration.forwardErrorCorrectionEnabled(in: defaults))

        defaults.set(false, forKey: "localCastDropToNewest")
        defaults.set(false, forKey: "localCastFEC")

        XCTAssertFalse(LocalCastConfiguration.dropToNewestEnabled(in: defaults))
        XCTAssertFalse(LocalCastConfiguration.forwardErrorCorrectionEnabled(in: defaults))
    }
}
