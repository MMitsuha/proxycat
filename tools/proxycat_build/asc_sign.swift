// Sign the JWT input with Apple's ES256 implementation. Never print private key material.
import CryptoKit
import Foundation

do {
    let env = ProcessInfo.processInfo.environment
    guard let path = env["ASC_KEY_PATH"], let input = env["ASC_SIGNING_INPUT"] else {
        exit(2)
    }
    let pem = try String(contentsOfFile: path, encoding: .utf8)
    let key = try P256.Signing.PrivateKey(pemRepresentation: pem)
    let signature = try key.signature(for: Data(input.utf8))
    print(signature.rawRepresentation.base64EncodedString())
} catch {
    exit(1)
}
