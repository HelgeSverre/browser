import CryptoKit
import Foundation
import Platform

/// A certificate and key that the user made to be recognized by Gemini servers. A server knows the
/// person only by it, so losing the key loses the account.
package struct ClientIdentity: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    /// The servers see it as the certificate's common name.
    package let name: String
    /// The X.509 certificate as DER.
    let certificate: Data
    /// The P-256 key in X9.63 form.
    let privateKey: Data

    package init(named name: String) throws {
        let key = P256.Signing.PrivateKey()
        id = UUID()
        self.name = name
        privateKey = key.x963Representation
        certificate = try X509DER.makeSelfSignedCertificate(
            commonName: name,
            publicKey: key.publicKey.x963Representation,
            signature: { try key.signature(for: $0).derRepresentation },
            // A server's clock may run behind.
            notBefore: Date().addingTimeInterval(-24 * 60 * 60),
            // RFC 5280 §4.1.2.5: this date says that the certificate has no expiry.
            notAfter: Date(timeIntervalSince1970: 253_402_300_799)
        )
    }
}

/// The user's identities and where each is sent. Nothing is sent anywhere until the user chooses so.
package struct ClientIdentities: Codable, Equatable, Sendable {
    package struct Use: Codable, Equatable, Sendable {
        package let server: String
        /// The identity goes to this path and the paths below it.
        package let path: String
        package let identity: ClientIdentity.ID
        /// TLS 1.2 shows the identity to anyone on the network, so the user has to accept it.
        package fileprivate(set) var allowsTLS12 = false

        fileprivate func covers(_ other: String) -> Bool {
            other == path || other.hasPrefix(path.hasSuffix("/") ? path : path + "/")
        }
    }

    package private(set) var identities: [ClientIdentity] = []
    package private(set) var uses: [Use] = []

    package init() {}

    /// The identity for an address, by the longest path that covers it.
    package func use(for url: URL) -> (identity: ClientIdentity, use: Use)? {
        guard let index = index(for: url), let identity = self[uses[index].identity] else { return nil }
        return (identity, uses[index])
    }

    package subscript(id: ClientIdentity.ID) -> ClientIdentity? { identities.first { $0.id == id } }

    package mutating func add(_ identity: ClientIdentity) { identities.append(identity) }

    package mutating func remove(_ id: ClientIdentity.ID) {
        identities.removeAll { $0.id == id }
        uses.removeAll { $0.identity == id }
    }

    /// Send the identity to the address and the paths below it, or to the whole server.
    package mutating func use(_ id: ClientIdentity.ID, for url: URL, onWholeServer: Bool = false) {
        guard self[id] != nil, let (server, path) = Self.place(of: url) else { return }
        uses.removeAll { $0.server == server && (onWholeServer || $0.path == path) }
        uses.append(Use(server: server, path: onWholeServer ? "/" : path, identity: id))
    }

    package mutating func stopUsing(for url: URL) {
        if let index = index(for: url) { uses.remove(at: index) }
    }

    package mutating func allowTLS12(for url: URL) {
        if let index = index(for: url) { uses[index].allowsTLS12 = true }
    }

    private func index(for url: URL) -> Int? {
        guard let (server, path) = Self.place(of: url) else { return nil }
        return uses.indices.filter { uses[$0].server == server && uses[$0].covers(path) }
            .max { uses[$0].path.utf8.count < uses[$1].path.utf8.count }
    }

    /// Resolve dot segments first, or `/a/../b` would pass for a path below `/a`.
    private static func place(of url: URL) -> (server: String, path: String)? {
        guard let request = GeminiRequest(url) else { return nil }
        let path = url.path(percentEncoded: true)
            .replacingOccurrences(of: "%2E", with: ".", options: .caseInsensitive)
        var segments: [Substring] = []
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        for (index, part) in parts.enumerated() {
            let isLast = index == parts.count - 1
            switch part {
            case ".": if isLast { segments.append("") }
            case "..":
                _ = segments.popLast()
                if isLast { segments.append("") }
            default: segments.append(part)
            }
        }
        return (request.server, "/" + segments.joined(separator: "/"))
    }
}

/// A server that only offers TLS 1.2 would make the chosen identity readable on the network. Nothing was
/// sent.
package struct IdentityWouldBeExposed: LocalizedError, Equatable, Sendable {
    package let url: URL

    package var host: String { url.serverName ?? "" }
    package var errorDescription: String? { "“\(host)” cannot keep your identity private." }
}
