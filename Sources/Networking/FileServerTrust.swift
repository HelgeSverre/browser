import Foundation

/// A request to approve one verified server identity, without any login from the address.
package struct FileServerTrustRequired: LocalizedError, Equatable, Sendable {
    package let url: URL
    package let server: String
    package let expected: String?
    package let presented: String

    package var errorDescription: String? {
        expected == nil ? "Verify the identity of \(server)." : "The identity of \(server) has changed."
    }
}

/// Pin the exact identity shown to the user. This also covers valid certificate renewals.
struct FileServerTrust: Sendable {
    let url: URL
    let server: String
    let expected: String?

    init(_ address: FileServerAddress, expected: String?) throws {
        guard let url = address.url else { throw URLError(.badURL) }
        self.url = url
        server = address.server
        self.expected = expected
    }

    private var isData = false

    var dataConnection: Self {
        var copy = self
        copy.isData = true
        return copy
    }

    func verify(_ fingerprint: String) throws {
        guard fingerprint == expected else {
            // A passive connection cannot replace the identity of the control connection.
            if isData { throw URLError(.serverCertificateUntrusted) }
            throw FileServerTrustRequired(
                url: url,
                server: server,
                expected: expected,
                presented: fingerprint
            )
        }
    }
}
