import Foundation

/// Fetch §4.8. Only the names of unsafe author fields go on the OPTIONS request.
struct CORSPreflight {
    struct Key: Hashable {
        // No shared grants when the top-level site cannot be represented.
        let topLevelSite: String?
        // Partition by the client as well as the serialized origin, which can
        // become "null" after a redirect between different origins.
        let client: String
        let origin: String
        let url: URL
    }

    let key: Key
    let method: String
    let headers: [String]
    let includeCredentials: Bool
    /// The request's use-CORS-preflight flag (Fetch §2.2.5), which covers safelisted methods too.
    var isForced = false

    func request(referrer: String?) -> URLRequest {
        var request = URLRequest(url: key.url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "OPTIONS"
        request.httpShouldHandleCookies = false
        request.setValue(BrowserSession.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(key.origin, forHTTPHeaderField: "Origin")
        request.setValue(referrer, forHTTPHeaderField: "Referer")
        request.setValue(method, forHTTPHeaderField: "Access-Control-Request-Method")
        if !headers.isEmpty {
            request.setValue(
                headers.joined(separator: ","),
                forHTTPHeaderField: "Access-Control-Request-Headers"
            )
        }
        return request
    }

    enum Permission: Hashable {
        case method(String)
        case header(String)
    }

    func allowsMethod(by contains: (Permission) -> Bool) -> Bool {
        contains(.method(method)) || (!includeCredentials && contains(.method("*")))
    }

    func allowed(by contains: (Permission) -> Bool) -> Bool {
        guard ScriptRequest.isSafelisted(method) || allowsMethod(by: contains) else { return false }
        return headers.allSatisfy { name in
            contains(.header(name))
                || (!includeCredentials && name != "authorization" && contains(.header("*")))
        }
    }
}

/// Fetch §4.9. The cache belongs to one BrowserSession, never the shared HTTP cache.
struct CORSPreflightCache {
    private struct Grant: Hashable {
        let permission: CORSPreflight.Permission
        let credentials: Bool
    }

    private typealias Instant = ContinuousClock.Instant
    private var nextExpiry: Instant?
    private var entries: [CORSPreflight.Key: [Grant: Instant]] = [:]

    func allows(_ preflight: CORSPreflight, now: ContinuousClock.Instant = .now) -> Bool {
        guard preflight.key.topLevelSite != nil, let grants = entries[preflight.key] else { return false }
        func contains(_ permission: CORSPreflight.Permission) -> Bool {
            func matches(_ credentials: Bool) -> Bool {
                let grant = Grant(permission: permission, credentials: credentials)
                guard let expiry = grants[grant] else { return false }
                return now < expiry
            }
            return matches(true) || (!preflight.includeCredentials && matches(false))
        }
        return preflight.allowed(by: contains)
            && (!preflight.isForced || preflight.allowsMethod(by: contains))
    }

    mutating func remove(_ preflight: CORSPreflight) {
        entries.removeValue(forKey: preflight.key)
    }

    /// Even when the method is safelisted, an invalid method list fails the preflight.
    mutating func validate(
        _ response: Response,
        for preflight: CORSPreflight,
        now: ContinuousClock.Instant = .now
    ) throws {
        guard (200...299).contains(response.status) else { throw BrowserSessionError.corsRejected }
        let whitespace = CharacterSet(charactersIn: " \t")
        func tokens(_ name: String) throws -> [String] {
            let fields = response.headerValues(for: name)
            let tokens = fields.flatMap { $0.split(separator: ",") }.map {
                $0.trimmingCharacters(in: whitespace)
            }.filter { !$0.isEmpty }
            guard tokens.allSatisfy(FetchHeader.isToken) else { throw BrowserSessionError.corsRejected }
            return tokens
        }
        let methods = try tokens("access-control-allow-methods")
        let names = try tokens("access-control-allow-headers")
        var permissions = Set(methods.map(CORSPreflight.Permission.method))
        // Without a method list, a forced preflight grants the request's own method so that it is cached.
        if preflight.isForced, response.headerValues(for: "access-control-allow-methods").isEmpty {
            permissions.insert(.method(preflight.method))
        }
        for name in names { permissions.insert(.header(name.lowercased())) }
        guard preflight.allowed(by: permissions.contains) else { throw BrowserSessionError.corsRejected }

        guard preflight.key.topLevelSite != nil else { return }
        let ages = response.headerValues(for: "access-control-max-age")
        let value = ages.first?.trimmingCharacters(in: whitespace) ?? ""
        // Fetch defaults missing or malformed delta-seconds to five seconds.
        let seconds =
            ages.count == 1 && !value.isEmpty && value.utf8.allSatisfy((48...57).contains)
            ? (Int64(value) ?? .max) : 5
        let expiry = now.advanced(by: .seconds(seconds))
        for permission in permissions {
            // An include grant matches a request without credentials too.
            // Honor a shorter lifetime without letting an anonymous reply
            // extend permission to send credentials.
            if !preflight.includeCredentials {
                let included = Grant(permission: permission, credentials: true)
                if let prior = entries[preflight.key]?[included], prior > expiry {
                    entries[preflight.key]?[included] = expiry
                }
            }
            let grant = Grant(permission: permission, credentials: preflight.includeCredentials)
            entries[preflight.key, default: [:]][grant] = expiry
        }
        nextExpiry = min(nextExpiry ?? expiry, expiry)
        guard let nextExpiry, now >= nextExpiry else { return }
        var next: Instant?
        entries = entries.compactMapValues { grants in
            let active = grants.filter { now < $0.value }
            if let first = active.values.min() { next = min(next ?? first, first) }
            return active.isEmpty ? nil : active
        }
        self.nextExpiry = next
    }
}
