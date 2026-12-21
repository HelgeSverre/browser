import Foundation
import Networking

/// A script URL has no relationship to the active document's navigation.
/// Foundation resolves hierarchical references. The component setters and
/// serialization below preserve absent versus empty queries and fragments.
struct URLRecord {
    private static let defaultPorts = ["http": 80, "https": 443, "ws": 80, "wss": 443, "ftp": 21]
    private var scheme: String
    private var username = ""
    private var password = ""
    private var hostname: String?
    private var port: Int?
    private var path: String
    private var fragment: String?
    var query: String?

    var special: Bool { Self.defaultPorts[scheme] != nil || scheme == "file" }
    private var opaque: Bool { hostname == nil && !path.hasPrefix("/") }
    private var supportsCredentials: Bool { scheme != "file" && hostname?.isEmpty == false }
    private var host: String { (hostname ?? "") + (port.map { ":\($0)" } ?? "") }
    private var queryCoding: URLCoding { special ? .specialQuery : .query }

    private var address: String {
        var result = scheme + ":"
        if hostname != nil {
            result += "//"
            if !username.isEmpty || !password.isEmpty {
                result += username + (password.isEmpty ? "" : ":" + password) + "@"
            }
            result += host
        } else if path.hasPrefix("//") {
            result += "/."
        }
        return result + path
    }

    var href: String { address + (query.map { "?" + $0 } ?? "") + (fragment.map { "#" + $0 } ?? "") }

    var origin: String {
        if let url = URL(string: scheme == "blob" ? path : address), let origin = HTTPOrigin(url) {
            return origin.serialized
        }
        return Self.defaultPorts[scheme] == nil ? "null" : scheme + "://" + host
    }

    /// HTML §7.2.5, “can have its URL rewritten”. Compare the URL itself,
    /// including credentials, even for documents with opaque origins.
    func canRewrite(to target: URLRecord) -> Bool {
        guard scheme == target.scheme, username == target.username, password == target.password,
            hostname == target.hostname, port == target.port
        else { return false }
        if scheme == "http" || scheme == "https" { return true }
        return path == target.path && (scheme == "file" || query == target.query)
    }

    private static func clean(_ input: String) -> String {
        String(input.unicodeScalars.filter { $0 != "\t" && $0 != "\n" && $0 != "\r" })
    }

    private static func split(_ input: inout String, at delimiter: Unicode.Scalar) -> String? {
        guard let index = input.unicodeScalars.firstIndex(of: delimiter) else { return nil }
        let tail = String(input.unicodeScalars[index...].dropFirst())
        input = String(input.unicodeScalars[..<index])
        return tail
    }

    static func resolve(_ input: String, relativeTo base: URL) -> URL? {
        guard let record = parse(input, base: parse(base.absoluteString)) else { return nil }
        return URL(string: record.href)
    }

    private func queryBytes(_ input: String, encoding: WebTextEncoding) -> String {
        let useLegacy = special && scheme != "ws" && scheme != "wss"
        return queryCoding.encode(input, using: useLegacy ? encoding.output : .utf8)
    }

    static func parse(_ input: String, base: URLRecord? = nil, encoding: WebTextEncoding = .utf8)
        -> URLRecord?
    {
        let controls = CharacterSet(charactersIn: "\u{0}"..." ")
        var address = clean(input.trimmingCharacters(in: controls))
        let fragment = split(&address, at: "#").map(URLCoding.fragment.encode)
        let query = split(&address, at: "?")
        if address.isEmpty {
            guard var result = base, !result.opaque || (fragment != nil && query == nil) else { return nil }
            result.fragment = fragment
            if let query { result.query = result.queryBytes(query, encoding: encoding) }
            return result
        }
        let explicit = URLComponents(string: address)?.scheme?.lowercased()
        guard let scheme = explicit ?? base?.scheme else { return nil }
        if explicit == nil && base?.opaque == true { return nil }
        let network = defaultPorts[scheme] != nil
        if network || scheme == "file" {
            address = address.replacingOccurrences(of: "\\", with: "/")
        }
        if network, explicit != nil {
            let tail = address.dropFirst(scheme.count + 1)
            if !tail.hasPrefix("//"), base?.scheme == scheme {
                address = String(tail)
            } else {
                address = scheme + "://" + tail.drop(while: { $0 == "/" })
            }
        }
        guard
            let url = URL(string: address, relativeTo: base.flatMap { URL(string: $0.address) })?.absoluteURL,
            let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
            url.scheme?.lowercased() == scheme,
            parts.port.map({ UInt16(exactly: $0) != nil }) ?? (parts.rangeOfPort?.isEmpty != false)
        else { return nil }
        var result = URLRecord(scheme: scheme, path: parts.percentEncodedPath, fragment: fragment)
        if let host = parts.encodedHost {
            guard let normalized = result.normalizedHost(host) else { return nil }
            result.hostname = normalized
        }
        if network && result.hostname?.isEmpty != false { return nil }
        result.port = parts.port == defaultPorts[scheme] ? nil : parts.port
        result.username = URLCoding.userInfo.encode(parts.percentEncodedUser ?? "")
        result.password = URLCoding.userInfo.encode(parts.percentEncodedPassword ?? "")
        if result.opaque {
            let raw = String(address.dropFirst(scheme.count + 1))
            result.path = URLCoding.opaque.encode(raw)
            if result.path.hasSuffix(" ") { result.path = result.path.dropLast() + "%20" }
        } else {
            result.path = result.normalizedPath(result.path)
        }
        result.query = query.map { result.queryBytes($0, encoding: encoding) }
        return result
    }

    private func normalizedHost(_ encoded: String) -> String? {
        guard special else { return encoded }
        guard let name = encoded.removingPercentEncoding?.lowercased(),
            !name.unicodeScalars.contains(where: {
                $0.value <= 32 || $0.value == 127 || "#%/<>?@\\^|�".unicodeScalars.contains($0)
            })
        else { return nil }
        if name.contains(":") && !(name.hasPrefix("[") && name.hasSuffix("]")) { return nil }
        return scheme == "file" && name == "localhost" ? "" : name
    }

    private func normalizedPath(_ input: String) -> String {
        if input.isEmpty && !special { return "" }
        let text = special ? input.replacingOccurrences(of: "\\", with: "/") : input
        let segments = text.dropFirst(text.hasPrefix("/") ? 1 : 0).split(
            separator: "/",
            omittingEmptySubsequences: false
        )
        var output: [Substring] = []
        for (index, segment) in segments.enumerated() {
            let dots = segment.lowercased().replacingOccurrences(of: "%2e", with: ".")
            if dots == "." || dots == ".." {
                if dots == ".." { _ = output.popLast() }
                if index + 1 == segments.count { output.append("") }
            } else {
                output.append(segment)
            }
        }
        return "/" + output.joined(separator: "/")
    }

    enum Component: String, CaseIterable {
        case href, `protocol`, username, password, host, hostname, port, pathname, search, hash
    }

    func get(_ key: Component) -> String {
        switch key {
        case .href: href
        case .protocol: scheme + ":"
        case .username: username
        case .password: password
        case .host: host
        case .hostname: hostname ?? ""
        case .port: port.map(String.init) ?? ""
        case .pathname: path
        case .search: query.map { $0.isEmpty ? "" : "?" + $0 } ?? ""
        case .hash: fragment.map { $0.isEmpty ? "" : "#" + $0 } ?? ""
        }
    }

    mutating func set(_ key: Component, _ input: String, encoding: WebTextEncoding = .utf8) -> Bool {
        let text = Self.clean(input)
        switch key {
        case .href:
            guard let replacement = Self.parse(input) else { return false }
            self = replacement
        case .protocol:
            let name = text.prefix { $0 != ":" }.lowercased()
            guard URLComponents(string: name + ":")?.scheme == name,
                special == (Self.defaultPorts[name] != nil || name == "file"),
                name != "file" || (username.isEmpty && password.isEmpty && port == nil),
                scheme != "file" || hostname?.isEmpty == false
            else { break }
            scheme = name
            if port == Self.defaultPorts[scheme] { port = nil }
        case .username:
            if supportsCredentials { username = URLCoding.userInfo.encode(input) }
        case .password:
            if supportsCredentials { password = URLCoding.userInfo.encode(input) }
        case .host, .hostname:
            guard !opaque else { break }
            let authority = text.prefix { !"/?#".contains($0) && !(special && $0 == "\\") }
            guard !authority.contains("@"), !authority.contains("\0") else { break }
            let encoded = special ? String(authority) : URLCoding.opaque.encode(String(authority))
            guard let parts = URLComponents(string: scheme + "://" + encoded + "/"),
                let name = parts.encodedHost.flatMap(normalizedHost),
                !name.isEmpty || (!special && !supportsCredentials),
                key == .host || parts.rangeOfPort == nil
            else { break }
            hostname = name
            if let newPort = parts.port, UInt16(exactly: newPort) != nil, scheme != "file" {
                port = newPort == Self.defaultPorts[scheme] ? nil : newPort
            }
        case .port:
            guard supportsCredentials else { break }
            if text.isEmpty {
                port = nil
            } else if let value = UInt16(text.prefix { $0.isASCII && $0.isNumber }) {
                port = Int(value) == Self.defaultPorts[scheme] ? nil : Int(value)
            }
        case .pathname:
            if !opaque { path = normalizedPath(URLCoding.path.encode(text)) }
        case .search:
            query =
                input.isEmpty
                ? nil : queryBytes(String(text.dropFirst(text.hasPrefix("?") ? 1 : 0)), encoding: encoding)
        case .hash:
            fragment =
                input.isEmpty
                ? nil : URLCoding.fragment.encode(String(text.dropFirst(text.hasPrefix("#") ? 1 : 0)))
        }
        return true
    }
}
