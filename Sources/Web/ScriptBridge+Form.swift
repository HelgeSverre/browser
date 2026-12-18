import DOM
import JavaScript

extension ScriptBridge {
    func constructFormData(_ form: Node, submitter: Node? = nil) throws -> ScriptFormData? {
        let id = ObjectIdentifier(form)
        guard let prototypes = fetches.bodyPrototypes, case .object(let receiver) = wrap(form),
            constructingForms.insert(id).inserted
        else { return nil }
        defer { constructingForms.remove(id) }
        let entries = FormSubmission.entries(of: form, submitter: submitter)
        let data = ScriptFormData(entries, in: context, filePrototype: prototypes.file)
        let wrapper = context.makeHostObject(prototype: prototypes.formData)
        wrapper.hostState = data
        try events.dispatchFormData(.object(wrapper), on: receiver)
        return data
    }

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
            try bridge.wrappedElement(receiver, as: kind)
        }

        reflectString("name", on: prototype, kind: kind)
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
        reflectString("target", on: prototype, kind: kind)
        reflectString("acceptCharset", attribute: "accept-charset", on: prototype, kind: kind)
        reflectBoolean("noValidate", on: prototype, kind: kind)
        for name in ["action", "method", "enctype", "encoding"] {
            let attribute = name == "encoding" ? "enctype" : name
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let form = try owner(self, receiver)
                    switch attribute {
                    case "method": return .string(form.formMethod.rawValue)
                    case "enctype": return .string(form.formEnctype.rawValue)
                    default:
                        guard let action = form["action"], !action.isEmpty else {
                            return .string(documentMetadata(for: form.ownerDocument)?.address ?? "")
                        }
                        return reflectedURL(action, of: form)
                    }
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let form = try owner(self, receiver)
                    form.setAttribute(attribute, value: try context.string(value))
                    attributeDidChange(attribute, on: form)
                }
            )
        }
        prototype.getter("length") { [weak self] receiver in
            guard let self else { return .undefined }
            return .number(Double(try owner(self, receiver).formControls.count))
        }
        prototype.method("reset", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            try owner(self, receiver).resetForm()
            return .undefined
        }
        prototype.method("submit", length: 0) { [weak self] receiver, _ in
            guard let self else { return .undefined }
            let form = try owner(self, receiver)
            guard form.root(composed: true) === document else { return .undefined }
            try submitForm?(form)
            return .undefined
        }
    }

    func installButtonPrototype(_ prototype: JSHostInterface) {
        prototype.accessor(
            "type",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let type = try wrappedElement(receiver, as: .webHTMLButtonElement)["type"]?.asciiLowercased
                switch type {
                case "reset": return .string("reset")
                case "button": return .string("button")
                default: return .string("submit")
                }
            },
            set: { [weak self] receiver, value in
                guard let self else { return }
                let node = try wrappedElement(receiver, as: .webHTMLButtonElement)
                node.setAttribute("type", value: try context.string(value))
                attributeDidChange("type", on: node)
            }
        )
        reflectBoolean("disabled", on: prototype, kind: .webHTMLButtonElement)
    }
}
