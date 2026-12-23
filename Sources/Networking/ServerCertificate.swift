import Foundation

/// The certificate a server showed, as remembered for its next visit.
package struct ServerCertificate: Codable, Equatable, Sendable {
    /// The SHA-256 digest in lowercase hexadecimal.
    package let fingerprint: String
    package let expires: Date

    package init(fingerprint: String, expires: Date) {
        self.fingerprint = fingerprint
        self.expires = expires
    }

    init?(field: String) {
        let parts = field.split(separator: " ")
        guard parts.count == 2, let seconds = Double(parts[1]) else { return nil }
        self.init(fingerprint: String(parts[0]), expires: Date(timeIntervalSince1970: seconds))
    }

    var field: String { "\(fingerprint) \(expires.timeIntervalSince1970)" }
}

/// Trust on first use: the certificate each server showed on the first visit, by host and port. Most
/// Gemini servers sign their own, so there is no authority to ask.
package struct KnownServers: Codable, Equatable, Sendable {
    private var certificates: [String: ServerCertificate] = [:]

    package init() {}

    /// The certificate to expect. An expired one had to be replaced, so its server is new again.
    func certificate(of server: String, at time: Date) -> ServerCertificate? {
        certificates[server].flatMap { $0.expires > time ? $0 : nil }
    }

    mutating func remember(_ certificate: ServerCertificate, of server: String) {
        certificates[server] = certificate
    }
}

/// A server showed another certificate than on earlier visits before the earlier one expired. Either
/// its owner replaced the certificate, or someone else answered.
package struct ServerCertificateChanged: LocalizedError, Equatable, Sendable {
    package let url: URL
    /// The server connected to, which is the proxy if there is one.
    let server: String
    package let expected: ServerCertificate
    package let presented: ServerCertificate

    package var host: String { String(server[..<(server.lastIndex(of: ":") ?? server.endIndex)]) }
    package var errorDescription: String? { "The identity of “\(host)” has changed." }
}
