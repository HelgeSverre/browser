import Foundation

/// One BrowserSession owns these origin opt-ins for the lifetime of its session cookies.
package struct ClientHintStore {
    private var entries: [String: Set<ClientHint>] = [:]

    /// RFC 8942 §3.1 requires HTTPS transport, even for otherwise trustworthy origins.
    private func key(for url: URL) -> String? {
        guard let origin = HTTPOrigin(url), origin.scheme == "https" else { return nil }
        return origin.serialized
    }

    func hints(for url: URL) -> Set<ClientHint> {
        guard let key = key(for: url) else { return [] }
        return entries[key] ?? []
    }

    /// Headers and document metadata share the token syntax. Metadata stays document-local.
    package static func parse(_ fields: [String]) -> Set<ClientHint>? {
        guard let tokens = StructuredField.tokenList(fields) else { return nil }
        return Set(tokens.compactMap { ClientHint(rawValue: $0.lowercased()) })
    }

    /// Client Hints Infrastructure §§3.2–3.3. Only a top-level navigation can
    /// replace the opt-in. The caller limits restarts across the redirect chain.
    mutating func update(from response: Response, sent request: URLRequest, available: Set<ClientHint>)
        -> Bool
    {
        guard let origin = key(for: response.url), let url = request.url, key(for: url) == origin,
            !clearIfRequested(by: response)
        else { return false }
        let fields = response.headerValues(for: "Accept-CH")
        // An explicit empty line opts out, even when other lines name hints.
        if fields.contains(where: { $0.trimmingCharacters(in: FetchHeader.whitespace).isEmpty }) {
            entries.removeValue(forKey: origin)
            return false
        }
        guard let accepted = Self.parse(fields) else { return false }
        let previous = entries[origin] ?? []
        entries[origin] = accepted.isEmpty ? nil : accepted

        guard request.httpMethod == "GET" || request.httpMethod == "HEAD",
            let critical = Self.parse(response.headerValues(for: "Critical-CH"))
        else { return false }
        return critical.contains { hint in
            accepted.contains(hint) && !previous.contains(hint) && available.contains(hint)
                && !hint.isDefault && request.value(forHTTPHeaderField: hint.rawValue) == nil
        }
    }

    /// Clear Site Data §§3–4. A credentialed first-party response can clear
    /// an opt-in even on a subresource. Clearing supersedes both hint headers.
    @discardableResult
    mutating func clearIfRequested(by response: Response) -> Bool {
        let fields = response.headerValues(for: "Clear-Site-Data")
        guard !fields.isEmpty, let origin = key(for: response.url) else { return false }
        // RFC 9110 §5.6.4 quoted-string. A malformed value invalidates the list.
        let quotedString = #/"(?:[\x09\x20-\x21\x23-\x5B\x5D-\x7E\x80-\xFF]|\\[\x09\x20-\x7E\x80-\xFF])*"/#
        var clear = false
        for field in fields {
            for part in FetchHeader.split(field[...], on: ",") {
                let type = part.trimmingCharacters(in: FetchHeader.whitespace)
                switch type {
                case "\"clientHints\"", "\"cache\"", "\"cookies\"", "\"*\"": clear = true
                case "": continue
                default: guard type.wholeMatch(of: quotedString) != nil else { return false }
                }
            }
        }
        if clear { entries.removeValue(forKey: origin) }
        return clear
    }
}
