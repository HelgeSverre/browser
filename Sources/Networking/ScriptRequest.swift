import Foundation

/// The host and port serialized by Location and the HTTP Origin field.
package struct HTTPOrigin: Equatable, Sendable {
    let scheme: String
    package let hostname: String
    package let port: Int?
    package let effectivePort: Int
    package var host: String { hostname + (port.map { ":\($0)" } ?? "") }
    package var serialized: String { "\(scheme)://\(host)" }

    package init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = url.host?.lowercased(), !host.isEmpty,
            url.port.map({ UInt16(exactly: $0) != nil }) ?? true
        else { return nil }
        self.scheme = scheme
        hostname = host.contains(":") ? "[\(host)]" : host
        let defaultPort = scheme == "https" ? 443 : 80
        effectivePort = url.port ?? defaultPort
        port = effectivePort == defaultPort ? nil : effectivePort
    }
}

/// Tracks the Fetch redirect chain separately from the site used for cookies.
struct ScriptRequest {
    let origin: HTTPOrigin
    let credentials: ScriptCredentials
    private var previous: HTTPOrigin?
    private(set) var originHeader: String?

    init(documentURL: URL, credentials: ScriptCredentials) throws {
        guard let origin = HTTPOrigin(documentURL) else { throw BrowserSessionError.policyRejected }
        self.origin = origin
        self.credentials = credentials
    }

    mutating func prepare(for url: URL) throws {
        guard url.user == nil, url.password == nil, let target = HTTPOrigin(url) else {
            throw BrowserSessionError.policyRejected
        }
        if let previous, previous != origin, previous != target {
            // Once a cross-origin redirect taints the request, returning to
            // the document's origin cannot restore basic response access.
            originHeader = "null"
        } else if target != origin, originHeader == nil {
            originHeader = origin.serialized
        }
        previous = target
    }

    var sendsCredentials: Bool {
        credentials == .include || (credentials == .sameOrigin && originHeader == nil)
    }

    /// Input names are normalized and cookie fields have already been removed.
    func exposedHeaders(_ fields: [String: [String]]) throws -> [String: [String]] {
        guard let originHeader else { return fields }
        func singleValue(_ name: String) -> String? {
            guard let values = fields[name], values.count == 1 else { return nil }
            return values[0].trimmingCharacters(in: .whitespaces)
        }
        let allowed = singleValue("access-control-allow-origin")
        guard allowed == originHeader || (credentials != .include && allowed == "*"),
            credentials != .include || singleValue("access-control-allow-credentials") == "true"
        else { throw BrowserSessionError.corsRejected }

        let exposed = fields["access-control-expose-headers", default: []].flatMap {
            $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        }
        if credentials != .include, exposed.contains("*") { return fields }
        let names = Self.safelisted.union(exposed)
        return fields.filter { names.contains($0.key) }
    }

    private static let safelisted: Set<String> = [
        "cache-control", "content-language", "content-length", "content-type", "expires", "last-modified",
        "pragma",
    ]
}
