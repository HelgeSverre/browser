import CryptoKit
import Foundation
import Platform
import Security

/// A nonpersistent certificate and private key used by one WebRTC DTLS association.
///
/// The certificate is self-signed because WebRTC authenticates the peer by comparing
/// its SDP fingerprint with the certificate received during the DTLS handshake. It is
/// deliberately created in memory and is never added to the user's keychain.
public struct RTCDTLSIdentity: @unchecked Sendable {
    /// The DER-encoded X.509 certificate presented by the DTLS endpoint.
    public let certificateDER: Data

    /// The certificate fingerprint in the SDP `sha-256` representation.
    public let sha256Fingerprint: String

    /// The SDP `sha-256` fingerprint for this certificate.
    public var fingerprint: String { sha256Fingerprint }

    /// The certificate's `notAfter` value.
    public let expiration: Date

    /// Kept internal so only the selected DTLS provider can use the private key.
    ///
    /// This is the fixed-width P-256 scalar format accepted by the OpenSSL
    /// provider shim. It never reaches JavaScript, SDP, disk, or Keychain.
    let privateKeyRepresentation: Data

    /// Creates a fresh P-256 identity for a WebRTC DTLS association.
    ///
    /// - Parameter validFor: The requested validity interval. The caller retains
    ///   control of certificate lifetime, subject only to it being positive.
    public static func makeEphemeral(validFor: TimeInterval = 30 * 24 * 60 * 60) throws -> RTCDTLSIdentity {
        guard validFor > 0 else { throw RTCDTLSIdentityError.invalidValidityInterval }

        let now = Date()
        let expiration = now.addingTimeInterval(validFor)
        let privateKey = P256.Signing.PrivateKey()
        let privateKeyRepresentation = privateKey.rawRepresentation
        let publicKeyData = privateKey.publicKey.x963Representation

        let certificateDER = try X509DER.makeSelfSignedCertificate(
            commonName: "Browser WebRTC",
            publicKey: publicKeyData,
            signature: { body in try privateKey.signature(for: body).derRepresentation },
            notBefore: now.addingTimeInterval(-5 * 60),
            notAfter: expiration
        )
        guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else {
            throw RTCDTLSIdentityError.certificateValidationFailure
        }
        _ = certificate

        return RTCDTLSIdentity(
            certificateDER: certificateDER,
            sha256Fingerprint: Self.fingerprint(for: certificateDER),
            expiration: expiration,
            privateKeyRepresentation: privateKeyRepresentation
        )
    }

    /// Creates a fresh identity using Swift's duration representation.
    public static func makeEphemeral(validFor duration: Duration) throws -> RTCDTLSIdentity {
        let components = duration.components
        let interval = Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
        return try makeEphemeral(validFor: interval)
    }

    static func fingerprint(for certificateDER: Data) -> String {
        SHA256.hash(data: certificateDER).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

public enum RTCDTLSIdentityError: Error, Equatable, Sendable {
    case invalidValidityInterval
    case certificateValidationFailure
}
