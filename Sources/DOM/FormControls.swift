package enum FormSubmissionTrigger {
    case direct
    case request(Node?)
}

extension Node {
    /// HTML §4.10. Listed built-in elements include image buttons. The
    /// historical image exception applies to form.elements alone.
    package var isListedControl: Bool {
        guard namespace == .html else { return false }
        switch tag {
        case "button", "fieldset", "input", "object", "output", "select", "textarea": return true
        default: return isFormAssociatedCustomElement
        }
    }

    package var formOwner: Node? {
        formOwner { id in
            guard let first = firstElementInTree(withID: id), first.namespace == .html, first.tag == "form"
            else { return nil }
            return first
        }
    }

    private func formOwner(resolving lookup: (String) -> Node?) -> Node? {
        if let id = self["form"], root(composed: true).tag == "#document" { return lookup(id) }
        var ancestor = parent
        while let node = ancestor {
            if node.namespace == .html && node.tag == "form" { return node }
            ancestor = node.parent
        }
        return nil
    }

    package var formControls: [Node] {
        ownedControls { $0.tag != "input" || $0.inputType != "image" }
    }

    package var allFormControls: [Node] {
        ownedControls { _ in true }
    }

    private func ownedControls(where include: (Node) -> Bool) -> [Node] {
        // All explicit associations to this form resolve the same ID. Check
        // the first match once per read, including possible non-form matches.
        let id = self["id"]
        lazy var ownsID = id.map { firstElementInTree(withID: $0) === self } ?? false
        return root(composed: false).descendants.filter { control in
            guard control.isListedControl, include(control) else { return false }
            let owner = control.formOwner { reference in
                id?.utf8.elementsEqual(reference.utf8) == true && ownsID ? self : nil
            }
            return owner === self
        }
    }

    package var isFormSubmitter: Bool {
        guard namespace == .html else { return false }
        switch tag {
        case "input": return inputType == "submit" || inputType == "image"
        case "button":
            switch self["type"]?.asciiLowercased {
            case "button", "reset": return false
            case "submit": return true
            default: return self["command"] == nil && self["commandfor"] == nil && parent?.tag != "select"
            }
        default: return false
        }
    }

    package var blocksImplicitSubmission: Bool {
        guard namespace == .html, tag == "input" else { return false }
        switch inputType {
        case "text", "search", "url", "tel", "email", "password", "number": return true
        default: return false
        }
    }

    /// The activation behavior of buttons. A button that belongs to a form acts
    /// on it, and only a plain button reaches its command or popover target.
    func activateFormButton(from target: Node?) throws(DOMEventError) {
        guard !isDisabledFormControl else { return }
        if self["type"]?.asciiLowercased == "reset" {
            if let form = formOwner {
                try form.resetForm()
                if tag == "button" { return }
            }
        } else if isFormSubmitter, let form = formOwner {
            nodeDocument?.submitForm?(form, .request(self))
            return
        } else if tag == "button", formOwner != nil, self["type"]?.asciiLowercased != "button" {
            return
        }
        guard !activateCommand() else { return }
        activatePopoverTarget(from: target)
    }
}
