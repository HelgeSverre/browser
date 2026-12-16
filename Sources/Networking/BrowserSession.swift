import Foundation

/// The SameSite result of the request that committed the active document.
/// It can be carried into a user-interface reload without retaining an
/// initiating URL that no longer describes the request chain.
public enum NavigationContext: Sendable, Equatable {
    case sameSite
    case crossSite
}

/// Why a document navigation is being loaded.
public enum NavigationSource: Sendable, Equatable {
    case direct
    case initiatedBy(URL)
    case userReload(NavigationContext)
    case scriptReload
}

/// Controls the `Referer` header attached to a request.
public enum ReferrerPolicy: String, Sendable, Equatable {
    case noReferrer = "no-referrer"
    case noReferrerWhenDowngrade = "no-referrer-when-downgrade"
    case sameOrigin = "same-origin"
    case origin
    case strictOrigin = "strict-origin"
    case originWhenCrossOrigin = "origin-when-cross-origin"
    case strictOriginWhenCrossOrigin = "strict-origin-when-cross-origin"
    case unsafeURL = "unsafe-url"

    fileprivate static let `default`: Self = .strictOriginWhenCrossOrigin

    fileprivate static func responsePolicy(from headers: [String: [String]]) -> Self? {
        headers["referrer-policy", default: []]
            .flatMap { $0.split(separator: ",") }
            .flatMap { $0.split(whereSeparator: { $0.isWhitespace }) }
            .compactMap { Self(rawValue: String($0).lowercased()) }
            .last
    }

    fileprivate func header(from source: URL?, to destination: URL) -> String? {
        guard let source, source.isHTTP, destination.isHTTP else { return nil }
        let sameOrigin = HTTPOrigin(source) == HTTPOrigin(destination)
        let downgrade = source.scheme?.lowercased() == "https" && destination.scheme?.lowercased() == "http"
        switch self {
        case .noReferrer: return nil
        case .noReferrerWhenDowngrade: return downgrade ? nil : source.strippedReferrer
        case .sameOrigin: return sameOrigin ? source.strippedReferrer : nil
        case .origin: return source.referrerOrigin
        case .strictOrigin: return downgrade ? nil : source.referrerOrigin
        case .originWhenCrossOrigin:
            return sameOrigin ? source.strippedReferrer : source.referrerOrigin
        case .strictOriginWhenCrossOrigin:
            return sameOrigin ? source.strippedReferrer : (downgrade ? nil : source.referrerOrigin)
        case .unsafeURL: return source.strippedReferrer
        }
    }
}

public struct Response: Sendable {
    public let data: Data
    public let url: URL
    public let status: Int
    public let mimeType: String?
    public let navigationContext: NavigationContext
    package fileprivate(set) var redirected = false
    package fileprivate(set) var crossedOrigin = false
    package fileprivate(set) var isCORS = false
    package fileprivate(set) var headers: [String: [String]]

    public init(
        data: Data,
        url: URL,
        status: Int,
        mimeType: String?,
        headers: [String: [String]] = [:],
        navigationContext: NavigationContext = .sameSite
    ) {
        self.data = data
        self.url = url
        self.status = status
        self.mimeType = mimeType
        self.headers = headers.reduce(into: [:]) { fields, entry in
            fields[entry.key.lowercased(), default: []].append(contentsOf: entry.value)
        }
        self.navigationContext = navigationContext
    }

    /// HTTP field names are case-insensitive.
    public func headerValues(for field: String) -> [String] {
        headers[field.lowercased()] ?? []
    }
}

/// The embedder decides which requests may leave and which responses may
/// continue through the redirect chain, independently of cookie processing.
public struct ResourceRequestPolicy: Sendable {
    private let allowsURL: @Sendable (URL) -> Bool
    private let allowsResponse: @Sendable (Response) -> Bool

    public init(_ allowsURL: @escaping @Sendable (URL) -> Bool) {
        self.init(checkRequest: allowsURL, checkResponse: { _ in true })
    }

    public init(
        checkRequest: @escaping @Sendable (URL) -> Bool,
        checkResponse: @escaping @Sendable (Response) -> Bool
    ) {
        allowsURL = checkRequest
        allowsResponse = checkResponse
    }

    public func allows(_ url: URL) -> Bool { allowsURL(url) }
    public func allows(_ response: Response) -> Bool { allowsResponse(response) }
}

public enum BrowserSessionError: Error, Sendable, Equatable {
    case unsupportedScheme(String?)
    case nonHTTPResponse(URL?)
    case tooManyRedirects
    case mixedContent
    case policyRejected
    case responseTooLarge
    case corsRejected
}

/// Controls whether a script-initiated read may send and receive cookies.
public enum ScriptCredentials: String, Sendable {
    case omit
    case sameOrigin = "same-origin"
    case include
}

/// A value snapshot for a document's synchronous `document.cookie` bridge.
///
/// `set(_:)` applies the exact parser and policy used by `BrowserSession` to
/// the snapshot. The JavaScript host can replay each raw assignment to its
/// session after script execution commits.
public struct CookieView: Sendable {
    public private(set) var value: String
    private let url: URL
    private var store: CookieStore

    fileprivate init(store: inout CookieStore, url: URL) {
        self.url = url
        value = store.documentCookie(for: url)
        self.store = store
    }

    public mutating func set(_ value: String) {
        store.set(value, for: url, from: .script)
        self.value = store.documentCookie(for: url)
    }
}

/// One isolated browsing context. System networking provides DNS, HTTP and TLS.
/// Cookie policy remains local to this context, rather than using Foundation's
/// shared cookie store.
public actor BrowserSession {
    private static let maximumRedirects = 20
    private static let maximumResponseBytes = 20 * 1_024 * 1_024
    private let session: URLSession
    private var cookieStore = CookieStore()

    public init() {
        self.init(configuration: .ephemeral)
    }

    /// Allows an isolated `URLProtocol` in tests and host applications.
    public init(configuration: URLSessionConfiguration) {
        let copied = configuration.copy() as! URLSessionConfiguration
        copied.httpShouldSetCookies = false
        copied.httpCookieStorage = nil
        copied.urlCredentialStorage = nil
        copied.timeoutIntervalForRequest = min(copied.timeoutIntervalForRequest, 30)
        copied.timeoutIntervalForResource = min(copied.timeoutIntervalForResource, 120)
        session = URLSession(configuration: copied)
    }

    deinit { session.invalidateAndCancel() }

    /// Fetches HTTP(S), applying cookies to each redirect hop.
    ///
    /// An absent `topLevel` represents a top-level navigation. A supplied
    /// top-level URL describes a subresource's site for cookies and prevents
    /// an HTTPS document from loading an HTTP subresource at any hop.
    public func fetch(
        _ url: URL,
        topLevel: URL? = nil,
        requestPolicy: ResourceRequestPolicy? = nil,
        referrer: URL? = nil,
        referrerPolicy: ReferrerPolicy = .strictOriginWhenCrossOrigin,
        secureContext: URL? = nil
    ) async throws -> Response {
        try await request(
            url,
            site: topLevel ?? url,
            secureContext: secureContext ?? topLevel,
            initialContext: .sameSite,
            kind: topLevel == nil ? .navigation : .subresource,
            requestPolicy: requestPolicy,
            referrer: referrer,
            referrerPolicy: referrerPolicy
        )
    }

    /// Loads a top-level document with the request context established by its source.
    public func navigate(
        to url: URL,
        source: NavigationSource = .direct,
        requestPolicy: ResourceRequestPolicy? = nil
    ) async throws -> Response {
        let provenance: (site: URL?, context: CookieContext) =
            switch source {
            case .direct, .scriptReload, .userReload(.sameSite): (url, .sameSite)
            case .initiatedBy(let initiator): (initiator, .sameSite)
            case .userReload(.crossSite): (nil, .crossSiteNavigation)
            }
        return try await request(
            url,
            site: provenance.site,
            secureContext: nil,
            initialContext: provenance.context,
            kind: .navigation,
            requestPolicy: requestPolicy
        )
    }

    /// Loads a GET for a document. This has CORS response checks at every hop
    /// and leaves navigations and parser-owned subresources on their own paths.
    public func fetchForScript(
        _ url: URL,
        from documentURL: URL,
        credentials: ScriptCredentials = .sameOrigin,
        requestPolicy: ResourceRequestPolicy? = nil
    ) async throws -> Response {
        try await request(
            url,
            site: documentURL,
            secureContext: documentURL,
            initialContext: .sameSite,
            kind: .subresource,
            requestPolicy: requestPolicy,
            script: ScriptRequest(documentURL: documentURL, credentials: credentials)
        )
    }

    private func request(
        _ url: URL,
        site: URL?,
        secureContext: URL?,
        initialContext: CookieContext,
        kind: RequestKind,
        requestPolicy: ResourceRequestPolicy?,
        script: ScriptRequest? = nil,
        referrer: URL? = nil,
        referrerPolicy: ReferrerPolicy = .default
    ) async throws -> Response {
        let cookieSite = site.flatMap(schemefulSite)
        let requiresHTTPS = kind == .subresource && secureContext?.scheme?.lowercased() == "https"
        var current = url
        var cookieContext = initialContext
        var redirects = 0
        var crossedOrigin = false
        var script = script
        var referrerPolicy = referrerPolicy
        while true {
            try Task.checkCancellation()
            guard current.isHTTP else { throw BrowserSessionError.unsupportedScheme(current.scheme) }
            try script?.prepare(for: current)
            guard !requiresHTTPS || current.scheme?.lowercased() == "https" else {
                throw BrowserSessionError.mixedContent
            }
            // Once a hop crosses sites, returning to the original site cannot
            // restore stricter cookies for the remainder of this chain.
            if cookieContext == .sameSite, cookieSite == nil || schemefulSite(current) != cookieSite {
                cookieContext = kind.crossSiteContext
            }
            guard requestPolicy?.allows(current) ?? true else { throw BrowserSessionError.policyRejected }
            let sendsCredentials = script?.sendsCredentials ?? true
            var request = URLRequest(url: current)
            request.httpShouldHandleCookies = false
            if let value = referrerPolicy.header(from: referrer, to: current) {
                request.setValue(value, forHTTPHeaderField: "Referer")
            }
            if let origin = script?.originHeader { request.setValue(origin, forHTTPHeaderField: "Origin") }
            if sendsCredentials, let header = cookieStore.requestHeader(for: current, context: cookieContext)
            {
                request.setValue(header, forHTTPHeaderField: "Cookie")
            }
            let collector = ResponseCollector(limit: Self.maximumResponseBytes)
            let (data, http) = try await collector.load(session.dataTask(with: request))
            try Task.checkCancellation()
            var fields = responseHeaders(http)
            let cookies = fields.removeValue(forKey: "set-cookie") ?? []
            fields.removeValue(forKey: "set-cookie2")
            var response = Response(
                data: data,
                url: current,
                status: http.statusCode,
                mimeType: http.mimeType,
                navigationContext: cookieContext.navigationContext
            )
            response.headers = fields
            guard requestPolicy?.allows(response) ?? true else { throw BrowserSessionError.policyRejected }
            if sendsCredentials { cookieStore.receive(cookies, for: current, context: cookieContext) }
            if let script {
                response.headers = try script.exposedHeaders(fields)
                response.isCORS = script.originHeader != nil
            }
            guard let redirected = redirectURL(from: http, relativeTo: current) else {
                response.redirected = redirects > 0
                response.crossedOrigin = crossedOrigin
                return response
            }
            if let responsePolicy = ReferrerPolicy.responsePolicy(from: fields) {
                referrerPolicy = responsePolicy
            }
            redirects += 1
            guard redirects <= Self.maximumRedirects else { throw BrowserSessionError.tooManyRedirects }
            crossedOrigin = crossedOrigin || HTTPOrigin(current) != HTTPOrigin(redirected)
            current = redirected
        }
    }

    public func documentCookie(for url: URL) -> String {
        cookieStore.documentCookie(for: url)
    }

    /// Produces a copy suitable for synchronous JavaScript host access.
    public func cookieView(for url: URL) -> CookieView {
        CookieView(store: &cookieStore, url: url)
    }

    /// Applies a `document.cookie` assignment. `HttpOnly` assignments are ignored.
    public func setDocumentCookie(_ value: String, for url: URL) {
        cookieStore.set(value, for: url, from: .script)
    }

    private func redirectURL(from response: HTTPURLResponse, relativeTo url: URL) -> URL? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
            let location = response.value(forHTTPHeaderField: "Location")
        else { return nil }
        guard let resolved = URL(string: location, relativeTo: url)?.absoluteURL else { return nil }
        guard !location.contains("#"), let fragment = url.fragment(percentEncoded: false) else {
            return resolved
        }
        var components = URLComponents(url: resolved, resolvingAgainstBaseURL: false)
        components?.fragment = fragment
        return components?.url ?? resolved
    }
}

extension URL {
    fileprivate var isHTTP: Bool { ["http", "https"].contains(scheme?.lowercased() ?? "") }

    fileprivate var strippedReferrer: String? {
        guard isHTTP, var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.user = nil
        components.password = nil
        components.fragment = nil
        return components.url?.absoluteString
    }

    fileprivate var referrerOrigin: String? {
        HTTPOrigin(self).map { $0.serialized + "/" }
    }
}

private enum RequestKind {
    case navigation
    case subresource

    var crossSiteContext: CookieContext {
        self == .navigation ? .crossSiteNavigation : .crossSiteSubresource
    }
}

private enum CookieSource: Hashable {
    case network(CookieContext)
    case script
}
private enum SameSite: Sendable, Equatable { case strict, lax, none }

private enum CookieContext: Hashable {
    case sameSite
    case crossSiteNavigation
    case crossSiteSubresource

    var navigationContext: NavigationContext {
        self == .sameSite ? .sameSite : .crossSite
    }

    func allows(_ attribute: SameSite) -> Bool {
        switch attribute {
        case .none: true
        case .strict: self == .sameSite
        case .lax: self != .crossSiteSubresource
        }
    }
}

private struct Cookie: Sendable {
    let name: String
    let value: String
    let domain: String
    let hostOnly: Bool
    let path: String
    let expires: Date?
    let secure: Bool
    let httpOnly: Bool
    let sameSite: SameSite
    let creationOrder: UInt64

    func expired(now: Date = .now) -> Bool { expires.map { $0 <= now } ?? false }

    func matches(_ lookup: CookieLookup) -> Bool {
        guard domainMatches(lookup.host, domain), !hostOnly || lookup.host == domain,
            pathMatches(lookup.path, path), !secure || lookup.secure
        else { return false }
        switch lookup.source {
        case .script: return !httpOnly
        case .network(let context): return context.allows(sameSite)
        }
    }
}

private struct CookieStore: Sendable {
    private static let maximumCookieBytes = 4_096
    private static let maximumCookiesPerDomain = 180
    private static let maximumCookies = 3_000
    private static let maximumCachedLookups = 256
    private static let maximumBytesPerLookup = 8_192
    private var entries: [Cookie] = []
    private var nextCreationOrder: UInt64 = 0
    private var lookups: [CookieLookup: CachedCookieValue] = [:]

    mutating func receive(_ fields: [String], for url: URL, context: CookieContext) {
        for field in fields {
            for cookie in splitCombinedSetCookie(field) { set(cookie, for: url, from: .network(context)) }
        }
    }

    mutating func set(_ raw: String, for url: URL, from source: CookieSource) {
        if removeExpired() { invalidateLookups() }
        guard url.isHTTP, raw.utf8.count <= Self.maximumCookieBytes,
            let parsed = ParsedCookie(raw), let host = url.host?.lowercased()
        else { return }
        let domain: String
        let hostOnly: Bool
        if let requested = parsed.domain?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased(), !requested.isEmpty
        {
            guard domainMatches(host, requested) else { return }
            if PublicSuffixRules.isPublicSuffix(requested) {
                // RFC 6265bis turns a public-suffix domain equal to the host
                // into a host-only cookie, and rejects it for child hosts.
                guard host == requested else { return }
                domain = host
                hostOnly = true
            } else {
                domain = requested
                hostOnly = false
            }
        } else {
            domain = host
            hostOnly = true
        }
        let path = parsed.path.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? defaultPath(for: url)
        let isHTTPS = url.scheme?.lowercased() == "https"
        guard !parsed.secure || isHTTPS, parsed.sameSite != .none || parsed.secure,
            parsed.acceptsPrefix(hostOnly: hostOnly, resolvedPath: path)
        else { return }

        // RFC 6265bis §5.7 compares paths in one direction. A more specific
        // insecure cookie could otherwise take precedence over a secure one.
        if !isHTTPS
            && entries.contains(where: { existing in
                existing.secure && existing.name == parsed.name
                    && (domainMatches(existing.domain, domain) || domainMatches(domain, existing.domain))
                    && pathMatches(path, existing.path)
            })
        {
            return
        }
        let existing = entries.firstIndex { $0.name == parsed.name && $0.domain == domain && $0.path == path }
        switch source {
        case .script:
            guard !parsed.httpOnly else { return }
            if let existing, entries[existing].httpOnly { return }
        case .network(.crossSiteSubresource):
            guard parsed.sameSite == .none else { return }
        case .network:
            break
        }
        let expiry =
            parsed.maxAge.map { $0 <= 0 ? Date.distantPast : Date.now.addingTimeInterval(TimeInterval($0)) }
            ?? parsed.expires
        invalidateLookups()
        if expiry.map({ $0 <= .now }) == true {
            if let existing { entries.remove(at: existing) }
            return
        }
        let creationOrder: UInt64
        if let existing {
            creationOrder = entries[existing].creationOrder
            entries.remove(at: existing)
        } else {
            creationOrder = nextCreationOrder
            nextCreationOrder &+= 1
        }
        entries.append(
            Cookie(
                name: parsed.name,
                value: parsed.value,
                domain: domain,
                hostOnly: hostOnly,
                path: path,
                expires: expiry,
                secure: parsed.secure,
                httpOnly: parsed.httpOnly,
                sameSite: parsed.sameSite,
                creationOrder: creationOrder
            )
        )
        enforceLimits(for: domain)
    }

    mutating func requestHeader(for url: URL, context: CookieContext) -> String? {
        let value = lookup(for: url, source: .network(context))
        return value.isEmpty ? nil : value
    }

    mutating func documentCookie(for url: URL) -> String {
        lookup(for: url, source: .script)
    }

    private mutating func lookup(for url: URL, source: CookieSource) -> String {
        guard !entries.isEmpty, let key = CookieLookup(url: url, source: source) else { return "" }
        let now = Date.now
        if let cached = lookups[key], cached.isValid(at: now) { return cached.value }
        if removeExpired(now) { invalidateLookups() }
        let applicable = entries.filter { $0.matches(key) }.sorted {
            if source == .script || $0.path.count == $1.path.count {
                return $0.creationOrder < $1.creationOrder
            }
            return $0.path.count > $1.path.count
        }
        let value = applicable.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        guard key.host.utf8.count + key.path.utf8.count + value.utf8.count <= Self.maximumBytesPerLookup
        else { return value }
        if lookups.count >= Self.maximumCachedLookups { invalidateLookups() }
        lookups[key] = CachedCookieValue(value: value, expires: applicable.lazy.compactMap(\.expires).min())
        return value
    }

    private mutating func removeExpired(_ now: Date = .now) -> Bool {
        let oldCount = entries.count
        entries.removeAll { $0.expired(now: now) }
        return entries.count != oldCount
    }

    private mutating func invalidateLookups() { lookups.removeAll(keepingCapacity: true) }

    private mutating func enforceLimits(for domain: String) {
        while entries.filter({ $0.domain == domain }).count > Self.maximumCookiesPerDomain,
            let oldest = entries.indices.filter({ entries[$0].domain == domain }).min(by: {
                entries[$0].creationOrder < entries[$1].creationOrder
            })
        {
            entries.remove(at: oldest)
        }
        while entries.count > Self.maximumCookies,
            let oldest = entries.indices.min(by: { entries[$0].creationOrder < entries[$1].creationOrder })
        {
            entries.remove(at: oldest)
        }
    }
}

private struct CookieLookup: Hashable {
    let secure: Bool
    let host: String
    let path: String
    let source: CookieSource

    init?(url: URL, source: CookieSource) {
        guard url.isHTTP, let host = url.host else { return nil }
        secure = url.scheme?.lowercased() == "https"
        self.host = host.lowercased()
        let path = url.path
        self.path = path.isEmpty ? "/" : path
        self.source = source
    }
}

private struct CachedCookieValue: Sendable {
    let value: String
    let expires: Date?

    func isValid(at now: Date) -> Bool { expires.map { $0 > now } ?? true }
}

private struct ParsedCookie {
    let name: String
    let value: String
    var domain: String?
    var path: String?
    var expires: Date?
    var maxAge: Int64?
    var secure = false
    var httpOnly = false
    var sameSite: SameSite = .lax

    func acceptsPrefix(hostOnly: Bool, resolvedPath: String) -> Bool {
        let prefix = name.lowercased()
        let host = prefix.hasPrefix("__host-")
        let http = prefix.hasPrefix("__http-") || prefix.hasPrefix("__host-http-")
        guard host || http || prefix.hasPrefix("__secure-") else { return true }
        // Script writes may never set HttpOnly, including prefixed cookies.
        return secure && (!http || httpOnly) && (!host || (hostOnly && path != nil && resolvedPath == "/"))
    }

    init?(_ raw: String) {
        let parts = raw.split(separator: ";", omittingEmptySubsequences: false)
        guard let first = parts.first, let equal = first.firstIndex(of: "=") else { return nil }
        let name = first[..<equal].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains(where: { $0.isWhitespace || $0 == ";" || $0 == "," || $0 == "=" })
        else { return nil }
        self.name = name
        value = String(first[first.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
        for part in parts.dropFirst() {
            let text = part.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            let pair = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            let attribute = pair.count == 2 ? String(pair[1]).trimmingCharacters(in: .whitespaces) : ""
            switch key {
            case "domain": domain = attribute
            case "path": path = attribute
            case "expires": expires = parseHTTPDate(attribute)
            case "max-age": maxAge = Int64(attribute)
            case "secure": secure = true
            case "httponly": httpOnly = true
            case "samesite":
                sameSite =
                    switch attribute.lowercased() {
                    case "strict": .strict
                    case "none": .none
                    default: .lax
                    }
            default: continue
            }
        }
    }
}

private func domainMatches(_ host: String, _ domain: String) -> Bool {
    host == domain || (!isIPAddress(host) && host.hasSuffix("." + domain))
}

private func pathMatches(_ requested: String, _ cookie: String) -> Bool {
    if requested == cookie { return true }
    guard requested.hasPrefix(cookie) else { return false }
    return cookie.hasSuffix("/") || requested.dropFirst(cookie.count).first == "/"
}

private func defaultPath(for url: URL) -> String {
    let path = url.path
    guard path.hasPrefix("/"), path.count > 1, let slash = path.lastIndex(of: "/"), slash != path.startIndex
    else { return "/" }
    return String(path[..<slash])
}

private func schemefulSite(_ url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), let domain = url.siteDomain else { return nil }
    return scheme + "://" + domain
}

extension URL {
    /// The schemeless site used by Fetch's cross-origin resource policy.
    /// Cookie checks additionally require a matching scheme.
    package var siteDomain: String? {
        guard let host = host?.lowercased(), !host.isEmpty else { return nil }
        return PublicSuffixRules.registrableDomain(for: host) ?? host
    }
}

private func isIPAddress(_ host: String) -> Bool {
    if host.contains(":") { return true }
    let components = host.split(separator: ".", omittingEmptySubsequences: false)
    return components.count == 4 && components.allSatisfy { UInt8($0) != nil }
}

extension PublicSuffixRules {
    fileprivate static func isPublicSuffix(_ domain: String) -> Bool {
        publicSuffix(for: domain) == domain.lowercased()
    }

    fileprivate static func registrableDomain(for host: String) -> String? {
        guard !isIPAddress(host), let suffix = publicSuffix(for: host) else { return nil }
        let labels = host.split(separator: ".")
        let suffixLabels = suffix.split(separator: ".").count
        guard labels.count > suffixLabels else { return nil }
        return labels.suffix(suffixLabels + 1).joined(separator: ".")
    }

    fileprivate static func publicSuffix(for host: String) -> String? {
        let labels = host.lowercased().split(separator: ".")
        guard !labels.isEmpty, !isIPAddress(host) else { return nil }

        for index in labels.indices {
            let candidate = labels[index...].joined(separator: ".")
            if exception.contains(candidate) {
                return labels[(index + 1)...].joined(separator: ".")
            }
        }

        var ruleLength = 1  // The prevailing rule is '*'.
        for index in labels.indices {
            let candidate = labels[index...].joined(separator: ".")
            if exact.contains(candidate) {
                ruleLength = max(ruleLength, labels.distance(from: index, to: labels.endIndex))
            }
            if index != labels.startIndex, wildcard.contains(candidate) {
                ruleLength = max(ruleLength, labels.distance(from: index, to: labels.endIndex) + 1)
            }
        }
        return labels.suffix(ruleLength).joined(separator: ".")
    }
}

private func parseHTTPDate(_ text: String) -> Date? {
    for format in [
        "EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy",
    ] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        if let date = formatter.date(from: text) { return date }
    }
    return nil
}

private func responseHeaders(_ response: HTTPURLResponse) -> [String: [String]] {
    response.allHeaderFields.reduce(into: [:]) { headers, field in
        let name = String(describing: field.key).lowercased()
        let values = field.value as? [String] ?? [String(describing: field.value)]
        headers[name, default: []].append(contentsOf: values)
    }
}

/// A proxy may combine headers. A comma separates cookies only when it starts
/// another `name=value`; this preserves the comma within an Expires date.
private func splitCombinedSetCookie(_ text: String) -> [String] {
    var result: [String] = []
    var start = text.startIndex
    var index = text.startIndex
    while index < text.endIndex {
        guard text[index] == "," else {
            index = text.index(after: index)
            continue
        }
        var next = text.index(after: index)
        while next < text.endIndex && text[next].isWhitespace { next = text.index(after: next) }
        let end = text[next...].firstIndex(where: { $0 == ";" || $0 == "," }) ?? text.endIndex
        guard text[next..<end].contains("=") else {
            index = text.index(after: index)
            continue
        }
        result.append(String(text[start..<index]).trimmingCharacters(in: .whitespaces))
        start = next
        index = next
    }
    result.append(String(text[start...]).trimmingCharacters(in: .whitespaces))
    return result.filter { !$0.isEmpty }
}
