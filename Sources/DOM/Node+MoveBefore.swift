extension Node {
    /// DOM §4.2.3 pre-move validity without mutating the tree.
    package func validatePreMove(_ node: Node, before child: Node?) throws(InsertionError) {
        guard isParentNode else { throw .hierarchyRequest }
        guard node.root(composed: true) === root(composed: true) else { throw .hierarchyRequest }
        guard node.isElement || node.isCharacterData else { throw .hierarchyRequest }
        guard !node.isHostIncludingInclusiveAncestor(of: self) else { throw .hierarchyRequest }
        if let child, child.parent !== self { throw .notFound }
        if tag == "#document" {
            if node.isText { throw .hierarchyRequest }
            if node.isElement {
                if children.contains(where: \.isElement) { throw .hierarchyRequest }
                if let child {
                    if child.tag == "#doctype" { throw .hierarchyRequest }
                    if let index = children.firstIndex(where: { $0 === child }),
                        children[(index + 1)...].contains(where: { $0.tag == "#doctype" })
                    {
                        throw .hierarchyRequest
                    }
                }
            }
        }
    }

    /// DOM §4.2.3 atomic state-preserving move (`ParentNode.moveBefore`).
    package func moveChild(_ node: Node, before child: Node?) throws(InsertionError) {
        try validatePreMove(node, before: child)
        guard let oldParent = node.parent,
            let oldIndex = oldParent.children.firstIndex(where: { $0 === node })
        else {
            throw .hierarchyRequest
        }
        let referenceChild = child === node ? node.nextSibling : child
        let oldPreviousSibling = oldIndex > 0 ? oldParent.children[oldIndex - 1] : nil
        let oldNextSibling =
            oldParent.children.indices.contains(oldIndex + 1) ? oldParent.children[oldIndex + 1] : nil

        // Pre-remove steps for observers, iterators and live ranges.
        node.installTransientMutationRegistrations(from: oldParent)
        oldParent.prepareToRemove(node)
        oldParent.notifyRangesWillRemove(node, at: oldIndex)

        oldParent.children.remove(at: oldIndex)
        if oldParent.tag == "textarea", oldParent.valueState == nil { oldParent.clampTextSelection() }

        let insertIndex =
            referenceChild.flatMap { sibling in children.firstIndex { $0 === sibling } } ?? children.endIndex
        let newPreviousSibling = insertIndex > 0 ? children[insertIndex - 1] : nil
        node.parent = self
        children.insert(node, at: insertIndex)
        if tag == "textarea", valueState == nil { clampTextSelection() }
        notifyRangesDidInsert(at: insertIndex, count: 1)

        oldParent.slotChildrenChanged()
        if oldParent !== self { slotChildrenChanged() }
        Self.updateOptionsForMove(node, from: oldParent, to: self)
        updateRadioGroups(adding: [node], removing: [])

        oldParent.queueMutation(
            DOMMutation(
                type: .childList,
                target: oldParent,
                removedNodes: [node],
                previousSibling: oldPreviousSibling,
                nextSibling: oldNextSibling,
                isAtomicMove: true
            )
        )
        queueMutation(
            DOMMutation(
                type: .childList,
                target: self,
                addedNodes: [node],
                previousSibling: newPreviousSibling,
                nextSibling: referenceChild,
                isAtomicMove: true
            )
        )
    }
}
