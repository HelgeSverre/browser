import DOM
import JavaScript

extension ScriptBridge {
    func installLabelPrototype(_ prototype: JSHostInterface) {
        func label(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.htmlInterface == .webHTMLLabelElement else {
                throw JSError.type("Expected an HTMLLabelElement")
            }
            return node
        }

        prototype.accessor(
            "htmlFor",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .string(try label(self, receiver)["for"] ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try label(self, receiver)
                node.setAttribute("for", value: try context.string(value))
                needsLayout = true
            }
        )
        prototype.getter("control") { [weak self] receiver in
            guard let self else { return .undefined }
            return try wrap(label(self, receiver).labeledControl)
        }
        prototype.getter("form") { [weak self] receiver in
            guard let self else { return .undefined }
            guard let control = try label(self, receiver).labeledControl,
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
