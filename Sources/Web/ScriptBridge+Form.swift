import DOM
import JavaScript

extension ScriptBridge {
    /// SubmitEvent accepts any HTMLElement. A form operation also checks the
    /// submit button state and ownership, including on disconnected forms.
    static func submitter(_ value: JSValue, in bridge: ScriptBridge?, for form: Node? = nil) throws -> Node? {
        switch value {
        case .undefined, .null: return nil
        default: break
        }
        guard let element = try bridge?.wrappedElement(from: value), element.namespace == .html
        else { throw JSError.type("Expected an HTML element") }
        if let form {
            guard element.isFormSubmitter else { throw JSError.type("Expected a submit button") }
            guard element.formOwner === form else {
                throw JSHostException("NotFoundError", "Submitter is not owned by the form")
            }
        }
        return element
    }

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
        installSubmissionAttributes(prototype, kind: kind)
        reflectString("acceptCharset", attribute: "accept-charset", on: prototype, kind: kind)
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
            document.submitForm?(form, .direct)
            return .undefined
        }
        prototype.method("requestSubmit", length: 0) { [weak self] receiver, args in
            guard let self else { return .undefined }
            let form = try owner(self, receiver)
            let submitter = try Self.submitter(args.first ?? .undefined, in: self, for: form)
            document.submitForm?(form, .request(submitter))
            return .undefined
        }
    }

    func installSubmissionAttributes(_ prototype: JSHostInterface, kind: WebInterface) {
        let button = kind != .webHTMLFormElement
        reflectBoolean(button ? "formNoValidate" : "noValidate", on: prototype, kind: kind)
        reflectString(button ? "formTarget" : "target", on: prototype, kind: kind)
        let names =
            button
            ? ["formAction", "formMethod", "formEnctype"] : ["action", "method", "enctype", "encoding"]
        for name in names {
            let attribute = name == "encoding" ? "enctype" : name.asciiLowercased
            prototype.accessor(
                name,
                get: { [weak self] receiver in
                    guard let self else { return .undefined }
                    let node = try wrappedElement(receiver, as: kind)
                    let value = node[attribute]
                    switch attribute {
                    case "method", "formmethod":
                        return .string(button && value == nil ? "" : FormSubmission.Method(value).rawValue)
                    case "enctype", "formenctype":
                        return .string(button && value == nil ? "" : FormSubmission.Enctype(value).rawValue)
                    default:
                        guard let value, !value.isEmpty else {
                            return .string(documentMetadata(for: node.ownerDocument)?.address ?? "")
                        }
                        return reflectedURL(value, of: node)
                    }
                },
                set: { [weak self] receiver, value in
                    guard let self else { return }
                    let node = try wrappedElement(receiver, as: kind)
                    node.setAttribute(attribute, value: try context.string(value))
                    attributeDidChange(attribute, on: node)
                }
            )
        }
    }

    func installButtonPrototype(_ prototype: JSHostInterface) {
        installSubmissionAttributes(prototype, kind: .webHTMLButtonElement)
        reflectString("value", on: prototype, kind: .webHTMLButtonElement)
        prototype.accessor(
            "type",
            get: { [weak self] receiver in
                guard let self else { return .undefined }
                let button = try wrappedElement(receiver, as: .webHTMLButtonElement)
                if button["type"]?.asciiLowercased == "reset" { return .string("reset") }
                return .string(button.isFormSubmitter ? "submit" : "button")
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
