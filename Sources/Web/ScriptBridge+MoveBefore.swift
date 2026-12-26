import DOM
import JavaScript

extension ScriptBridge {
    func installMoveBefore(on prototype: JSHostInterface, for kind: ParentNodeKind) {
        prototype.method("moveBefore", length: 2) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let parent = try wrappedParent(receiver, as: kind)
            guard arguments.count >= 2 else { throw JSError.type("Missing argument to moveBefore") }
            let node = try treeNode(from: arguments[0])
            let referenceValue: JSValue? =
                switch arguments[1] {
                case .null, .undefined: nil
                case let value: value
                }
            let child = try referenceValue.flatMap(treeNode(from:))
            // An Attr is a Node for Web IDL, but has no place in the tree.
            // Preserve the DOM pre-move order: root, type and ancestor checks precede reference parentage.
            guard let node else {
                throw Node.InsertionError.hierarchyRequest.exception
            }
            guard referenceValue == nil || child != nil else {
                if node.root(composed: true) !== parent.root(composed: true)
                    || !(node.isElement || node.isCharacterData)
                    || node.isHostIncludingInclusiveAncestor(of: parent)
                {
                    throw Node.InsertionError.hierarchyRequest.exception
                }
                throw Node.InsertionError.notFound.exception
            }
            try moveNode(node, into: parent, before: child)
            return .undefined
        }
    }

    func moveNode(_ node: Node, into parent: Node, before child: Node?) throws {
        // A same-origin caller can move nodes within another document. Run
        // reactions, focus reconciliation and frame bookkeeping in that realm.
        if parent.nodeDocument !== document, let frames, let page = frames.owner(of: parent),
            let owner = try page.scriptRealm(using: frames.session)
        {
            let affectsLocalSheets =
                node.root(composed: true) === document
                && (node.parent?.isInsideStyleElement == true || node.containsStyleSheetAffectingNode)
            try owner.moveNode(node, into: parent, before: child)
            if affectsLocalSheets { authorSheets.invalidate() }
            invalidateLayout()
            return
        }
        let affectsSheets =
            node.containsStyleSheetAffectingNode
            || node.parent?.isInsideStyleElement == true
            || parent.isInsideStyleElement
        let reactions = customElements.moveReactions(node, into: parent)
        do {
            try parent.moveChild(node, before: child)
        } catch {
            throw error.exception
        }
        if affectsSheets, isInRenderedDocument(parent) { authorSheets(for: parent).invalidate() }
        invalidateLayout()
        if parent.root(composed: true) === document {
            focus.reconcile()
            if let page = frames?.owner(of: parent),
                page.inlineFrames.values.contains(where: {
                    node.isHostIncludingInclusiveAncestor(of: $0.element)
                })
            {
                page.synchronizeDocument()
            }
        }
        reactions?()
    }
}
