import CryptoKit
import Foundation
import Platform
import Security
import Testing

@testable import WebRTC

@Suite("WebRTC DTLS identity")
struct RTCDTLSIdentityTests {
    @Test func certificateSerialNumbersUseMinimalPositiveDERIntegers() {
        #expect(X509DER.canonicalSerialNumber(from: Data([0, 0, 0x41])) == Data([0x41]))
        #expect(X509DER.canonicalSerialNumber(from: Data([0, 0, 0x80])) == Data([0, 0x80]))
        #expect(X509DER.canonicalSerialNumber(from: Data([0x80, 0x41])) == Data([0, 0x80, 0x41]))
        #expect(X509DER.canonicalSerialNumber(from: Data([0, 0, 0])) == Data([1]))
    }

    @Test func ephemeralIdentityUsesValidNonPersistentP256Certificate() throws {
        let before = Date()
        let identity = try RTCDTLSIdentity.makeEphemeral(validFor: 60 * 60)

        #expect(identity.certificateDER.starts(with: [0x30]))
        #expect(identity.expiration > before.addingTimeInterval(59 * 60))
        #expect(identity.expiration < before.addingTimeInterval(61 * 60))
        #expect(identity.sha256Fingerprint == RTCDTLSIdentity.fingerprint(for: identity.certificateDER))
        #expect(identity.sha256Fingerprint.split(separator: ":").count == 32)

        let certificate = try #require(SecCertificateCreateWithData(nil, identity.certificateDER as CFData))
        let publicKey = try #require(SecCertificateCopyKey(certificate))
        var certificateKeyError: Unmanaged<CFError>?
        let certificateKeyData = try #require(
            SecKeyCopyExternalRepresentation(publicKey, &certificateKeyError) as Data?
        )
        let identityPrivateKey = try P256.Signing.PrivateKey(
            rawRepresentation: identity.privateKeyRepresentation
        )
        #expect(certificateKeyData == identityPrivateKey.publicKey.x963Representation)
    }

    @Test func certificateSignatureVerifiesAgainstItsEmbeddedPublicKey() throws {
        let identity = try RTCDTLSIdentity.makeEphemeral(validFor: 60)
        let certificate = try #require(SecCertificateCreateWithData(nil, identity.certificateDER as CFData))
        let publicKey = try #require(SecCertificateCopyKey(certificate))
        let signed = try X509DER.signedParts(of: identity.certificateDER)
        var signatureError: Unmanaged<CFError>?
        #expect(
            SecKeyVerifySignature(
                publicKey,
                .ecdsaSignatureMessageX962SHA256,
                signed.tbsCertificate as CFData,
                signed.signature as CFData,
                &signatureError
            )
        )
    }

    @Test func invalidValidityIsRejected() {
        #expect(throws: RTCDTLSIdentityError.invalidValidityInterval) {
            _ = try RTCDTLSIdentity.makeEphemeral(validFor: 0)
        }
    }

    @Test func fingerprintIsTheCertificateSHA256Digest() throws {
        let identity = try RTCDTLSIdentity.makeEphemeral(validFor: 60)
        let expected = SHA256.hash(data: identity.certificateDER)
            .map { String(format: "%02X", $0) }
            .joined(separator: ":")
        #expect(identity.sha256Fingerprint == expected)
    }
}
