import DOM
import Foundation
import JavaScript
import Networking

/// Snapshot the entry document's settings before handing an auxiliary navigation
/// to another tab. Its base URL resolves references but is never the referrer.
struct WindowOpenRequest: Sendable {
    // Foundation can escape '#' as part of an opaque path. Keep HTML's
    // serialization for Location, alongside the URL used by history.
    let initialHref: String
    let initialURL: URL
    let url: URL?
    let source: URL
    let targetName: String
    let noopener: Bool
    let noreferrer: Bool
    let referrerPolicy: ReferrerPolicy
    let requestPolicy: ResourceRequestPolicy

    init?(url: String, target: String, features: String, from bridge: ScriptBridge) throws {
        // HTML window open steps parse a nonempty URL before choosing a navigable.
        let record = url.isEmpty ? nil : try Self.parse(url, from: bridge)
        let isBlankTarget = target.isEmpty || target.asciiLowercased == "_blank"
        // HTML §7.1.5: valid navigable target names are non-empty and do not start with "_".
        guard isBlankTarget || !target.hasPrefix("_") else { return nil }
        let options = Features(features)
        let name = isBlankTarget || options.noopener || options.noreferrer ? "" : target
        // An explicit about:blank updates the initial entry's query and
        // fragment without scheduling a network request. A hierarchical URL
        // with an authority cannot have the opaque path "blank".
        if let record, record.get(.protocol) == "about:", record.get(.pathname) == "blank" {
            self.init(nil, initialHref: record.href, targetName: name, features: options, from: bridge)
        } else if let record {
            guard let destination = URL(string: record.href) else { return nil }
            self.init(destination, targetName: name, features: options, from: bridge)
        } else {
            self.init(nil, targetName: name, features: options, from: bridge)
        }
    }

    init?(navigatingTo url: URL, from bridge: ScriptBridge) {
        self.init(url, targetName: "", features: Features(""), from: bridge)
    }

    static func resolve(_ value: String, from bridge: ScriptBridge) throws -> URL? {
        URL(string: try parse(value, from: bridge).href)
    }

    private static func parse(_ value: String, from bridge: ScriptBridge) throws -> URLRecord {
        guard let record = URLRecord.parse(value, base: bridge.documentBaseURL) else {
            throw JSHostException("SyntaxError", "Invalid window URL")
        }
        return record
    }

    private init?(
        _ destination: URL?,
        initialHref: String = "about:blank",
        targetName: String,
        features: Features,
        from bridge: ScriptBridge
    ) {
        guard let origin = bridge.windowDocument.origin.httpOrigin, let initialURL = URL(string: initialHref)
        else { return nil }
        self.initialHref = initialHref
        self.initialURL = initialURL
        source = bridge.location.url
        self.targetName = targetName
        noreferrer = features.noreferrer
        noopener = noreferrer || features.noopener
        referrerPolicy = noreferrer ? .noReferrer : bridge.policy.referrerPolicy

        // Until browsing context group switches are supported, retain a live
        // proxy only for same-origin HTTP(S) loads, including every redirect.
        @Sendable func allows(_ url: URL) -> Bool {
            url.user == nil && url.password == nil && HTTPOrigin(url) == origin
        }
        guard destination.map(allows) ?? true else { return nil }
        url = destination
        requestPolicy = ResourceRequestPolicy(
            checkRequest: allows,
            checkResponse: { response in
                guard allows(response.url) else { return false }
                if [301, 302, 303, 307, 308].contains(response.status),
                    let location = response.headerValues(for: "Location").first,
                    URL(string: location, relativeTo: response.url) != nil
                {
                    return true
                }
                return Self.allowsAuxiliaryWindows(response)
            },
            filter: bridge.policy.network?.filter
        )
    }

    static func allowsAuxiliaryWindows(_ response: Response) -> Bool {
        let policies = response.headerValues(for: "Content-Security-Policy").flatMap(splitCSPPolicies)
        guard !policies.contains(where: { cspDirectives(in: $0)["sandbox"] != nil }) else { return false }
        let opener = response.headerValues(for: "Cross-Origin-Opener-Policy")
        return opener.isEmpty || StructuredField.tokenList(opener) == ["unsafe-none"]
    }

    /// HTML's feature tokenizer. Only the two navigation flags affect a tab.
    /// Separators around '=' are allowed, but ',' always ends a feature.
    private struct Features {
        var noopener = false
        var noreferrer = false

        init(_ input: String) {
            var rest = input.asciiLowercased.utf8[...]
            func space(_ byte: UInt8) -> Bool {
                byte == 9 || byte == 10 || byte == 12 || byte == 13 || byte == 32
            }
            func separator(_ byte: UInt8) -> Bool {
                space(byte) || byte == 44 || byte == 61
            }
            func token() -> String {
                let part = rest.prefix { !separator($0) }
                rest = rest[part.endIndex...]
                return String(decoding: part, as: UTF8.self)
            }
            while !rest.isEmpty {
                rest = rest.drop(while: separator)
                let name = token()
                rest = rest.drop(while: space)
                var value = ""
                if rest.first == 61 {
                    rest = rest.drop { space($0) || $0 == 61 }
                    value = token()
                }
                switch name {
                case "noopener": noopener = Self.boolean(value)
                case "noreferrer": noreferrer = Self.boolean(value)
                default: break
                }
            }
        }

        private static func boolean(_ value: String) -> Bool {
            if value.isEmpty || value == "yes" || value == "true" { return true }
            // Only the zero/nonzero result of HTML integer parsing matters.
            let digits = value.utf8.dropFirst(value.hasPrefix("-") || value.hasPrefix("+") ? 1 : 0)
            return digits.prefix { (48...57).contains($0) }.contains { $0 != 48 }
        }
    }
}
