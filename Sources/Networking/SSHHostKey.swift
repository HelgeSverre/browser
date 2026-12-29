import CryptoKit
import Foundation
import Platform
import Security

/// RFC 4253 §8. First authenticate the exchange hash, then compare the verified key with the
/// user's choice. A server that merely repeats a familiar public key must never get a login.
enum SSHHostKey {
    static let algorithms = [
        "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
        "rsa-sha2-512", "rsa-sha2-256",
    ]

    static func verify(_ key: Data, algorithm: String, signature: Data, hash: Data) throws -> String {
        do {
            var signed = SSHReader(signature)
            guard try signed.text() == algorithm else { throw URLError(.secureConnectionFailed) }
            let bytes = try signed.string()
            var fields = SSHReader(key)
            let type = try fields.text()
            guard !signed.hasRemaining else { throw URLError(.badServerResponse) }
            let valid: Bool
            switch algorithm {
            case "ssh-ed25519" where type == algorithm:
                let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: fields.string())
                valid = publicKey.isValidSignature(bytes, for: hash)
            case "rsa-sha2-256", "rsa-sha2-512":
                // RFC 8332 §3 keeps the ssh-rsa public key format with SHA-2 signatures.
                guard type == "ssh-rsa" else { throw URLError(.badServerResponse) }
                let e = try fields.positiveInteger()
                let n = try fields.positiveInteger()
                let der = X509DER.integerPair(n, e)
                let attributes =
                    [
                        kSecAttrKeyType: kSecAttrKeyTypeRSA,
                        kSecAttrKeyClass: kSecAttrKeyClassPublic,
                    ] as [CFString: Any]
                guard let publicKey = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
                else { throw URLError(.badServerResponse) }
                let scheme: SecKeyAlgorithm =
                    algorithm == "rsa-sha2-256"
                    ? .rsaSignatureMessagePKCS1v15SHA256 : .rsaSignatureMessagePKCS1v15SHA512
                valid = SecKeyVerifySignature(publicKey, scheme, hash as CFData, bytes as CFData, nil)
            default:
                // RFC 5656 §3.1.2 encodes ECDSA signatures as two SSH integers.
                let curve = try fields.text()
                guard type == algorithm, type == "ecdsa-sha2-" + curve else {
                    throw URLError(.badServerResponse)
                }
                let point = try fields.string()
                var pair = SSHReader(bytes)
                let der = try X509DER.integerPair(pair.positiveInteger(), pair.positiveInteger())
                guard !pair.hasRemaining else { throw URLError(.badServerResponse) }
                switch curve {
                case "nistp256":
                    valid = try P256.Signing.PublicKey(x963Representation: point)
                        .isValidSignature(P256.Signing.ECDSASignature(derRepresentation: der), for: hash)
                case "nistp384":
                    valid = try P384.Signing.PublicKey(x963Representation: point)
                        .isValidSignature(P384.Signing.ECDSASignature(derRepresentation: der), for: hash)
                case "nistp521":
                    valid = try P521.Signing.PublicKey(x963Representation: point)
                        .isValidSignature(P521.Signing.ECDSASignature(derRepresentation: der), for: hash)
                default: throw URLError(.badServerResponse)
                }
            }
            guard valid, !fields.hasRemaining else { throw URLError(.secureConnectionFailed) }
        } catch {
            throw URLError(.secureConnectionFailed, saying: "The SSH server could not prove its identity.")
        }
        // Use the same unpadded SHA-256 fingerprint as OpenSSH.
        return "SHA256:"
            + Data(SHA256.hash(data: key)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}

extension SSHReader {
    /// A positive RFC 4251 mpint has the same minimal, signed big-endian contents as a DER INTEGER.
    fileprivate mutating func positiveInteger() throws -> Data {
        let bytes = try string()
        guard let first = bytes.first, first < 128, first != 0 || (bytes.dropFirst().first ?? 0) >= 128
        else { throw URLError(.badServerResponse) }
        return bytes
    }
}
