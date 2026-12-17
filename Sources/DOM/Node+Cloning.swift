extension Node {
    package enum CloneError: Error {
        case shadowRoot, limitExceeded
    }

    /// DOM §4.4. Only the root of a successful clone is exposed to script.
    /// Bound the entire operation, including unwrapped descendants and hosted fragments.
    package func clone(
        in document: Node?,
        subtree: Bool,
        remainingNodes: inout Int,
        step: () throws -> Void
    ) throws -> Node {
        guard shadowOptions == nil else { throw CloneError.shadowRoot }
        var remaining = remainingNodes

        func copyChildren(of source: Node, into target: Node, depth: Int) throws {
            for child in source.children {
                let copy = try duplicate(child, in: target.nodeDocument, deep: true, depth: depth + 1)
                copy.parent = target
                target.children.append(copy)
            }
            if target.namespace == .html, target.tag == "select" {
                target.updateOptions(adding: target.children, removing: [])
            }
        }

        func duplicate(_ source: Node, in document: Node?, deep: Bool, depth: Int) throws -> Node {
            try step()
            let shadow = source.shadowRoot
            let options = shadow?.shadowOptions
            let cloneShadow = options?.clonable == true
            let count =
                1 + source.attributeList.entries.count + (source.templateContents == nil ? 0 : 1)
                + (cloneShadow ? 1 : 0)
            guard depth <= Self.maximumTreeDepth, count <= remaining else { throw CloneError.limitExceeded }
            remaining -= count
            let copy = Node(
                tag: source.tag,
                namespace: source.namespace,
                attributes: source.attributeList,
                data: source.data
            )
            copy.ownerDocument = document
            copy.checkedState = source.checkedState
            copy.valueState = source.valueState
            copy.prefix = source.prefix
            copy.quirksMode = source.quirksMode
            copy.doctypeIdentifiers = source.doctypeIdentifiers
            if source.namespace == .html, source.tag == "script" {
                // HTML §4.12.1 propagates already-started, but never parser ownership.
                copy.forceAsync = source["async"] == nil
                if source.scriptState == .started || source.scriptState == .parserStarted {
                    copy.scriptState = .started
                }
            }
            if deep {
                if let content = source.templateContents, let target = copy.templateContents {
                    try copyChildren(of: content, into: target, depth: depth + 1)
                }
                try copyChildren(of: source, into: copy, depth: depth)
            }
            // A clonable shadow tree is deep-cloned even for a shallow host copy.
            if cloneShadow, let shadow, let options, let root = copy.attachShadow(options) {
                try copyChildren(of: shadow, into: root, depth: depth + 1)
                root.assignSlots()
            }
            return copy
        }

        let result = try duplicate(self, in: document, deep: subtree, depth: 1)
        remainingNodes = remaining
        return result
    }
}
