import DOM
import Foundation
import JavaScript

extension ScriptBridge {
    /// CSP §4.1.2. Reports each policy that blocks the request for an external script, whose violation has
    /// no element. The policies are those of the script's preparation.
    func reportScriptViolation(of url: URL, options: ScriptFetchOptions, under policies: ScriptPolicy) {
        for (policy, elements, _) in policies.scriptPolicies {
            guard let elements,
                !elements.allowsScript(
                    url,
                    documentURL: policies.documentURL,
                    options: options,
                    resolvedBlob: url.scheme?.lowercased() == "blob"
                )
            else { continue }
            fetches.reporting?.recordCSPViolation(
                documentURL: location.documentURL.absoluteString,
                referrer: documentReferrer.isEmpty ? nil : documentReferrer,
                blockedURL: url.absoluteString,
                effectiveDirective: "script-src-elem",
                originalPolicy: policy,
                sample: "",
                element: nil
            )
        }
    }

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
