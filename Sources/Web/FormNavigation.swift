import DOM
import Foundation
import Networking

/// Only the immutable request crosses the boundary between a Page and a tab.
/// The request keeps its own initiator and CSP even when a different frame loads it.
package struct FormNavigation: Sendable, Equatable {
    package let url: URL
    package let source: URL
    let post: FormPost?
    let referrerPolicy: ReferrerPolicy
    let opaqueInitiator: Bool
    private let actions: [CSPSourceList]

    init(_ submission: FormSubmission, from page: Page, form: Node, policy: ScriptPolicy) {
        self.url = submission.url
        source = page.url
        opaqueInitiator = page.sandboxedOrigin
        post = submission.post
        actions = policy.formActions
        let relations = form["rel"]?.asciiLowercased.split { " \t\n\r\u{c}".contains($0) }
        referrerPolicy = relations?.contains("noreferrer") == true ? .noReferrer : policy.referrerPolicy
    }

    func allows(_ destination: URL) -> Bool {
        destination.isWebAddress && destination.user == nil && destination.password == nil
            && actions.allSatisfy { $0.allowsExternal(destination, documentURL: source) }
    }
}

/// A form has one planned navigation. Resolve the target before returning to
/// script, but defer starting the request until the current task has finished.
struct PlannedSubmission {
    let form: Node
    let frame: Node?
    let request: FormNavigation
}

extension Page {
    func planSubmission(_ form: Node, bridge: ScriptBridge) throws {
        guard permitsForms, !url.isFileURL,
            let data = try bridge.constructFormData(form),
            form.root(composed: true) === document,
            let submission = FormSubmission(
                form: form,
                documentURL: url,
                baseURL: linkBaseURL,
                entries: data.entries
            )
        else { return }
        let request = FormNavigation(submission, from: self, form: form, policy: bridge.policy)
        guard request.allows(request.url) else { return }
        let frame: Node?
        switch submission.target.asciiLowercased {
        case "", "_self": frame = nil
        case "_parent", "_top":
            guard inlineFrameContext.ancestorURLs.isEmpty else { return }
            frame = nil
        case "_blank": return
        default:
            if submission.target == inlineFrameContext.name {
                frame = nil
            } else {
                guard
                    let destination = document.descendants.first(where: {
                        $0.namespace == .html && $0.tag == "iframe" && $0["name"] == submission.target
                    })
                else { return }
                frame = destination
            }
        }
        plannedSubmissions.removeAll { $0.form === form }
        plannedSubmissions.append(PlannedSubmission(form: form, frame: frame, request: request))
    }

    func takeFrameSubmissions() -> [ObjectIdentifier: FormNavigation] {
        var byFrame = [ObjectIdentifier: FormNavigation]()
        for submission in plannedSubmissions {
            if let frame = submission.frame {
                byFrame[ObjectIdentifier(frame)] = submission.request
            } else {
                scripts?.location.pending = .submit(submission.request)
            }
        }
        plannedSubmissions.removeAll()
        return byFrame
    }
}
