import Foundation
import CryptoKit

struct Pairing {
    let nonce = SessionCrypto.generateNonce()
    var request: Data { SessionCrypto.authRequestPayload(nonce: nonce, version: .current) }

    func answer(_ challenge: Data, password: String) -> (key: SymmetricKey, proof: Data)? {
        guard challenge.count == 93, !password.isEmpty else { return nil }
        let pair = SessionCrypto.derivePairingKey(password: password, clientNonce: nonce,
                                                  hostNonce: Data(challenge.prefix(32)))
        guard let bytes = SessionCrypto.decrypt(Data(challenge.dropFirst(32)), using: pair),
              bytes.count == 32 else { return nil }
        let key = SessionCrypto.importKey(bytes)
        guard let proof = SessionCrypto.encrypt(Data("AUTH-OK".utf8), using: key) else { return nil }
        return (key, proof)
    }

    struct HeartbeatStatus: Equatable {
        let fastLAN: Bool?
        let controlEnabled: Bool
        let capturePaused: Bool

        init(fastLAN: Bool?, controlEnabled: Bool, capturePaused: Bool = false) {
            self.fastLAN = fastLAN
            self.controlEnabled = controlEnabled
            self.capturePaused = capturePaused
        }
    }

    static func parseHeartbeat(_ payload: Data) -> HeartbeatStatus {
        let base = payload.startIndex
        let fastLAN = payload.first.map { $0 & 1 != 0 }
        let capturePaused = (payload.first ?? 0) & 2 != 0
        let controlEnabled = payload.count >= 2 && payload[base + 1] & 1 != 0 && !capturePaused
        return HeartbeatStatus(fastLAN: fastLAN, controlEnabled: controlEnabled, capturePaused: capturePaused)
    }

    enum ScrollPhase {
        static let none: UInt8 = 0
        static let began: UInt8 = 1
        static let changed: UInt8 = 2
        static let ended: UInt8 = 3
        static let cancelled: UInt8 = 4
    }

    static func mouseMove(x: Double, y: Double) -> Data {
        var data = Data([1] as [UInt8])
        for value in [x, y] {
            withUnsafeBytes(of: value.bitPattern.bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func mouse(down: Bool, right: Bool, x: Double, y: Double) -> Data {
        var data = Data([down ? 2 : 3, right ? 1 : 0] as [UInt8])
        for value in [x, y] {
            withUnsafeBytes(of: value.bitPattern.bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func scroll(
        deltaX: Double,
        deltaY: Double,
        precise: Bool = true,
        x: Double,
        y: Double,
        phase: UInt8 = ScrollPhase.none,
        momentumPhase: UInt8 = ScrollPhase.none
    ) -> Data {
        var data = Data([6] as [UInt8])
        for value in [deltaX, deltaY] {
            withUnsafeBytes(of: value.bitPattern.bigEndian) { data.append(contentsOf: $0) }
        }
        data.append(precise ? 1 : 0)
        for value in [x, y] {
            withUnsafeBytes(of: value.bitPattern.bigEndian) { data.append(contentsOf: $0) }
        }
        if phase != 0 || momentumPhase != 0 {
            data.append(phase)
            data.append(momentumPhase)
        }
        return data
    }
}
