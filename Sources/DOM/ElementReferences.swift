extension Node {
    /// HTML §2.6.2. An element reference attribute can point at elements
    /// without an ID. The references are weak, and the next change of the
    /// content attribute replaces them.
    ///
    /// The stored list may also contain elements outside the caller's scope.
    /// `referencedElements` filters them on each read, so a target becomes
    /// visible again when it returns to a reachable tree.
    package func setExplicitReferences(_ elements: [Node]?, for attribute: String) {
        explicitReferences[attribute] = elements?.map(WeakNode.init)
    }

    /// The elements an element reference attribute resolves to, or nil when
    /// the attribute is absent. IDs are resolved in this node's own tree.
    package func referencedElements(_ attribute: String) -> [Node]? {
        if let explicit = explicitReferences[attribute] {
            return explicit.compactMap(\.node).filter(isInReferenceScope)
        }
        guard let value = self[attribute] else { return nil }
        return value.split(whereSeparator: { " \t\n\r\u{C}".contains($0) }).compactMap {
            firstElementInTree(withID: String($0))
        }
    }

    /// As above for an attribute that names one element. Its whole value is the ID.
    package func referencedElement(_ attribute: String) -> Node? {
        if let explicit = explicitReferences[attribute] {
            return explicit.first?.node.flatMap { isInReferenceScope($0) ? $0 : nil }
        }
        return self[attribute].flatMap(firstElementInTree(withID:))
    }

    /// A reference may lead to the same tree or to one that contains this
    /// node's shadow host, but never into a shadow tree of its own.
    func isInReferenceScope(_ target: Node) -> Bool {
        let targetRoot = target.root(composed: false)
        var root = self.root(composed: false)
        while root !== targetRoot {
            guard root.shadowOptions != nil, let host = root.documentFragmentHost else { return false }
            root = host.root(composed: false)
        }
        return true
    }

    /// ARIA in HTML. The content attribute overrides the default semantics
    /// that a custom element supplied through its ElementInternals.
    package func ariaValue(_ attribute: String) -> String? {
        self[attribute] ?? customElementState?.ariaDefaults[attribute]?.text
    }

    /// The elements that script supplied for an ARIA relation, either on the
    /// element or as a default of its internals. Nil leaves the content attribute in charge.
    package func ariaReferenceOverride(_ attribute: String) -> [Node]? {
        if explicitReferences[attribute] != nil { return referencedElements(attribute) }
        return self[attribute] == nil ? defaultReferences(for: attribute) : nil
    }
}
