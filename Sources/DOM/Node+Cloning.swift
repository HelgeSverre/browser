import Platform

extension Node {
    package enum CloneError: Error {
        case shadowRoot, limitExceeded
    }

    /// DOM §4.4. Only the root of a successful clone is exposed to script.
    package func clone(in document: Node?, subtree: Bool, step: () throws -> Void) throws -> Node {
        guard shadowOptions == nil else { throw CloneError.shadowRoot }
        let stack = NativeStackLimit()

        func copyChildren(of source: Node, into target: Node) throws {
            for child in source.children {
                let copy = try duplicate(child, in: target.nodeDocument, deep: true)
                copy.parent = target
                target.children.append(copy)
            }
            if target.namespace == .html, target.tag == "select" {
                target.updateOptions(adding: target.children, removing: [])
            }
        }

        func duplicate(_ source: Node, in document: Node?, deep: Bool) throws -> Node {
            try step()
            let shadow = source.shadowRoot
            let options = shadow?.shadowOptions
            let cloneShadow = options?.clonable == true
            guard stack.hasSpace else { throw CloneError.limitExceeded }
            let copy = Node(
                tag: source.tag,
                namespace: source.namespace,
                attributes: source.attributeList,
                domData: source.domData
            )
            copy.ownerDocument = document
            copy.checkedState = source.checkedState
            copy.valueState = source.valueState
            if source.cryptographicNonce != copy.cryptographicNonce {
                copy.cryptographicNonce = source.cryptographicNonce
            }
            copy.prefix = source.prefix
            copy.quirksMode = source.quirksMode
            copy.xmlMetadata = source.xmlMetadata
            if source.namespace == .html, source.tag == "script" {
                // HTML §4.12.1 propagates already-started, but never parser ownership.
                copy.forceAsync = source["async"] == nil
                if source.scriptState == .started || source.scriptState == .parserStarted {
                    copy.scriptState = .started
                }
            }
            if deep {
                if let content = source.templateContents, let target = copy.templateContents {
                    try copyChildren(of: content, into: target)
                }
                try copyChildren(of: source, into: copy)
            }
            // A clonable shadow tree is deep-cloned even for a shallow host copy.
            if cloneShadow, let shadow, var options {
                options.declarative = false
                if let root = copy.attachShadow(options) {
                    try copyChildren(of: shadow, into: root)
                    root.assignSlots()
                }
            }
            return copy
        }

        return try duplicate(self, in: document, deep: subtree)
    }
}
