import CryptoKit
import Foundation
import Network

/// A challenge is bound to one source and one client attempt. Retries reuse
/// the challenge, so a delayed response cannot install a different session key.
struct HostPairing {
    let endpoint: NWEndpoint
    let clientNonce: Data
    let key: SymmetricKey
    let payload: Data
    private let issuedAt: TimeInterval

    init?(request: Data, password: String, from endpoint: NWEndpoint,
          now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let (nonce, version) = SessionCrypto.parseAuthRequest(request) else { return nil }
        let hostNonce = SessionCrypto.generateNonce()
        let pairingKey = SessionCrypto.derivePairingKey(
            password: password, clientNonce: nonce, hostNonce: hostNonce, version: version
        )
        let key = SessionCrypto.generateSessionKey()
        guard let encrypted = SessionCrypto.encrypt(SessionCrypto.exportKey(key), using: pairingKey) else { return nil }
        self.endpoint = endpoint
        self.clientNonce = nonce
        self.key = key
        self.payload = hostNonce + encrypted
        self.issuedAt = now
    }

    func isCurrent(for endpoint: NWEndpoint, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        self.endpoint == endpoint && (0..<15).contains(now - issuedAt)
    }

    func verifies(_ proof: Data) -> Bool {
        proof.count == 36 && SessionCrypto.decrypt(proof, using: key) == Data("AUTH-OK".utf8)
    }
}
