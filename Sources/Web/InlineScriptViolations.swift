import DOM
import JavaScript

extension ScriptBridge {
    /// CSP §4.2.3. Reports each policy that blocks an inline script or event handler.
    /// Only a script element has fetch options.
    func reportInlineViolation(
        of directive: String,
        source: String,
        options: ScriptFetchOptions? = nil,
        element: Node?
    ) {
        for (policy, elements, attributes) in policy.scriptPolicies {
            guard let list = options == nil ? attributes : elements,
                !(options.map { list.allowsInlineScript(source, options: $0) } ?? list.allowsInline)
            else { continue }
            let includesSample = list.tokens.contains { $0.asciiLowercased == "'report-sample'" }
            fetches.reporting?.recordCSPViolation(
                documentURL: location.documentURL.absoluteString,
                referrer: documentReferrer.isEmpty ? nil : documentReferrer,
                blockedURL: "inline",
                effectiveDirective: directive,
                originalPolicy: policy,
                // CSP §2.4.2 keeps the first 40 characters.
                sample: includesSample ? String(source.prefix(40)) : "",
                element: element
            )
        }
    }
}
