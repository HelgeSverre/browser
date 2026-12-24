import DOM
import JavaScript

extension ScriptBridge {
    /// CSP §4.2.3. Reports each policy that blocks an inline script or event handler.
    func reportInlineViolation(
        of directive: String,
        source: String,
        nonce: String? = nil,
        element: Node?
    ) {
        for (policy, elements, attributes) in policy.scriptPolicies {
            let isElement = directive == "script-src-elem"
            guard let list = isElement ? elements : attributes, !list.allowsInline,
                !isElement || !(list.matchesNonce(nonce) || list.matchesHash(source))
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
