import CoreGraphics
import DOM

/// CSS Scroll Anchoring 1 §2. The selected anchor node and its unscrolled top edge in document
/// coordinates prior to relayout.
package struct ScrollAnchor {
    package weak var node: Node?
    package let offsetY: Double

    package init(node: Node, offsetY: Double) {
        self.node = node
        self.offsetY = offsetY
    }
}

extension LayoutEngine {
    /// Selects the viewport scroll anchor per CSS Scroll Anchoring 1 §2.1–§2.2.
    /// Returns `nil` when `viewport.scroll <= 0` or viewport anchoring is suppressed
    /// (`overflow-anchor: none` on the root or `<body>` element).
    package func scrollAnchor(in viewport: LayoutViewport) -> ScrollAnchor? {
        guard viewport.scroll > 0, viewport.size.height > 0, allowsScrollAnchoring else {
            return nil
        }
        return selectScrollAnchor(
            in: root,
            frame: root.frame,
            scrollTop: viewport.scroll,
            viewportHeight: viewport.size.height
        )
    }

    /// Computes the adjusted viewport scroll offset per CSS Scroll Anchoring 1 §3.
    /// Preserves `previousScroll` when `previousScroll <= 0`, anchoring is suppressed,
    /// or the anchor node is no longer eligible.
    package func anchoredScrollOffset(
        for anchor: ScrollAnchor,
        from previousScroll: Double,
        viewportHeight: Double
    ) -> Double {
        guard previousScroll > 0, allowsScrollAnchoring, let node = anchor.node else {
            return previousScroll
        }
        let maxScroll = max(0, contentHeight - viewportHeight)
        guard let updatedY = anchorOffsetY(of: node, in: root, frame: root.frame) else {
            return max(0, min(maxScroll, previousScroll))
        }
        let delta = updatedY - anchor.offsetY
        return max(0, min(maxScroll, previousScroll + delta))
    }

    private func isAnchorCandidateExcluded(_ box: Box) -> Bool {
        !box.allowsScrollAnchoring
            || box.displayKind.isNone
            || box.positioning == .fixed
            || box.positioning == .sticky
            || box.isViewportFixed
            || box.isTopLayer
    }

    private func isSelectableAnchorNode(_ box: Box) -> Bool {
        guard !box.isGenerated else { return false }
        let tag = box.node.tag.lowercased()
        return tag != "#text" && tag != "#document" && tag != "html" && tag != "body"
    }

    private func selectScrollAnchor(
        in box: Box,
        frame: CGRect,
        scrollTop: Double,
        viewportHeight: Double
    ) -> ScrollAnchor? {
        guard !isAnchorCandidateExcluded(box) else { return nil }
        let viewportBottom = scrollTop + viewportHeight
        let hasArea = frame.width > 0 && frame.height > 0
        let intersects = hasArea && frame.maxY > scrollTop && frame.minY < viewportBottom
        let isRootContainer =
            box === root || box.node.tag.lowercased() == "html"
            || box.node.tag.lowercased() == "body"

        if intersects && !isRootContainer {
            let fullyVisible = frame.minY >= scrollTop && frame.maxY <= viewportBottom
            if fullyVisible && isSelectableAnchorNode(box) {
                return ScrollAnchor(node: box.node, offsetY: Double(frame.minY))
            }
        }

        // If this box clips vertically and lies wholly outside the viewing region,
        // none of its descendants can be visible in the scrollport.
        if !isRootContainer && box.overflow.clipsY && !intersects {
            return nil
        }

        let content = box.formattingContent(in: frame)
        for child in box.children {
            let childFrame = child.positionedFrame(at: content.origin, containingBlockSize: content.size)
            if let found = selectScrollAnchor(
                in: child,
                frame: childFrame,
                scrollTop: scrollTop,
                viewportHeight: viewportHeight
            ) {
                return found
            }
        }

        if intersects && isSelectableAnchorNode(box) {
            return ScrollAnchor(node: box.node, offsetY: Double(frame.minY))
        }
        return nil
    }

    private func anchorOffsetY(of target: Node, in box: Box, frame: CGRect) -> Double? {
        guard !isAnchorCandidateExcluded(box) else { return nil }
        if !box.isGenerated && box.node === target {
            guard frame.width > 0 || frame.height > 0 else { return nil }
            return Double(frame.minY)
        }
        let content = box.formattingContent(in: frame)
        for child in box.children {
            let childFrame = child.positionedFrame(at: content.origin, containingBlockSize: content.size)
            if let offset = anchorOffsetY(of: target, in: child, frame: childFrame) {
                return offset
            }
        }
        return nil
    }
}
