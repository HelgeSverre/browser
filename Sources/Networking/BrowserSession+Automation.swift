import Foundation

/// A cookie snapshot exposed to automation hosts for inspection and mutation.
package struct SessionCookie: Sendable, Equatable {
    package var name: String
    package var value: String
    package var domain: String
    package var path: String
    package var expires: Date?
    package var httpOnly: Bool
    package var secure: Bool
    package var sameSite: String
    package var hostOnly: Bool

    package init(
        name: String,
        value: String,
        domain: String,
        path: String = "/",
        expires: Date? = nil,
        httpOnly: Bool = false,
        secure: Bool = false,
        sameSite: String = "Lax",
        hostOnly: Bool = true
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.httpOnly = httpOnly
        self.secure = secure
        self.sameSite = sameSite
        self.hostOnly = hostOnly
    }
}

/// Per-session network emulation and interception overrides controlled by automation.
struct SessionAutomationControls: Sendable {
    var extraHTTPHeaders: [String: String] = [:]
    var cacheDisabled = false
    var offline = false
    var blockedURLPatterns: [String] = []
    var userAgentOverride: String?

    func isBlocked(_ url: URL) -> Bool {
        guard !blockedURLPatterns.isEmpty else { return false }
        let address = url.absoluteString
        return blockedURLPatterns.contains { pattern in
            Self.matches(address, pattern: pattern)
        }
    }

    /// Matches a URL string against a simple wildcard pattern (`*` matches zero or more characters).
    /// Patterns without `*` perform a substring match for convenience with CDP `Network.setBlockedURLs`.
    static func matches(_ text: String, pattern: String) -> Bool {
        guard !pattern.isEmpty else { return false }
        if !pattern.contains("*") {
            return text.contains(pattern)
        }
        let s = Array(text)
        let p = Array(pattern)
        var si = 0
        var pi = 0
        var starIdx = -1
        var matchIdx = 0
        while si < s.count {
            if pi < p.count && p[pi] == s[si] {
                si += 1
                pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = si
                pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1
                matchIdx += 1
                si = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

extension SameSite {
    fileprivate var automationName: String {
        switch self {
        case .strict: "Strict"
        case .lax: "Lax"
        case .none: "None"
        }
    }

    fileprivate init(automationName: String?) {
        switch automationName?.lowercased() {
        case "strict": self = .strict
        case "none": self = .none
        default: self = .lax
        }
    }
}

extension Cookie {
    fileprivate var sessionCookie: SessionCookie {
        SessionCookie(
            name: name,
            value: value,
            domain: hostOnly ? domain : "." + domain,
            path: path,
            expires: expires,
            httpOnly: httpOnly,
            secure: secure,
            sameSite: sameSite.automationName,
            hostOnly: hostOnly
        )
    }

    fileprivate func matchesURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        let isHTTPS = url.scheme?.lowercased() == "https"
        let requestPath = url.path.isEmpty ? "/" : url.path
        return domainMatches(host, domain)
            && (!hostOnly || host == domain)
            && pathMatches(requestPath, path)
            && (!secure || isHTTPS)
    }
}

extension CookieStore {
    mutating func allCookies(matching urls: [URL]?) -> [SessionCookie] {
        if removeExpired() { lastLookup = nil }
        let matched: [Cookie]
        if let urls, !urls.isEmpty {
            matched = entries.filter { cookie in
                urls.contains { cookie.matchesURL($0) }
            }
        } else {
            matched = entries
        }
        return matched.map(\.sessionCookie)
    }

    mutating func setAutomationCookie(_ cookie: SessionCookie, url: URL?) {
        if removeExpired() { lastLookup = nil }
        let trimmedName = cookie.name.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else { return }

        let rawDomain = cookie.domain.trimmingCharacters(in: .whitespaces)
        let domain: String
        let hostOnly: Bool
        if !rawDomain.isEmpty {
            if rawDomain.hasPrefix(".") {
                domain = rawDomain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                hostOnly = false
            } else {
                domain = rawDomain.lowercased()
                hostOnly = cookie.hostOnly
            }
        } else if let host = url?.host?.lowercased(), !host.isEmpty {
            domain = host
            hostOnly = true
        } else {
            return
        }
        guard !domain.isEmpty else { return }

        let path: String
        if cookie.path.hasPrefix("/") {
            path = cookie.path
        } else if let url {
            path = defaultPath(for: url)
        } else {
            path = "/"
        }

        let existing = entries.firstIndex {
            $0.name == trimmedName && $0.domain == domain && $0.path == path
        }
        lastLookup = nil

        if let expires = cookie.expires, expires <= Date.now {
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

        let secure =
            cookie.secure || (url?.scheme?.lowercased() == "https" && cookie.sameSite.lowercased() == "none")
        entries.append(
            Cookie(
                name: trimmedName,
                value: cookie.value,
                domain: domain,
                hostOnly: hostOnly,
                path: path,
                expiryTime: cookie.expires?.timeIntervalSince1970,
                secure: secure,
                httpOnly: cookie.httpOnly,
                sameSite: SameSite(automationName: cookie.sameSite),
                partitioned: false,
                creationOrder: creationOrder
            )
        )
    }

    mutating func deleteAutomationCookies(name: String, domain: String?, path: String?, url: URL?) {
        if removeExpired() { lastLookup = nil }
        let effectiveDomain =
            domain.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
            ?? url?.host?.lowercased()
        let effectivePath = path ?? url.map { $0.path.isEmpty ? "/" : $0.path }

        let oldCount = entries.count
        entries.removeAll { cookie in
            guard cookie.name == name else { return false }
            if let effectiveDomain, !effectiveDomain.isEmpty {
                guard cookie.domain == effectiveDomain || domainMatches(effectiveDomain, cookie.domain)
                else { return false }
            }
            if let effectivePath, !effectivePath.isEmpty {
                guard cookie.path == effectivePath || pathMatches(effectivePath, cookie.path)
                else { return false }
            }
            return true
        }
        if entries.count != oldCount { lastLookup = nil }
    }

    mutating func clearAllCookies() {
        entries.removeAll()
        lastLookup = nil
    }
}

extension BrowserSession {
    /// Returns all unexpired cookies, optionally filtered to those applicable to any of `urls`.
    package func allCookies(matching urls: [URL]? = nil) -> [SessionCookie] {
        cookieStore.allCookies(matching: urls)
    }

    /// Sets or replaces a cookie directly (supporting `HttpOnly`, `Secure`, `SameSite`, and expiry).
    package func setCookie(_ cookie: SessionCookie, url: URL? = nil) {
        updateCookies { $0.setAutomationCookie(cookie, url: url) }
    }

    /// Deletes cookies matching `name` and optional `domain`, `path`, and `url` filters.
    package func deleteCookies(
        name: String,
        domain: String? = nil,
        path: String? = nil,
        url: URL? = nil
    ) {
        updateCookies { $0.deleteAutomationCookies(name: name, domain: domain, path: path, url: url) }
    }

    /// Removes all cookies stored in this browsing session.
    package func clearCookies() {
        updateCookies { $0.clearAllCookies() }
    }

    /// Sets additional HTTP headers merged onto every outgoing request in this session.
    package func setExtraHTTPHeaders(_ headers: [String: String]) {
        automation.extraHTTPHeaders = headers
    }

    /// Enables or disables local HTTP caching for this session.
    package func setCacheDisabled(_ disabled: Bool) {
        automation.cacheDisabled = disabled
    }

    /// Toggles offline emulation. While offline, all HTTP and WebSocket requests fail with `.offline`.
    package func setOffline(_ offline: Bool) {
        automation.offline = offline
    }

    /// Replaces the list of blocked URL wildcard patterns (`*` matches zero or more characters).
    package func setBlockedURLPatterns(_ patterns: [String]) {
        automation.blockedURLPatterns = patterns
    }

    /// Sets or clears a custom `User-Agent` header override for this session.
    package func setUserAgentOverride(_ userAgent: String?) {
        automation.userAgentOverride = userAgent
    }

    package var isOffline: Bool { automation.offline }
    package var isCacheDisabled: Bool { automation.cacheDisabled }
    package var userAgentOverride: String? { automation.userAgentOverride }
}
