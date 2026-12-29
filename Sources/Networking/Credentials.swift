import Foundation

/// A user name and password for one server.
package struct ServerLogin: Equatable, Sendable {
    /// What an FTP server that is open to everyone expects, by RFC 1635.
    static let anonymous = ServerLogin(user: "anonymous", password: "anonymous@")

    package let user: String
    package let password: String

    package init(user: String, password: String) {
        self.user = user
        self.password = password
    }
}

/// Everything the user saved to sign in with. Passkeys get a property of their own here.
package struct Credentials: Codable, Equatable, Sendable {
    package struct Login: Codable, Equatable, Sendable, Identifiable {
        package let id: UUID
        /// The scheme, host and port, as in `sftp://example.org:2222`.
        package let server: String
        package let user: String
        package let password: String
    }

    package private(set) var logins: [Login] = []
    /// The certificates that Gemini servers know the user by.
    package var identities = ClientIdentities()

    /// Approved SHA-256 fingerprints by canonical scheme, host and port.
    package private(set) var trustedServers: [String: String] = [:]

    package init() {}

    /// Ignore a stale sheet if another tab has already changed the answer.
    package mutating func trust(_ request: FileServerTrustRequired) {
        guard trustedServers[request.server] == request.expected else { return }
        trustedServers[request.server] = request.presented
    }

    /// The login saved last for the server, or for one user on it.
    package func login(for server: String, user: String? = nil) -> ServerLogin? {
        logins.last { $0.server == server && (user == nil || $0.user == user) }
            .map { ServerLogin(user: $0.user, password: $0.password) }
    }

    /// Replaces the password if the user already has a login for the server.
    package mutating func save(_ login: ServerLogin, for server: String) {
        logins.removeAll { $0.server == server && $0.user == login.user }
        logins.append(Login(id: UUID(), server: server, user: login.user, password: login.password))
    }

    package mutating func removeLogin(_ id: Login.ID) { logins.removeAll { $0.id == id } }
}

/// A server needs a login, or refused the one it got.
package struct LoginRequired: LocalizedError, Equatable, Sendable {
    /// The address to load again, without a login.
    package let url: URL
    package let server: String
    /// The user name in the address, or the one refused.
    package let user: String?
    /// What the server said when it refused.
    package let message: String?

    package var host: String { url.serverName ?? "" }
    package var errorDescription: String? { "“\(host)” needs a user name and password." }
}
