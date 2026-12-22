import Foundation

/// The host and port serialized by Location and the HTTP Origin field.
package struct HTTPOrigin: Equatable, Sendable {
    // Fetch §2.9. Block these ports before any script request or WebSocket upgrade.
    private static let blockedPorts: Set<Int> = [
        0, 1, 7, 9, 11, 13, 15, 17, 19, 20, 21, 22, 23, 25, 37, 42, 43, 53, 69, 77, 79, 87, 95,
        101, 102, 103, 104, 109, 110, 111, 113, 115, 117, 119, 123, 135, 137, 139, 143, 161, 179, 389,
        427, 465, 512, 513, 514, 515, 526, 530, 531, 532, 540, 548, 554, 556, 563, 587, 601, 636,
        989, 990, 993, 995, 1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061, 6000, 6566,
        6665, 6666, 6667, 6668, 6669, 6679, 6697, 10080,
    ]

    var hasBlockedPort: Bool { Self.blockedPorts.contains(effectivePort) }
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

/// A validated Fetch method with an optional buffered body.
package struct FetchMethod: Sendable, Equatable {
    package static let get = FetchMethod("GET")!
    package static let head = FetchMethod("HEAD")!
    package static func post(_ body: Data?) -> FetchMethod { FetchMethod("POST", body: body)! }

    package let name: String
    let body: Data?
    package var allowsBody: Bool { name != "GET" && name != "HEAD" }

    package static func normalized(_ name: String) -> String? {
        let upper = name.uppercased()
        guard FetchHeader.isToken(name), !["CONNECT", "TRACE", "TRACK"].contains(upper) else { return nil }
        return ["DELETE", "GET", "HEAD", "OPTIONS", "POST", "PUT"].contains(upper) ? upper : name
    }

    package init?(_ name: String, body: Data? = nil) {
        guard let normalized = Self.normalized(name) else { return nil }
        self.name = normalized
        self.body = body
        guard body == nil || allowsBody else { return nil }
    }
}

/// Cache modes supported by the HTTP transport.
package enum FetchCacheMode: String, Sendable {
    case `default`
    case noStore = "no-store"
    case reload
    case noCache = "no-cache"
    case forceCache = "force-cache"
    case onlyIfCached = "only-if-cached"

    /// Fetch §4.6 applies cache directives after preflight on every hop.
    /// Author-specified headers take precedence.
    fileprivate func apply(to request: inout URLRequest) {
        switch self {
        case .default:
            break
        case .noStore, .reload:
            request.cachePolicy = .reloadIgnoringLocalCacheData
            for name in ["Pragma", "Cache-Control"] where request.value(forHTTPHeaderField: name) == nil {
                request.setValue("no-cache", forHTTPHeaderField: name)
            }
        case .noCache:
            request.cachePolicy = .reloadRevalidatingCacheData
            if request.value(forHTTPHeaderField: "Cache-Control") == nil {
                request.setValue("max-age=0", forHTTPHeaderField: "Cache-Control")
            }
        case .forceCache:
            request.cachePolicy = .returnCacheDataElseLoad
        case .onlyIfCached:
            request.cachePolicy = .returnCacheDataDontLoad
        }
    }
}

package enum ScriptFetchMode: String, Sendable {
    case cors
    case noCORS = "no-cors"
    case sameOrigin = "same-origin"
}

struct FetchMetadata {
    let mode: ScriptFetchMode
    let site: String

    func apply(to request: inout URLRequest) {
        request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        request.setValue(mode.rawValue, forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue(site, forHTTPHeaderField: "Sec-Fetch-Site")
    }
}

/// Tracks the Fetch redirect chain separately from the site used for cookies.
struct ScriptRequest {
    private(set) var method: FetchMethod
    private var headers: AuthorRequestHeaders
    let origin: HTTPOrigin
    let credentials: ScriptCredentials
    let cacheMode: FetchCacheMode
    private let fetchMode: ScriptFetchMode?
    private var noCORS: Bool { fetchMode == .noCORS }
    var isOpaque: Bool { noCORS && originHeader != nil }
    private let topLevel: URL
    private var previous: HTTPOrigin?
    private(set) var originHeader: String?

    init(
        documentURL: URL,
        topLevel: URL? = nil,
        opaqueOrigin: Bool = false,
        credentials: ScriptCredentials,
        cacheMode: FetchCacheMode = .default,
        fetchMode: ScriptFetchMode? = nil,
        method: FetchMethod = .get,
        headers: AuthorRequestHeaders = .init()
    ) throws {
        guard fetchMode != .noCORS || (Self.isSafelisted(method.name) && headers.isCORSSafelisted) else {
            throw BrowserSessionError.policyRejected
        }
        self.fetchMode = fetchMode
        self.topLevel = topLevel ?? documentURL
        self.method = method
        self.headers = headers
        guard let origin = HTTPOrigin(documentURL) else { throw BrowserSessionError.policyRejected }
        self.origin = origin
        // An opaque origin is cross-origin with every target.
        if opaqueOrigin { originHeader = "null" }
        self.credentials = credentials
        self.cacheMode = cacheMode
    }

    mutating func prepare(for url: URL) throws -> CORSPreflight? {
        guard url.user == nil, url.password == nil, let target = HTTPOrigin(url), !target.hasBlockedPort
        else {
            throw BrowserSessionError.policyRejected
        }
        if let previous, previous != target { headers.stripAuthorization() }
        if let previous, previous != origin, previous != target {
            // Once a cross-origin redirect taints the request, returning to
            // the document's origin cannot restore basic response access.
            originHeader = "null"
        } else if target != origin, originHeader == nil {
            originHeader = origin.serialized
        }
        previous = target

        guard !noCORS, let originHeader else { return nil }
        let names = headers.corsUnsafeNames
        guard !names.isEmpty || !Self.isSafelisted(method.name) else { return nil }
        return CORSPreflight(
            key: .init(
                topLevelSite: schemefulSite(topLevel),
                client: origin.serialized,
                origin: originHeader,
                url: url
            ),
            method: method.name,
            headers: names,
            includeCredentials: credentials == .include
        )
    }

    /// Fetch Metadata uses the least trusted relationship in the entire URL list.
    /// Both redirect flags include the current hop once prepare(for:) has run.
    func metadata(for url: URL, crossedSite: Bool) -> FetchMetadata? {
        guard let fetchMode, url.scheme?.lowercased() == "https" || url.isLoopbackAddress else {
            return nil
        }
        let site = crossedSite ? "cross-site" : (originHeader == nil ? "same-origin" : "same-site")
        return FetchMetadata(mode: fetchMode, site: site)
    }

    static func isSafelisted(_ method: String) -> Bool {
        method == "GET" || method == "HEAD" || method == "POST"
    }

    func apply(to request: inout URLRequest, referrerPolicy: ReferrerPolicy) {
        request.httpMethod = method.name
        headers.apply(to: &request)
        if fetchMode != nil, request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("*/*", forHTTPHeaderField: "Accept")
        }
        cacheMode.apply(to: &request)
        if method.allowsBody {
            var header = originHeader ?? origin.serialized
            if noCORS, let previous, header != "null" {
                header = referrerPolicy.originHeader(from: origin, to: previous)
            }
            request.setValue(header, forHTTPHeaderField: "Origin")
            if let body = method.body {
                request.httpBody = body
                if method.name == "POST", !body.isEmpty,
                    request.value(forHTTPHeaderField: "Content-Type") == nil
                {
                    // URLSession otherwise labels untyped POST bytes as
                    // application/x-www-form-urlencoded. It sends an empty
                    // field on the wire when no media type was specified.
                    request.setValue("", forHTTPHeaderField: "Content-Type")
                }
            }
        } else if !noCORS, let originHeader {
            request.setValue(originHeader, forHTTPHeaderField: "Origin")
        }
    }

    mutating func convertToGET() {
        method = .get
        headers.stripBodyHeaders()
    }

    var sendsCredentials: Bool {
        credentials == .include || (credentials == .sameOrigin && originHeader == nil)
    }

    func checkCORS(_ fields: [String: [String]]) throws {
        guard let originHeader else { return }
        func singleValue(_ name: String) -> String? {
            guard let values = fields[name], values.count == 1 else { return nil }
            return values[0].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        }
        let allowed = singleValue("access-control-allow-origin")
        guard allowed == originHeader || (credentials != .include && allowed == "*"),
            credentials != .include || singleValue("access-control-allow-credentials") == "true"
        else { throw BrowserSessionError.corsRejected }
    }

    /// Input names are normalized and cookie fields have already been removed.
    func exposedHeaders(_ fields: [String: [String]]) throws -> [String: [String]] {
        if isOpaque { return [:] }
        guard originHeader != nil else { return fields }
        try checkCORS(fields)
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
