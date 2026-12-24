import Foundation
import CryptoKit

func encoded(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

do {
    let args = CommandLine.arguments
    let key = try P256.Signing.PrivateKey(pemRepresentation: String(contentsOfFile: args[1], encoding: .utf8))
    let now = Int(Date().timeIntervalSince1970)
    let header = ["alg": "ES256", "kid": args[2], "typ": "JWT"]
    let claims: [String: Any] = ["iss": args[3], "aud": "appstoreconnect-v1", "iat": now, "exp": now + 600]
    let message = try encoded(JSONSerialization.data(withJSONObject: header)) + "." +
        encoded(JSONSerialization.data(withJSONObject: claims))
    print(message + "." + encoded(try key.signature(for: Data(message.utf8)).rawRepresentation))
} catch {
    FileHandle.standardError.write(Data("Could not sign with the supplied Apple key.\n".utf8))
    exit(1)
}
