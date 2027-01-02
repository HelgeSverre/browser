import DOM

extension LayoutEngine {
    /// Rebuild a plain text-bearing child without walking every unaffected box.
    ///
    /// The enclosing document still lays out afterwards: an intrinsic text
    /// change can wrap, move following content, or change scroll geometry.
    /// This narrow path only avoids reconstructing the unrelated subtrees.
    package func reflowTextSubtree(in element: Node) -> Bool {
        guard !requiresPaintRebuild, !engine.hasQueryContainers, !engine.hasAutoContentVisibility,
            engine.timeline?.needsBoxSync != true
        else { return false }

        var pending = [root]
        while let parent = pending.popLast() {
            if let index = parent.children.firstIndex(where: { $0.node === element }) {
                let child = parent.children[index]
                // Rebuilding formatting children is only safe when this is an
                // ordinary direct child of an unflattened block container.
                // Tables, generated content and anonymous boxes require the
                // broader reflow path to restore their formatting structure.
                guard parent.node.namespace == .html,
                    parent.displayKind == .block || parent.displayKind.isFlex || parent.displayKind.isGrid,
                    parent.childrenBeforeFlattening == nil, !parent.isAnonymousBox, !parent.isGenerated,
                    parent.node.tag != "details",
                    !parent.children.contains(where: {
                        $0.displayKind == .contents || $0.isGenerated || $0.isAnonymousBox
                            || $0.pseudoElement != nil
                    }),
                    child.node.namespace == .html, child.pseudoElement == nil,
                    !child.isAnonymousBox, !child.isGenerated, !child.isTopLayer, !child.isReplaced,
                    !child.isTable, !child.displayKind.isTablePart, !child.displayKind.isRuby,
                    !child.floatSideKind.isFloating,
                    child.positioning == .static || child.positioning == .relative
                else { return false }

                let replacement = engine.build(element, parent: parent)
                guard replacement.displayKind == child.displayKind,
                    replacement.positioning == child.positioning,
                    replacement.childrenBeforeFlattening == nil,
                    !replacement.isAnonymousBox, !replacement.isGenerated,
                    !replacement.children.contains(where: { $0.isGenerated || $0.isAnonymousBox })
                else { return false }
                parent.children[index] = replacement
                reflowAfterStyleChange()
                return true
            }
            pending.append(contentsOf: parent.children)
        }
        return false
    }
}
