import DOM
import JavaScript

extension ScriptBridge {
    func installDocumentForms(_ prototype: JSHostInterface) {
        let cache = JSHostSlot("forms")
        prototype.getter("forms") { [weak self] receiver in
            guard let self, case .object(let object) = receiver else {
                throw JSError.type("Expected a Document")
            }
            let document = try wrappedParent(receiver, as: .document)
            if let forms = cache[object] { return forms }
            let forms = makeCollection(owner: object) {
                document.descendants.filter { $0.namespace == .html && $0.tag == "form" }
            }
            cache[object] = forms
            return forms
        }
    }

    func installFormPrototype(_ prototype: JSHostInterface, kind: WebInterface) {
        func owner(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let element = try bridge.wrappedElement(from: receiver)
            guard element.htmlInterface == kind else { throw JSError.type("Expected a \(kind.rawValue)") }
            return element
        }

        prototype.accessor(
            "name",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .string(try owner(self, receiver)["name"] ?? "")
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let element = try owner(self, receiver)
                element.setAttribute("name", value: try context.string(value))
                attributeDidChange("name", on: element)
            }
        )
        if kind != .webHTMLFormElement {
            prototype.getter("form") { [weak self] receiver in
                guard let self else { return .undefined }
                return try wrap(owner(self, receiver).formOwner)
            }
        }
        guard kind == .webHTMLFormElement || kind == .webHTMLFieldSetElement else { return }
        let cache = JSHostSlot("elements")
        prototype.getter("elements") { [weak self] receiver in
            guard let self, case .object(let object) = receiver else {
                throw JSError.type("Expected a \(kind.rawValue)")
            }
            let element = try owner(self, receiver)
            if let elements = cache[object] { return elements }
            let elements: JSValue
            if kind == .webHTMLFormElement {
                elements = makeCollection(.formControls, owner: object) { element.formControls }
            } else {
                elements = makeCollection(owner: object) { element.descendants.filter(\.isListedControl) }
            }
            cache[object] = elements
            return elements
        }

        guard kind == .webHTMLFormElement else { return }
        prototype.getter("length") { [weak self] receiver in
            guard let self else { return .undefined }
            return .number(Double(try owner(self, receiver).formControls.count))
        }
        prototype.method("reset", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try owner(self, receiver).resetForm()
            return .undefined
        }
    }

    func installButtonPrototype(_ prototype: JSHostInterface) {
        func button(_ bridge: ScriptBridge, _ receiver: JSValue) throws -> Node {
            let node = try bridge.wrappedElement(from: receiver)
            guard node.htmlInterface == .webHTMLButtonElement else {
                throw JSError.type("Expected an HTMLButtonElement")
            }
            return node
        }
        prototype.accessor(
            "type",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let type = try button(self, receiver)["type"]?.asciiLowercased
                switch type {
                case "reset": return .string("reset")
                case "button": return .string("button")
                default: return .string("submit")
                }
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                try button(self, receiver).setAttribute("type", value: context.string(value))
                needsLayout = true
            }
        )
        prototype.accessor(
            "disabled",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                return .boolean(try button(self, receiver)["disabled"] != nil)
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try button(self, receiver)
                if value.isTruthy {
                    node.setAttribute("disabled", value: "")
                } else {
                    node.removeAttribute("disabled")
                }
                needsLayout = true
            }
        )
    }
}
