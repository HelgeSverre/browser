extension Node {
    package var isHTMLDetails: Bool {
        namespace == .html && tag == "details"
    }

    /// HTML §4.11.1. The first direct HTML `<summary>` child acts as the
    /// disclosure summary for a `<details>` element.
    package var disclosureSummary: Node? {
        guard isHTMLDetails else { return nil }
        return children.first { $0.namespace == .html && $0.tag == "summary" }
    }

    package var isDisclosureSummary: Bool {
        namespace == .html && tag == "summary" && parent?.disclosureSummary === self
    }

    /// HTML §4.11.1. Close any other open `<details>` in the same tree sharing
    /// the same non-empty `name` attribute.
    func enforceExclusiveDetailsGroup() {
        guard isHTMLDetails, self["open"] != nil, let group = self["name"], !group.isEmpty else { return }
        let treeRoot = root(composed: false)
        for peer in treeRoot.descendants
        where peer !== self && peer.isHTMLDetails && peer["open"] != nil && peer["name"] == group {
            peer.updateAttribute(QualifiedName("open"), value: nil)
        }
    }

    func detailsOpenAttributeChanged(wasOpen: Bool) {
        let isOpen = self["open"] != nil
        guard wasOpen != isOpen else { return }
        if isOpen { enforceExclusiveDetailsGroup() }
        nodeDocument?.selectorRevision &+= 1
        nodeDocument?.selectorStateDidChange?(true)
        nodeDocument?.queueToggleEvent?(
            self,
            .details,
            ToggleEventDetails(
                oldState: wasOpen ? "open" : "closed",
                newState: isOpen ? "open" : "closed"
            )
        )
    }

    /// HTML §4.11.2. Activating a `<details>` element's first `<summary>` child
    /// toggles the parent's `open` attribute.
    func activateDisclosureSummary() {
        guard isDisclosureSummary, let details = parent else { return }
        if details["open"] != nil {
            details.updateAttribute(QualifiedName("open"), value: nil)
        } else {
            details.updateAttribute(QualifiedName("open"), value: "")
        }
    }
}
