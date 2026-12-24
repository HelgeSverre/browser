extension Node {
    /// HTML §4.10.4. Disabled controls are still labelable.
    package var isLabelable: Bool {
        guard namespace == .html else { return false }
        switch tag {
        case "button", "meter", "output", "progress", "select", "textarea": return true
        case "input": return inputType != "hidden"
        default: return isFormAssociatedCustomElement
        }
    }

    /// The first ID match wins even if it is the wrong kind of element.
    func firstElementInTree(withID id: String) -> Node? {
        guard !id.isEmpty else { return nil }
        let tree = root(composed: false)
        if tree.isElement && tree["id"]?.utf8.elementsEqual(id.utf8) == true { return tree }
        return tree.descendants.first { $0.isElement && $0["id"]?.utf8.elementsEqual(id.utf8) == true }
    }

    package var labeledControl: Node? {
        guard namespace == .html, tag == "label" else { return nil }
        if let id = self["for"] {
            guard let first = firstElementInTree(withID: id), first.isLabelable else { return nil }
            return first
        }
        return descendants.first(where: \.isLabelable)
    }

    package var labels: [Node] {
        guard isLabelable else { return [] }
        let tree = root(composed: false)
        // Resolve duplicate IDs at most once for all the explicit labels.
        let id = self["id"]
        lazy var first = id.flatMap { firstElementInTree(withID: $0) }
        return ([tree] + tree.descendants).filter { label in
            guard label.namespace == .html, label.tag == "label" else { return false }
            if let value = label["for"] {
                return id?.utf8.elementsEqual(value.utf8) == true && first === self
            }
            return label.contains(self) && label.labeledControl === self
        }
    }

    /// Use the original event path. Interactive descendants and their children
    /// never activate an enclosing label, even if a listener moves them.
    static func activationControl(on path: [DOMEventTarget], bubbles: Bool) -> Node? {
        for case let node as Node in path {
            if node.namespace == .html {
                switch node.tag {
                case "label", "button": return node
                case "summary" where node.isDisclosureSummary: return node
                case "input" where node.inputType != "hidden": return node
                default: break
                }
            }
            if !bubbles || node.isInteractiveContent { return nil }
        }
        return nil
    }

    private var isInteractiveContent: Bool {
        guard namespace == .html else { return false }
        switch tag {
        case "a": return self["href"] != nil
        case "audio", "video": return self["controls"] != nil
        case "button", "details", "embed", "iframe", "label", "select", "textarea": return true
        case "img": return self["usemap"] != nil || self["controls"] != nil
        case "input": return inputType != "hidden"
        default: return false
        }
    }
}
