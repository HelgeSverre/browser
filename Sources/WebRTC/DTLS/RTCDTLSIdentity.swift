import CryptoKit
import Foundation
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
    case publicKeyExportFailure(String?)
    case certificateSignatureFailure(String?)
    case certificateValidationFailure
    case unsupportedCertificateDate
    case malformedCertificate
}

/// Focused DER writing and reading needed for an ephemeral WebRTC identity.
///
/// It intentionally supports only the values written here. General X.509 parsing
/// belongs to Security.framework, which validates the resulting certificate.
enum X509DER {
    private static let ecdsaWithSHA256 = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
    private static let ecPublicKey = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
    private static let prime256v1 = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
    private static let commonName = Data([0x55, 0x04, 0x03])
    private static let basicConstraints = Data([0x55, 0x1D, 0x13])
    private static let keyUsage = Data([0x55, 0x1D, 0x0F])

    static func makeSelfSignedCertificate(
        publicKey: Data,
        signature: (Data) throws -> Data,
        notBefore: Date,
        notAfter: Date
    ) throws -> Data {
        guard publicKey.count == 65, publicKey.first == 0x04 else {
            throw RTCDTLSIdentityError.publicKeyExportFailure("P-256 public key is not X9.63 uncompressed")
        }
        var serial = Data(SecureRandomNumberGenerator().bytes(count: 16))
        if serial.first! & 0x80 != 0 { serial.insert(0, at: 0) }

        let signatureAlgorithm = sequence(objectIdentifier(ecdsaWithSHA256))
        let name = sequence(set(sequence(objectIdentifier(commonName), utf8String("Browser WebRTC"))))
        let validity = sequence(try time(notBefore), try time(notAfter))
        let subjectPublicKeyInfo = sequence(
            sequence(objectIdentifier(ecPublicKey), objectIdentifier(prime256v1)),
            bitString(publicKey)
        )
        let extensions = explicit(
            3,
            sequence(
                sequence(objectIdentifier(basicConstraints), boolean(true), octetString(sequence())),
                sequence(objectIdentifier(keyUsage), boolean(true), octetString(bitString(Data([0x80]))))
            )
        )
        let tbsCertificate = sequence(
            explicit(0, integer(Data([2]))),
            integer(serial),
            signatureAlgorithm,
            name,
            validity,
            name,
            subjectPublicKeyInfo,
            extensions
        )
        do {
            return sequence(tbsCertificate, signatureAlgorithm, bitString(try signature(tbsCertificate)))
        } catch {
            throw RTCDTLSIdentityError.certificateSignatureFailure(error.localizedDescription)
        }
    }

    /// Returns the signed certificate body and the ECDSA DER signature.
    static func signedParts(of certificate: Data) throws -> (tbsCertificate: Data, signature: Data) {
        var outer = DERReader(certificate)
        let content = try outer.readConstructed(tag: 0x30)
        guard outer.isAtEnd else { throw RTCDTLSIdentityError.malformedCertificate }
        var fields = DERReader(content)
        let tbsCertificate = try fields.readEncoded(tag: 0x30)
        _ = try fields.readConstructed(tag: 0x30)
        let signature = try fields.readBitString()
        guard fields.isAtEnd else { throw RTCDTLSIdentityError.malformedCertificate }
        return (tbsCertificate, signature)
    }

    private static func sequence(_ values: Data...) -> Data { tagged(0x30, values.reduce(into: Data(), +=)) }
    private static func set(_ values: Data...) -> Data { tagged(0x31, values.reduce(into: Data(), +=)) }
    private static func explicit(_ number: UInt8, _ value: Data) -> Data { tagged(0xA0 | number, value) }
    private static func integer(_ value: Data) -> Data { tagged(0x02, value) }
    private static func boolean(_ value: Bool) -> Data { tagged(0x01, Data([value ? 0xFF : 0])) }
    private static func objectIdentifier(_ value: Data) -> Data { tagged(0x06, value) }
    private static func utf8String(_ value: String) -> Data { tagged(0x0C, Data(value.utf8)) }
    private static func octetString(_ value: Data) -> Data { tagged(0x04, value) }
    private static func bitString(_ value: Data) -> Data { tagged(0x03, Data([0]) + value) }

    private static func time(_ date: Date) throws -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let calendar = Calendar(identifier: .gregorian)
        let year = calendar.component(.year, from: date)
        guard (1950...9999).contains(year) else {
            throw RTCDTLSIdentityError.unsupportedCertificateDate
        }
        if year < 2050 {
            formatter.dateFormat = "yyMMddHHmmss'Z'"
            return tagged(0x17, Data(formatter.string(from: date).utf8))
        }
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        return tagged(0x18, Data(formatter.string(from: date).utf8))
    }

    private static func tagged(_ tag: UInt8, _ content: Data) -> Data {
        Data([tag]) + encodedLength(content.count) + content
    }

    private static func encodedLength(_ length: Int) -> Data {
        precondition(length >= 0)
        if length < 128 { return Data([UInt8(length)]) }
        var octets: [UInt8] = []
        var remaining = length
        while remaining > 0 {
            octets.append(UInt8(remaining & 0xFF))
            remaining >>= 8
        }
        return Data([0x80 | UInt8(octets.count)]) + Data(octets.reversed())
    }
}

private struct SecureRandomNumberGenerator {
    func bytes(count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }
}

private struct DERReader {
    private let bytes: Data
    private var index: Data.Index

    init(_ bytes: Data) {
        self.bytes = bytes
        index = bytes.startIndex
    }

    var isAtEnd: Bool { index == bytes.endIndex }

    mutating func readEncoded(tag expectedTag: UInt8) throws -> Data {
        let start = index
        _ = try read(tag: expectedTag)
        return bytes[start..<index]
    }

    mutating func readConstructed(tag expectedTag: UInt8) throws -> Data {
        try read(tag: expectedTag)
    }

    mutating func readBitString() throws -> Data {
        let content = try read(tag: 0x03)
        guard let unusedBits = content.first, unusedBits == 0 else {
            throw RTCDTLSIdentityError.malformedCertificate
        }
        return content.dropFirst()
    }

    private mutating func read(tag expectedTag: UInt8) throws -> Data {
        guard index < bytes.endIndex, bytes[index] == expectedTag else {
            throw RTCDTLSIdentityError.malformedCertificate
        }
        index = bytes.index(after: index)
        let length = try readLength()
        guard bytes.distance(from: index, to: bytes.endIndex) >= length else {
            throw RTCDTLSIdentityError.malformedCertificate
        }
        let end = bytes.index(index, offsetBy: length)
        defer { index = end }
        return Data(bytes[index..<end])
    }

    private mutating func readLength() throws -> Int {
        guard index < bytes.endIndex else { throw RTCDTLSIdentityError.malformedCertificate }
        let first = bytes[index]
        index = bytes.index(after: index)
        if first < 0x80 { return Int(first) }
        let count = Int(first & 0x7F)
        guard count > 0, count <= MemoryLayout<Int>.size,
            bytes.distance(from: index, to: bytes.endIndex) >= count
        else {
            throw RTCDTLSIdentityError.malformedCertificate
        }
        var length = 0
        for _ in 0..<count {
            length = (length << 8) | Int(bytes[index])
            index = bytes.index(after: index)
        }
        return length
    }
}
