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
    /// The address holds an answer that the server asked the browser to hide.
    package let isSensitive: Bool
    private let actions: [CSPSourceList]

    init(_ submission: FormSubmission, from page: Page, form: Node, policy: ScriptPolicy) {
        self.url = submission.url
        source = page.url
        opaqueInitiator = page.sandboxedOrigin
        post = submission.post
        isSensitive =
            submission.url.isGeminiAddress
            && form.descendants.contains { $0.tag == "input" && $0.inputType == "password" }
        actions = policy.formActions
        let relations = form["rel"]?.asciiLowercased.split { " \t\n\r\u{c}".contains($0) }
        referrerPolicy = relations?.contains("noreferrer") == true ? .noReferrer : policy.referrerPolicy
    }

    func allows(_ destination: URL, inFrame: Bool = false) -> Bool {
        // A data URL is only a direct frame GET, never a redirect or a new top-level document.
        let local = inFrame && post == nil && url.hasScheme(.data) && destination == url
        return (destination.isNetworkNavigable || local) && destination.user == nil
            && destination.password == nil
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
    func planSubmission(_ form: Node, trigger: FormSubmissionTrigger) throws {
        guard permitsForms, form.root(composed: true) === document,
            scripts?.constructingForms.contains(ObjectIdentifier(form)) != true
        else { return }

        let submitter: Node?
        switch trigger {
        case .direct: submitter = nil
        case .request(let button):
            guard try fireSubmissionEvents(form, submitter: button),
                form.root(composed: true) === document
            else { return }
            submitter = button
        }
        let entries: [FormEntry]
        if let scripts {
            guard let data = try scripts.constructFormData(form, submitter: submitter) else { return }
            entries = data.entries
        } else {
            entries = FormSubmission.entries(of: form, submitter: submitter)
        }
        guard form.root(composed: true) === document else { return }
        let button = submitter?.isFormSubmitter == true ? submitter : nil
        if FormSubmission.Method(button?["formmethod"] ?? form["method"]) == .dialog {
            if let dialog = form.elementAncestors.first(where: \.isHTMLDialog), dialog["open"] != nil {
                let result: DOMString?
                if let button {
                    if let attr = button.attributeList[dom: QualifiedName("value")] {
                        result = attr
                    } else if button.tag == "button" {
                        result = ""
                    } else {
                        result = nil
                    }
                } else {
                    result = nil
                }
                closeDialog(dialog, returnValue: result)
            }
            return
        }
        guard !url.isFileURL,
            let policy = scripts?.policy ?? framePolicy,
            let submission = FormSubmission(
                form: form,
                documentURL: url,
                baseURL: linkBaseURL,
                entries: entries,
                submitter: submitter
            )
        else { return }
        let request = FormNavigation(submission, from: self, form: form, policy: policy)
        let frame: Node?
        switch submission.target.asciiLowercased {
        case "", "_self": frame = nil
        case "_parent", "_top":
            guard inlineFrameContext.ancestorURLs.isEmpty else { return }
            frame = nil
        case "_blank": return
        default:
            if submission.target == windowDocument.window.name {
                frame = nil
            } else {
                guard
                    let destination = document.descendants.first(where: {
                        $0.namespace == .html && ($0.tag == "iframe" || $0.tag == "frame")
                            && $0["name"] == submission.target
                    })
                else { return }
                frame = destination
            }
        }
        guard request.allows(request.url, inFrame: frame != nil) else { return }
        plannedSubmissions.removeAll { $0.form === form }
        plannedSubmissions.append(PlannedSubmission(form: form, frame: frame, request: request))
    }

    /// The guard spans validation and submit, but still permits direct submit()
    /// from either listener. Entry construction has its own reentrancy guard.
    private func fireSubmissionEvents(_ form: Node, submitter: Node?) throws -> Bool {
        let id = ObjectIdentifier(form)
        guard firingSubmissionEvents.insert(id).inserted else { return false }
        defer { firingSubmissionEvents.remove(id) }
        form.markControlsInteracted()
        if form["novalidate"] == nil, submitter?["formnovalidate"] == nil {
            let valid = try form.checkValidity { self.interaction.focus.focus($0, visible: true) }
            guard valid else { return false }
        }
        let event = DOMEvent(type: "submit", bubbles: true, cancelable: true)
        event.submitter = submitter
        event.composed = submitter != nil
        if let scripts, case .object(let receiver) = scripts.wrap(form) {
            try scripts.events.dispatchSubmit(event, on: receiver, submitter: scripts.wrap(submitter))
            return !event.defaultPrevented
        }
        return try form.dispatchEvent(event)
    }

    func takeFrameSubmissions() -> [ObjectIdentifier: FormNavigation] {
        var byFrame = [ObjectIdentifier: FormNavigation]()
        for submission in plannedSubmissions {
            if let frame = submission.frame {
                byFrame[ObjectIdentifier(frame)] = submission.request
            } else {
                location.pending = .submit(submission.request)
            }
        }
        plannedSubmissions.removeAll()
        return byFrame
    }
}
