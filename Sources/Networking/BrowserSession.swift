import Foundation

public struct Response: Sendable {
    public let data: Data
    public let url: URL
    public let status: Int
    public let mimeType: String?

    public init(data: Data, url: URL, status: Int, mimeType: String?) {
        self.data = data
        self.url = url
        self.status = status
        self.mimeType = mimeType
    }
}

public enum BrowserSessionError: Error, Sendable, Equatable {
    case unsupportedScheme(String?)
    case nonHTTPResponse(URL?)
    case tooManyRedirects
    case responseTooLarge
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
        copied.timeoutIntervalForRequest = min(copied.timeoutIntervalForRequest, 30)
        copied.timeoutIntervalForResource = min(copied.timeoutIntervalForResource, 120)
        session = URLSession(configuration: copied, delegate: RedirectBlocker(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// Fetches HTTP(S), applying cookies to each redirect hop.
    /// An absent `topLevel` represents a top-level navigation for SameSite.
    public func fetch(_ url: URL, topLevel: URL? = nil) async throws -> Response {
        guard url.isHTTP else { throw BrowserSessionError.unsupportedScheme(url.scheme) }
        var current = url
        var redirects = 0
        while true {
            var request = URLRequest(url: current)
            request.httpShouldHandleCookies = false
            if let header = cookieStore.requestHeader(for: current, topLevel: topLevel) {
                request.setValue(header, forHTTPHeaderField: "Cookie")
            }
            let (data, response) = try await session.data(for: request)
            guard data.count <= Self.maximumResponseBytes else { throw BrowserSessionError.responseTooLarge }
            guard let http = response as? HTTPURLResponse else {
                throw BrowserSessionError.nonHTTPResponse(response.url)
            }
            cookieStore.receive(http, for: current)
            guard let redirected = redirectURL(from: http, relativeTo: current) else {
                return Response(data: data, url: http.url ?? current, status: http.statusCode, mimeType: http.mimeType)
            }
            redirects += 1
            guard redirects <= Self.maximumRedirects else { throw BrowserSessionError.tooManyRedirects }
            guard redirected.isHTTP else { throw BrowserSessionError.unsupportedScheme(redirected.scheme) }
            current = redirected
        }
    }

    public func documentCookie(for url: URL) -> String {
        cookieStore.documentCookie(for: url)
    }

    /// Applies a `document.cookie` assignment. `HttpOnly` assignments are ignored.
    public func setDocumentCookie(_ value: String, for url: URL) {
        cookieStore.set(value, for: url, from: .script)
    }

    private func redirectURL(from response: HTTPURLResponse, relativeTo url: URL) -> URL? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let location = response.value(forHTTPHeaderField: "Location")
        else { return nil }
        return URL(string: location, relativeTo: url)?.absoluteURL
    }
}

private final class RedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private extension URL {
    var isHTTP: Bool { ["http", "https"].contains(scheme?.lowercased() ?? "") }
}

private enum CookieSource { case network, script }
private enum SameSite: Sendable, Equatable { case strict, lax, none }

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

    func matches(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), domainMatches(host, domain),
              !hostOnly || host == domain,
              pathMatches(url.path.isEmpty ? "/" : url.path, path),
              !secure || url.scheme?.lowercased() == "https"
        else { return false }
        return true
    }
}

private struct CookieStore: Sendable {
    private static let maximumCookieBytes = 4_096
    private static let maximumCookiesPerDomain = 180
    private static let maximumCookies = 3_000
    private var entries: [Cookie] = []
    private var nextCreationOrder: UInt64 = 0

    mutating func receive(_ response: HTTPURLResponse, for url: URL) {
        setCookieHeaders(in: response).forEach { set($0, for: url, from: .network) }
    }

    mutating func set(_ raw: String, for url: URL, from source: CookieSource) {
        removeExpired()
        guard url.isHTTP, raw.utf8.count <= Self.maximumCookieBytes,
              let parsed = ParsedCookie(raw), let host = url.host?.lowercased()
        else { return }
        let domain: String
        let hostOnly: Bool
        if let requested = parsed.domain?.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased(), !requested.isEmpty {
            guard domainMatches(host, requested) else { return }
            domain = requested
            hostOnly = false
        } else {
            domain = host
            hostOnly = true
        }
        let path = parsed.path.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? defaultPath(for: url)
        guard !parsed.secure || url.scheme?.lowercased() == "https" else { return }
        guard parsed.sameSite != .none || parsed.secure else { return }
        guard source != .script || !parsed.httpOnly else { return }
        let expiry = parsed.maxAge.map { $0 <= 0 ? Date.distantPast : Date.now.addingTimeInterval(TimeInterval($0)) } ?? parsed.expires
        let existing = entries.firstIndex { $0.name == parsed.name && $0.domain == domain && $0.path == path }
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
        entries.append(Cookie(name: parsed.name, value: parsed.value, domain: domain, hostOnly: hostOnly, path: path, expires: expiry, secure: parsed.secure, httpOnly: parsed.httpOnly, sameSite: parsed.sameSite, creationOrder: creationOrder))
        enforceLimits(for: domain)
    }

    mutating func requestHeader(for url: URL, topLevel: URL?) -> String? {
        removeExpired()
        let applicable = entries.filter { $0.matches(url) && sameSiteAllows($0, url, topLevel) }.sorted {
            $0.path.count == $1.path.count ? $0.creationOrder < $1.creationOrder : $0.path.count > $1.path.count
        }
        guard !applicable.isEmpty else { return nil }
        return applicable.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    mutating func documentCookie(for url: URL) -> String {
        removeExpired()
        return entries.filter { $0.matches(url) && !$0.httpOnly }.sorted { $0.creationOrder < $1.creationOrder }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    private mutating func removeExpired() { entries.removeAll { $0.expired() } }

    private mutating func enforceLimits(for domain: String) {
        while entries.filter({ $0.domain == domain }).count > Self.maximumCookiesPerDomain,
              let oldest = entries.indices.filter({ entries[$0].domain == domain }).min(by: { entries[$0].creationOrder < entries[$1].creationOrder }) {
            entries.remove(at: oldest)
        }
        while entries.count > Self.maximumCookies,
              let oldest = entries.indices.min(by: { entries[$0].creationOrder < entries[$1].creationOrder }) {
            entries.remove(at: oldest)
        }
    }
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

    init?(_ raw: String) {
        let parts = raw.split(separator: ";", omittingEmptySubsequences: false)
        guard let first = parts.first, let equal = first.firstIndex(of: "=") else { return nil }
        let name = first[..<equal].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains(where: { $0.isWhitespace || $0 == ";" || $0 == "," || $0 == "=" }) else { return nil }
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
                sameSite = switch attribute.lowercased() {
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
    host == domain || host.hasSuffix("." + domain)
}

private func pathMatches(_ requested: String, _ cookie: String) -> Bool {
    if requested == cookie { return true }
    guard requested.hasPrefix(cookie) else { return false }
    return cookie.hasSuffix("/") || requested.dropFirst(cookie.count).first == "/"
}

private func defaultPath(for url: URL) -> String {
    let path = url.path
    guard path.hasPrefix("/"), path.count > 1, let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
    return String(path[..<slash])
}

private func sameSiteAllows(_ cookie: Cookie, _ url: URL, _ topLevel: URL?) -> Bool {
    guard let topLevel else { return true }
    let sameSite = schemefulSite(url) == schemefulSite(topLevel)
    switch cookie.sameSite {
    case .none: return true
    case .strict, .lax: return sameSite
    }
}

/// A conservative site key until the URL layer owns a pinned PSL snapshot.
/// Unknown suffixes are withheld across sites rather than widened.
private func schemefulSite(_ url: URL) -> String? {
    guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
    let labels = host.split(separator: ".")
    let domain = labels.count >= 2 ? labels.suffix(2).joined(separator: ".") : host
    return scheme + "://" + domain
}

private func parseHTTPDate(_ text: String) -> Date? {
    for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        if let date = formatter.date(from: text) { return date }
    }
    return nil
}

private func setCookieHeaders(in response: HTTPURLResponse) -> [String] {
    response.allHeaderFields.reduce(into: [String]()) { result, item in
        guard String(describing: item.key).caseInsensitiveCompare("Set-Cookie") == .orderedSame else { return }
        if let values = item.value as? [String] {
            result.append(contentsOf: values.flatMap(splitCombinedSetCookie))
        } else {
            result.append(contentsOf: splitCombinedSetCookie(String(describing: item.value)))
        }
    }
}

/// A proxy may combine headers. A comma separates cookies only when it starts
/// another `name=value`; this preserves the comma within an Expires date.
private func splitCombinedSetCookie(_ text: String) -> [String] {
    var result: [String] = []
    var start = text.startIndex
    var index = text.startIndex
    while index < text.endIndex {
        guard text[index] == "," else { index = text.index(after: index); continue }
        var next = text.index(after: index)
        while next < text.endIndex && text[next].isWhitespace { next = text.index(after: next) }
        let end = text[next...].firstIndex(where: { $0 == ";" || $0 == "," }) ?? text.endIndex
        guard text[next..<end].contains("=") else { index = text.index(after: index); continue }
        result.append(String(text[start..<index]).trimmingCharacters(in: .whitespaces))
        start = next
        index = next
    }
    result.append(String(text[start...]).trimmingCharacters(in: .whitespaces))
    return result.filter { !$0.isEmpty }
}
