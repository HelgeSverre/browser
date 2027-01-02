import Foundation
import Network

/// The supported Permissions Policy features for a document. A frame inherits
/// a decision per feature, then applies its own declarations to each request.
package struct ClientHintPolicy: Sendable {
    /// Keep the container's declaration until the response has established
    /// the document origin, including any sandbox imposed by CSP.
    package struct Container: Sendable {
        fileprivate let parent: ClientHintPolicy
        fileprivate let allow: String?
        fileprivate let src: WindowOrigin

        /// An iframe's JS policy reflects its attributes before any navigation.
        package var declaredPolicy: ClientHintPolicy { ClientHintPolicy(origin: src, container: self) }
    }

    package func container(allow: String?, src: URL, sandboxed: Bool = false) -> Container {
        Container(parent: self, allow: allow, src: WindowOrigin(src, sandboxed: sandboxed))
    }

    private static let highEntropy = "ch-ua-high-entropy-values"
    private static let defaults: [String: Bool] = {
        var features = [
            highEntropy: true,
            // Media Capture and Streams delegates these to Permissions Policy
            // with a default allowlist of `self`.
            "camera": false,
            "autoplay": false,
            "fullscreen": false,
            "gamepad": false,
            "clipboard-read": false,
            "clipboard-write": false,
            "microphone": false,
            "midi": false,
            "display-capture": false,
            "geolocation": false,
            "speaker-selection": false,
        ]
        for hint in ClientHint.allCases { features[hint.featureName] = hint.isDefault }
        return features
    }()

    private let origin: WindowOrigin
    private let inherited: Set<String>?
    private var declarations: [String: Allowlist] = [:]
    package let isFirstParty: Bool

    package init(
        url: URL,
        permissionsPolicy: [String] = [],
        container: Container? = nil,
        opaque: Bool = false
    ) {
        self.init(
            origin: WindowOrigin(url, sandboxed: opaque),
            permissionsPolicy: permissionsPolicy,
            container: container
        )
    }

    package init(origin: WindowOrigin, permissionsPolicy: [String] = [], container: Container? = nil) {
        self.origin = origin
        if let container {
            let parent = container.parent
            isFirstParty = parent.isFirstParty && parent.origin == origin
            // A declared opaque 'src' matches an opaque child. A tuple 'src'
            // cannot match a child made opaque only by its response policy.
            let declared =
                container.src.httpOrigin == nil && origin.httpOrigin == nil ? origin : container.src
            inherited = parent.enabledFeatures(for: origin, allow: container.allow, src: declared)
        } else {
            isFirstParty = origin.httpOrigin != nil
            inherited = nil
        }
        guard let fields = StructuredField.dictionary(permissionsPolicy) else { return }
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

    package var allowsHighEntropyValues: Bool { allowsFeature(Self.highEntropy) }

    /// Permissions Policy §7.2. Expose feature names once, even when several
    /// request fields share their policy. A field name is not a feature name.
    package static let features = defaults.keys.sorted()

    package func allowsFeature(_ feature: String, for target: HTTPOrigin? = nil) -> Bool {
        guard let unrestricted = Self.defaults[feature], inherited?.contains(feature) != false else {
            return false
        }
        let target = target.map(WindowOrigin.tuple) ?? origin
        if let list = declarations[feature] { return list.matches(target) }
        return unrestricted || origin == target
    }

    package func allowlist(for feature: String) -> [String] {
        guard allowsFeature(feature) else { return [] }
        guard let list = declarations[feature] else {
            return Self.defaults[feature] == true ? ["*"] : origin.httpOrigin.map { [$0.serialized] } ?? []
        }
        if list.all { return ["*"] }
        var seen = Set<String>()
        let entries = list.origins.compactMap { $0.httpOrigin?.serialized } + list.expressions.map(\.source)
        return entries.filter { seen.insert($0).inserted }
    }

    package func allows(_ hint: ClientHint, for target: URL) -> Bool {
        guard let target = HTTPOrigin(target) else { return false }
        return allows(hint, for: target)
    }

    /// A permission for a local JS API cannot delegate HTTP hints from a
    /// document that has no HTTP origin.
    func allows(_ hint: ClientHint, for target: HTTPOrigin) -> Bool {
        origin.httpOrigin != nil && allowsFeature(hint.featureName, for: target)
    }

    /// A redirect can move an image to a permitted origin. Keep candidate
    /// widths distinct until the destination is known unless all are denied.
    package func allowsAnyOrigin(_ hint: ClientHint) -> Bool {
        let feature = hint.featureName
        guard origin.httpOrigin != nil, inherited?.contains(feature) != false else { return false }
        guard let list = declarations[feature] else { return true }
        return list.all || !list.origins.isEmpty || !list.expressions.isEmpty
    }

    /// Permissions Policy §§9.7–9.8. The parent's explicit policy must allow
    /// both origins. Only the container falls back to the feature's default.
    private func enabledFeatures(for child: WindowOrigin, allow: String?, src: WindowOrigin) -> Set<String> {
        var result = Set<String>()
        let container = directives(allow ?? "", src: src)
        for (feature, unrestricted) in Self.defaults {
            guard inherited?.contains(feature) != false else { continue }
            if let list = declarations[feature], !list.matches(origin) || !list.matches(child) { continue }
            if container[feature]?.matches(child) ?? (unrestricted || origin == child) {
                result.insert(feature)
            }
        }
        return result
    }

    /// Client Hints Infrastructure §3.4. Metadata can add concrete origins,
    /// never a wildcard. It does not update the session's Accept-CH cache.
    package mutating func applyDelegateCH(_ value: String) -> Set<ClientHint> {
        guard origin.httpOrigin != nil else { return [] }
        var requested: Set<ClientHint> = []
        for (name, targets) in directives(value, src: nil) {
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
    private func directives(_ value: String, src: WindowOrigin?) -> [String: Allowlist] {
        var result: [String: Allowlist] = [:]
        for clause in value.utf8.split(separator: 0x3B) {
            let tokens = clause.split { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0C || $0 == 0x0D }
            guard let first = tokens.first, first.allSatisfy({ $0 < 128 }) else { continue }
            let field = String(decoding: first, as: UTF8.self)
            let name = src == nil ? field.lowercased() : field
            let recognized = src == nil ? ClientHint(rawValue: name) != nil : Self.defaults[name] != nil
            guard recognized, result[name] == nil else { continue }
            var list = Allowlist()
            if tokens.count == 1, let src { list.origins.append(src) }
            for token in tokens.dropFirst() {
                let source = String(decoding: token, as: UTF8.self)
                switch source.lowercased() {
                case "*": list.all = true
                case "'self'": list.origins.append(origin)
                case "'src'":
                    if let src { list.origins.append(src) }
                default:
                    if let url = URL(string: source), url.user == nil, url.password == nil,
                        let target = HTTPOrigin(url), !target.hostname.contains("*")
                    {
                        list.origins.append(.tuple(target))
                    }
                }
            }
            result[name] = list
        }
        return result
    }

    private struct Allowlist: Sendable {
        var all = false
        var origins: [WindowOrigin] = []
        var expressions: [Source] = []

        func matches(_ target: WindowOrigin) -> Bool {
            if all || origins.contains(target) { return true }
            guard let http = target.httpOrigin else { return false }
            return expressions.contains { $0.matches(http) }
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
            // A literal IPv4 entry can name an exact Permissions Policy origin.
            // Wildcard and suffix matching still require a domain.
            if host == target.hostname { return true }
            guard !target.hostname.contains(":"), IPv4Address(target.hostname) == nil else { return false }
            if host == "*" { return true }
            return host.hasPrefix("*.") && target.hostname.hasSuffix(host.dropFirst())
        }
    }
}
