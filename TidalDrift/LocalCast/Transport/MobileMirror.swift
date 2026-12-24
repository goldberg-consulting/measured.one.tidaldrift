import Foundation
import Network
import CryptoKit

/// One TCP connection per invitation. The existing LocalCast v2 handshake
/// precedes ordered JPEG records. An empty record keeps a static screen alive.
enum MobileMirror {
    static let port: NWEndpoint.Port = 5907
    static let maxBytes = 2 * 1024 * 1024
    static let alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
    static func invitation() -> String {
        String((0..<12).map { _ in alphabet.randomElement()! })
    }

    static func length(_ header: Data) -> Int? {
        guard header.count == 4 else { return nil }
        let size = header.reduce(0) { ($0 << 8) | Int($1) }
        return (38...maxBytes).contains(size) ? size : nil
    }

    static func prefix(_ sequence: UInt64) -> Data {
        withUnsafeBytes(of: sequence.bigEndian) { Data($0) }
    }

    static func record(_ jpeg: Data, sequence: UInt64, key: SymmetricKey) -> Data? {
        guard jpeg.count <= maxBytes - 38,
              let sealed = SessionCrypto.encrypt(Data([1]) + prefix(sequence) + jpeg, using: key)
        else { return nil }
        return withUnsafeBytes(of: UInt32(sealed.count).bigEndian) { Data($0) } + sealed
    }

    static func frame(_ sealed: Data, sequence: UInt64, key: SymmetricKey) -> Data? {
        guard let bytes = SessionCrypto.decrypt(sealed, using: key),
              bytes.starts(with: Data([1]) + prefix(sequence)) else { return nil }
        return Data(bytes.dropFirst(9))
    }

    static func confirmation(_ sequence: UInt64) -> Data { Data([2]) + prefix(sequence) }
}

extension NWConnection {
    func mirrorRead(_ count: Int, then callback: @escaping (Data?) -> Void) {
        receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
            callback(error == nil && data?.count == count ? data : nil)
        }
    }

    func mirrorWrite(_ data: Data) {
        send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.cancel() }
        })
    }
}
