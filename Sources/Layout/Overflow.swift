import DOM
import Foundation

/// A document keeps positions across layout tree replacements without retaining removed nodes.
package final class ElementScrollOffsets {
    private let revealedRows = NSMapTable<Node, Node>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .weakMemory
    )

    /// A new cursor or script selection should come into view. Reflowing
    /// an unchanged list must preserve a user's wheel position.
    func revealRow(in box: Box, viewport: CGRect) -> Double {
        let row =
            box.children.first { $0.node.userActionState.contains(.listBoxCursor) }
            ?? box.children.first { $0.node.optionSelected }
        guard row?.node !== revealedRows.object(forKey: box.node) else { return 0 }
        revealedRows.setObject(row?.node, forKey: box.node)
        return row?.frame.verticalRevealOffset(in: viewport) ?? 0
    }

    private let positions = NSMapTable<Node, NSValue>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )

    package init() {}

    subscript(node: Node) -> CGPoint {
        get { positions.object(forKey: node)?.pointValue ?? .zero }
        set {
            if newValue == .zero {
                positions.removeObject(forKey: node)
            } else {
                positions.setObject(NSValue(point: newValue), forKey: node)
            }
        }
    }
}

struct Overflow {
    let clipsX: Bool
    let clipsY: Bool
    let scrollable: Bool
    let allowsWheelX: Bool
    let allowsWheelY: Bool

    init(style: [String: String]) {
        let x = style["overflow-x"] ?? "visible"
        let y = style["overflow-y"] ?? "visible"
        clipsX = x != "visible"
        clipsY = y != "visible"
        allowsWheelX = x == "auto" || x == "scroll"
        allowsWheelY = y == "auto" || y == "scroll"
        // The cascade computes both axes as scrollable when either one is.
        scrollable = allowsWheelX || allowsWheelY || x == "hidden" || y == "hidden"
    }

    func clip(_ padding: CGRect) -> CGRect {
        if clipsX && clipsY { return padding }
        // Keep the visible axis open across the supported CSS coordinate range.
        let extent = 33_554_432.0
        return CGRect(
            x: clipsX ? padding.minX : -extent,
            y: clipsY ? padding.minY : -extent,
            width: clipsX ? padding.width : extent * 2,
            height: clipsY ? padding.height : extent * 2
        )
    }
}

extension Box {
    var clipsContents: Bool { overflow.clipsX || overflow.clipsY }

    func resolveOverflow(offsets: ElementScrollOffsets) {
        // Line advances and child frames start at the content edge. Comparing
        // with the content size preserves the trailing padding at the far edge.
        let used = contentBox(in: frame).size
        for child in children {
            child.resolveOverflow(offsets: offsets)
            if child.positioning == .fixed { continue }
            let right =
                child.overflow.clipsX
                ? 0 : max(0, child.overflowExtent.width - child.padding.right - child.border.right)
            let below = child.overflow.clipsY ? 0 : child.overflowExtent.height
            overflowExtent.width = max(overflowExtent.width, child.frame.maxX + right - used.width)
            overflowExtent.height = max(overflowExtent.height, child.frame.maxY + below - used.height)
        }
        guard overflow.scrollable, !isReplaced, !isGenerated else { return }
        let previous = offsets[node]
        var desired = previous
        if select != nil, node.isListBox {
            desired.y += offsets.revealRow(in: self, viewport: CGRect(origin: previous, size: used))
        }
        scrollOffset = clampedOffset(desired)
        if scrollOffset != previous { offsets[node] = scrollOffset }
    }

    func clampedOffset(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, point.x), overflowExtent.width), y: min(max(0, point.y), overflowExtent.height))
    }

    func scrolledContent(in frame: CGRect) -> CGRect {
        contentBox(in: frame).offsetBy(dx: -scrollOffset.x, dy: -scrollOffset.y)
    }
}

/// Shared only by hits and focus targets in the same painted subtree.
final class ScrollPort {
    let box: Box
    let bounds: CGRect
    let parent: ScrollPort?
    let clip: CGRect
    let acceptsWheel: Bool

    init(box: Box, bounds: CGRect, parent: ScrollPort?) {
        self.box = box
        self.bounds = bounds
        self.parent = parent
        acceptsWheel =
            box.overflow.allowsWheelX && box.overflowExtent.width > 0
            || box.overflow.allowsWheelY && box.overflowExtent.height > 0
            || parent?.acceptsWheel == true
        clip = parent?.clip.intersection(bounds) ?? bounds
    }

    func ancestor(of id: ObjectIdentifier) -> ScrollPort? {
        id == ObjectIdentifier(box.node) ? parent : self
    }
}

extension CGRect {
    package func verticalRevealOffset(in viewport: CGRect) -> Double {
        revealOffset(in: viewport).dy
    }

    package func revealOffset(in viewport: CGRect) -> CGVector {
        guard !isNull, !viewport.isNull else { return .zero }
        func nearest(_ start: CGFloat, _ end: CGFloat) -> CGFloat {
            if start < 0, end < 0 { return max(start, end) }
            if start > 0, end > 0 { return min(start, end) }
            return 0
        }
        return CGVector(
            dx: nearest(minX - viewport.minX, maxX - viewport.maxX),
            dy: nearest(minY - viewport.minY, maxY - viewport.maxY)
        )
    }
}
