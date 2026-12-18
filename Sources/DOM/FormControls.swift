extension Node {
    /// HTML §4.10. Listed built-in elements include image buttons. The
    /// historical image exception applies to form.elements alone.
    package var isListedControl: Bool {
        guard namespace == .html else { return false }
        switch tag {
        case "button", "fieldset", "input", "object", "output", "select", "textarea": return true
        default: return false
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
        formControls(includingImage: nil)
    }

    package func formControls(includingImage submitter: Node?) -> [Node] {
        // All explicit associations to this form resolve the same ID. Check
        // the first match once per read, including possible non-form matches.
        let id = self["id"]
        lazy var ownsID = id.map { firstElementInTree(withID: $0) === self } ?? false
        return root(composed: false).descendants.filter { control in
            guard control.isListedControl,
                control === submitter || control.tag != "input" || control.inputType != "image"
            else {
                return false
            }
            let owner = control.formOwner { reference in
                id?.utf8.elementsEqual(reference.utf8) == true && ownsID ? self : nil
            }
            return owner === self
        }
    }
}
