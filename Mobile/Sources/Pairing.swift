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

    static func mouse(down: Bool, right: Bool, x: Double, y: Double) -> Data {
        var data = Data([down ? 2 : 3, right ? 1 : 0] as [UInt8])
        for value in [x, y] {
            withUnsafeBytes(of: value.bitPattern.bigEndian) { data.append(contentsOf: $0) }
        }
        return data
    }
}
