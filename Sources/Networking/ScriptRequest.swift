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

/// The supported Fetch methods and the optional buffered body of a POST.
package enum FetchMethod: Sendable {
    case get
    case head
    case post(Data?)

    package static func normalized(_ name: String) -> String? {
        let upper = name.uppercased()
        guard FetchHeader.isToken(name), !["CONNECT", "TRACE", "TRACK"].contains(upper) else { return nil }
        return ["DELETE", "GET", "HEAD", "OPTIONS", "POST", "PUT"].contains(upper) ? upper : name
    }

    package init?(_ name: String, body: Data? = nil) {
        switch name {
        case "GET": self = .get
        case "HEAD": self = .head
        case "POST": self = .post(body)
        default: return nil
        }
    }

    package var name: String {
        switch self {
        case .get: "GET"
        case .head: "HEAD"
        case .post: "POST"
        }
    }
}

/// Tracks the Fetch redirect chain separately from the site used for cookies.
struct ScriptRequest {
    private(set) var method: FetchMethod
    private var headers: AuthorRequestHeaders
    let origin: HTTPOrigin
    let credentials: ScriptCredentials
    private var previous: HTTPOrigin?
    private(set) var originHeader: String?

    init(
        documentURL: URL,
        credentials: ScriptCredentials,
        method: FetchMethod = .get,
        headers: AuthorRequestHeaders = .init()
    ) throws {
        self.method = method
        self.headers = headers
        guard let origin = HTTPOrigin(documentURL) else { throw BrowserSessionError.policyRejected }
        self.origin = origin
        self.credentials = credentials
    }

    mutating func prepare(for url: URL) throws {
        guard url.user == nil, url.password == nil, let target = HTTPOrigin(url) else {
            throw BrowserSessionError.policyRejected
        }
        if case .post = method, target != origin { throw BrowserSessionError.policyRejected }
        if let previous, previous != target { headers.stripAuthorization() }
        if let previous, previous != origin, previous != target {
            // Once a cross-origin redirect taints the request, returning to
            // the document's origin cannot restore basic response access.
            originHeader = "null"
        } else if target != origin, originHeader == nil {
            originHeader = origin.serialized
        }
        // Check every hop before creating a URLSession task. No preflight
        // transport is available yet, so unsafe CORS requests must fail.
        guard originHeader == nil || headers.isCORSSafelisted else { throw BrowserSessionError.corsRejected }
        previous = target
    }

    func apply(to request: inout URLRequest) {
        request.httpMethod = method.name
        headers.apply(to: &request)
        switch method {
        case .get, .head:
            if let originHeader { request.setValue(originHeader, forHTTPHeaderField: "Origin") }
        case .post(let body):
            // A same-origin POST sends Origin without switching to a CORS response.
            request.setValue(origin.serialized, forHTTPHeaderField: "Origin")
            if let body {
                request.httpBody = body
                if !body.isEmpty, request.value(forHTTPHeaderField: "Content-Type") == nil {
                    // URLSession otherwise labels nonempty untyped bytes as
                    // application/x-www-form-urlencoded. It sends an empty
                    // field on the wire when no media type was specified.
                    request.setValue("", forHTTPHeaderField: "Content-Type")
                }
            }
        }
    }

    mutating func convertToGET() {
        method = .get
        headers.stripBodyHeaders()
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
