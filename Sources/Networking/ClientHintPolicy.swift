import Foundation
import Network

/// The client-hint subset of a document's Permissions Policy. A frame inherits
/// a decision per feature, then applies its own declarations to each request.
package struct ClientHintPolicy: Sendable {
    package struct Inheritance: Sendable {
        fileprivate var enabled: Set<String> = []
        fileprivate var firstPartyOrigin: HTTPOrigin?
    }

    private static let highEntropy = "ch-ua-high-entropy-values"
    private static let defaults: [String: Bool] = {
        var features = [highEntropy: true]
        for hint in ClientHint.allCases { features[hint.featureName] = hint.isDefault }
        return features
    }()

    private let origin: HTTPOrigin?
    private let isLocalFile: Bool
    private let inherited: Inheritance?
    private var declarations: [String: Allowlist] = [:]

    package init(
        url: URL,
        permissionsPolicy: [String] = [],
        inherited: Inheritance? = nil,
        opaque: Bool = false
    ) {
        origin = opaque ? nil : HTTPOrigin(url)
        isLocalFile = url.isFileURL && !opaque
        self.inherited = inherited
        guard let origin, let fields = StructuredField.dictionary(permissionsPolicy) else { return }
        fields: for (feature, member) in fields where Self.defaults[feature] != nil {
            var list = Allowlist()
            for item in member.items {
                switch item {
                case .token("*"): list.all = true
                case .token("self"): list.origins.append(origin)
                case .string(let source):
                    if let expression = Source(source) { list.expressions.append(expression) }
                default:
                    // §5.2 ignores an unsupported item inside a list and
                    // the entire declaration when that item stands alone.
                    if !member.isInnerList { continue fields }
                }
            }
            declarations[feature] = list
        }
    }

    package var isFirstParty: Bool {
        guard let origin else { return false }
        return inherited == nil || inherited?.firstPartyOrigin == origin
    }

    package var allowsHighEntropyValues: Bool {
        // A secure local file has no HTTP origin. The JS-only feature still
        // defaults to * unless its embedding context denied it.
        guard let origin else { return isLocalFile && inherited?.enabled.contains(Self.highEntropy) != false }
        return allows(Self.highEntropy, for: origin)
    }

    /// Permissions Policy §7.2. Expose feature names once, even when several
    /// request fields share their policy. A field name is not a feature name.
    package static let features = defaults.keys.sorted()

    package func allowsFeature(_ feature: String, for target: HTTPOrigin? = nil) -> Bool {
        guard Self.defaults[feature] != nil, let target = target ?? origin else { return false }
        return allows(feature, for: target)
    }

    package func allowlist(for feature: String) -> [String] {
        guard let origin, allowsFeature(feature) else { return [] }
        guard let list = declarations[feature] else {
            return Self.defaults[feature] == true ? ["*"] : [origin.serialized]
        }
        if list.all { return ["*"] }
        var seen = Set<String>()
        let entries = list.origins.map(\.serialized) + list.expressions.map(\.source)
        return entries.filter { seen.insert($0).inserted }
    }

    package func allows(_ hint: ClientHint, for target: URL) -> Bool {
        guard let target = HTTPOrigin(target) else { return false }
        return allows(hint.featureName, for: target)
    }

    /// A redirect can move an image to a permitted origin. Keep candidate
    /// widths distinct until the destination is known unless all are denied.
    package func allowsAnyOrigin(_ hint: ClientHint) -> Bool {
        let feature = hint.featureName
        guard origin != nil, inherited?.enabled.contains(feature) != false else { return false }
        guard let list = declarations[feature] else { return true }
        return list.all || !list.origins.isEmpty || !list.expressions.isEmpty
    }

    private func allows(_ feature: String, for target: HTTPOrigin) -> Bool {
        guard let origin, inherited?.enabled.contains(feature) != false else { return false }
        if let list = declarations[feature] { return list.matches(target) }
        return Self.defaults[feature] == true || origin == target
    }

    /// Permissions Policy §§9.7–9.8. The parent's explicit policy must allow
    /// both origins. Only the container falls back to the feature's default.
    package func inherited(for target: URL, allow: String?, src: URL, opaque: Bool = false) -> Inheritance {
        var result = Inheritance()
        guard !opaque, let origin, let child = HTTPOrigin(target) else { return result }
        if isFirstParty, origin == child { result.firstPartyOrigin = origin }
        let container = directives(allow ?? "", origin: origin, src: src)
        for (feature, unrestricted) in Self.defaults {
            guard inherited?.enabled.contains(feature) != false else { continue }
            if let list = declarations[feature], !list.matches(origin) || !list.matches(child) { continue }
            if container[feature]?.matches(child) ?? (unrestricted || origin == child) {
                result.enabled.insert(feature)
            }
        }
        return result
    }

    /// Client Hints Infrastructure §3.4. Metadata can add concrete origins,
    /// never a wildcard. It does not update the session's Accept-CH cache.
    package mutating func applyDelegateCH(_ value: String) -> Set<ClientHint> {
        guard let origin else { return [] }
        var requested: Set<ClientHint> = []
        for (name, targets) in directives(value, origin: origin, src: nil) {
            guard let hint = ClientHint(rawValue: name) else { continue }
            let feature = hint.featureName
            var list = declarations[feature] ?? Allowlist(all: hint.isDefault, origins: [origin])
            guard !list.all else { continue }
            requested.insert(hint)
            guard !targets.all, !targets.origins.isEmpty else { continue }
            list.origins.append(contentsOf: targets.origins)
            declarations[feature] = list
        }
        return requested
    }

    /// Permissions Policy §9.3. A bare iframe directive names the declared
    /// src origin, which can differ from the final origin after redirects.
    private func directives(_ value: String, origin: HTTPOrigin, src: URL?) -> [String: Allowlist] {
        var result: [String: Allowlist] = [:]
        let declared = src.flatMap(HTTPOrigin.init)
        for clause in value.utf8.split(separator: 0x3B) {
            let tokens = clause.split { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0C || $0 == 0x0D }
            guard let first = tokens.first, first.allSatisfy({ $0 < 128 }) else { continue }
            let field = String(decoding: first, as: UTF8.self)
            let name = src == nil ? field.lowercased() : field
            let recognized = src == nil ? ClientHint(rawValue: name) != nil : Self.defaults[name] != nil
            guard recognized, result[name] == nil else { continue }
            var list = Allowlist()
            if tokens.count == 1, let declared { list.origins.append(declared) }
            for token in tokens.dropFirst() {
                let source = String(decoding: token, as: UTF8.self)
                switch source.lowercased() {
                case "*": list.all = true
                case "'self'": list.origins.append(origin)
                case "'src'":
                    if let declared { list.origins.append(declared) }
                default:
                    if let url = URL(string: source), url.user == nil, url.password == nil,
                        let target = HTTPOrigin(url), !target.hostname.contains("*")
                    {
                        list.origins.append(target)
                    }
                }
            }
            result[name] = list
        }
        return result
    }

    private struct Allowlist: Sendable {
        var all = false
        var origins: [HTTPOrigin] = []
        var expressions: [Source] = []

        func matches(_ target: HTTPOrigin) -> Bool {
            all || origins.contains(target) || expressions.contains { $0.matches(target) }
        }
    }

    /// Permissions Policy §4.7 uses CSP scheme and host sources against
    /// serialized origins. Only an empty path or "/" can match that URL.
    private struct Source: Sendable {
        let source: String
        let scheme: String?
        let host: String?
        let port: String?

        init?(_ source: String) {
            self.source = source
            let value = source.lowercased()
            if ["http:", "https:", "ws:", "wss:"].contains(value) {
                scheme = String(value.dropLast())
                host = nil
                port = nil
                return
            }
            let pattern =
                #/(?:(https?|wss?)://)?(\*|(?:\*\.)?[a-z0-9-]+(?:\.[a-z0-9-]+)*)(?::(\*|[0-9]+))?/?/#
            guard let match = value.wholeMatch(of: pattern) else { return nil }
            scheme = match.1.map(String.init)
            host = String(match.2)
            port = match.3.map(String.init)
        }

        func matches(_ target: HTTPOrigin) -> Bool {
            // CSP §§6.7.2.9–11. An omitted port follows the target scheme
            // when upgrading HTTP to HTTPS. An explicit port stays fixed.
            if target.scheme == "http", scheme == "https" || scheme == "wss" { return false }
            guard let host else { return true }
            if let port {
                guard port == "*" || Int(port) == target.effectivePort else { return false }
            } else if target.port != nil {
                return false
            }
            guard !target.hostname.contains(":"), IPv4Address(target.hostname) == nil else { return false }
            if host == "*" { return true }
            if host.hasPrefix("*.") { return target.hostname.hasSuffix(host.dropFirst()) }
            return target.hostname == host
        }
    }
}
