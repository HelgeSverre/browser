import Foundation
import Synchronization

/// What the user chose for Gemini, set by the application and read by each request.
package struct GeminiSettings: Equatable, Sendable {
    package var identities = ClientIdentities()
    package var proxy: GeminiProxy?

    package init() {}
}

/// A server that fetches every Gemini address on the user's behalf. It reads everything it relays.
package struct GeminiProxy: Equatable, Sendable {
    package let host: String
    package let port: Int

    /// Reads `host` or `host:port`, with brackets around an IPv6 address.
    package init?(_ text: String) {
        guard !text.contains(where: \.isWhitespace), let url = URL(string: "gemini://" + text),
            let request = GeminiRequest(url),
            url.path.isEmpty, url.query == nil, url.fragment == nil
        else { return nil }
        host = request.host
        port = request.port
    }
}

/// How to reach the server of one request, handed from the session to the connection.
struct GeminiConnection: Sendable {
    /// The certificate to expect, if the server is known.
    var known: ServerCertificate?
    var proxy: GeminiProxy?
    var identity: ClientIdentity?
    /// An identity needs TLS 1.3, where it is encrypted, unless the user accepted less.
    var allowsTLS12 = true
    /// Set by the connection when it ended without the notice that nothing is missing.
    private(set) var isIncomplete = false

    private static let field = "Gemini-Connection"
    private static let waiting = Mutex<[String: GeminiConnection]>([:])

    /// The request names the connection and does not hold it, so no key shows up where requests are
    /// logged. Remove it when the load ends.
    func attach(to request: inout URLRequest) -> String {
        let name = UUID().uuidString
        Self.waiting.withLock { $0[name] = self }
        request.setValue(name, forHTTPHeaderField: Self.field)
        return name
    }

    @discardableResult
    static func remove(_ name: String) -> GeminiConnection? {
        waiting.withLock { $0.removeValue(forKey: name) }
    }

    /// False for a request without a connection, which is not for Gemini.
    static func markIncomplete(_ request: URLRequest) -> Bool {
        guard let name = request.value(forHTTPHeaderField: field) else { return false }
        return waiting.withLock {
            $0[name]?.isIncomplete = true
            return $0[name] != nil
        }
    }

    static func attached(to request: URLRequest) -> GeminiConnection? {
        guard let name = request.value(forHTTPHeaderField: field) else { return nil }
        return waiting.withLock { $0[name] }
    }
}

/// How a Gemini document arrived.
package struct GeminiVisit: Equatable, Sendable {
    package let reply: GeminiReply
    /// The identity the server got.
    package internal(set) var identity: ClientIdentity.ID?
    package internal(set) var proxy: GeminiProxy?
    /// The server closed the connection without marking the end, so the rest may be missing.
    package internal(set) var isIncomplete = false
}
