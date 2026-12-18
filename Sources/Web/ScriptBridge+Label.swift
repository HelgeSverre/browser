import DOM
import JavaScript

extension ScriptBridge {
    func installLabelPrototype(_ prototype: JSHostInterface) {
        reflectString("htmlFor", attribute: "for", on: prototype, kind: .webHTMLLabelElement)
        prototype.getter("control") { [weak self] receiver in
            guard let self else { return .undefined }
            return try wrap(wrappedElement(receiver, as: .webHTMLLabelElement).labeledControl)
        }
        prototype.getter("form") { [weak self] receiver in
            guard let self else { return .undefined }
            guard let control = try wrappedElement(receiver, as: .webHTMLLabelElement).labeledControl,
                control.tag != "progress", control.tag != "meter"
            else { return .null }
            return wrap(control.formOwner)
        }
    }

    func installLabels(on prototype: JSHostInterface, kind: WebInterface) {
        let cache = JSHostSlot("labels")
        prototype.getter("labels") { [weak self] receiver in
            guard let self else { return .undefined }
            let node = try wrappedElement(from: receiver)
            guard case .object(let object) = receiver, node.htmlInterface == kind else {
                throw JSError.type("Expected an \(kind.rawValue)")
            }
            guard node.isLabelable else { return .null }
            if let list = cache[object] { return list }
            let list = makeCollection(.nodeList, owner: object) { node.labels }
            cache[object] = list
            return list
        }
    }
}
