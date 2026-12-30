import DOM
import Foundation
import JavaScript

extension ScriptBridge {
    /// CSP §4.1.2. Reports each policy that blocks the request for an external script, whose violation has
    /// no element. The policies are those of the script's preparation. After a redirect to a blocked
    /// `address`, the violation still names the requested URL.
    func reportScriptViolation(
        of url: URL,
        at address: URL,
        options: ScriptFetchOptions,
        under policies: ScriptPolicy
    ) {
        for (policy, elements, _) in policies.scriptPolicies {
            guard let elements,
                !elements.allowsScript(
                    address,
                    documentURL: policies.documentURL,
                    options: options,
                    resolvedBlob: address.hasScheme(.blob)
                )
            else { continue }
            reportExternalViolation(of: url, directive: "script-src-elem", policy: policy)
        }
    }

    func reportResourceViolation(_ rejection: CSPResourceRejection) {
        for policy in rejection.policies {
            reportExternalViolation(of: rejection.url, directive: rejection.directive, policy: policy)
        }
    }

    private func reportExternalViolation(of url: URL, directive: String, policy: String) {
        fetches.reporting?.recordCSPViolation(
            documentURL: location.documentURL.absoluteString,
            referrer: documentReferrer.isEmpty ? nil : documentReferrer,
            blockedURL: url.absoluteString,
            effectiveDirective: directive,
            originalPolicy: policy,
            sample: "",
            element: nil
        )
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
