import DOM
import Foundation

/// A document keeps positions across layout tree replacements without retaining removed nodes.
package final class ElementScrollOffsets {
    private let positions = NSMapTable<Node, NSNumber>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )

    package init() {}

    subscript(node: Node) -> Double {
        get { positions.object(forKey: node)?.doubleValue ?? 0 }
        set {
            if newValue == 0 {
                positions.removeObject(forKey: node)
            } else {
                positions.setObject(NSNumber(value: newValue), forKey: node)
            }
        }
    }
}

struct Overflow {
    let clipsX: Bool
    let clipsY: Bool
    let scrollable: Bool
    let allowsWheel: Bool

    init(style: [String: String]) {
        let x = style["overflow-x"] ?? "visible"
        let y = style["overflow-y"] ?? "visible"
        clipsX = x != "visible"
        clipsY = y != "visible"
        allowsWheel = y == "auto" || y == "scroll"
        scrollable = allowsWheel || y == "hidden"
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
        // Visible descendants contribute to the scroll area up to the next clip.
        let used = frame.height - extras.height
        for child in children {
            child.resolveOverflow(offsets: offsets)
            if child["position"] == "fixed" { continue }
            let extra = child.overflow.clipsY ? 0 : child.overflowBelow
            overflowBelow = max(overflowBelow, child.frame.maxY + extra - used)
        }
        guard overflow.scrollable, !isReplaced, !isGenerated else { return }
        let previous = offsets[node]
        scrollOffset = min(previous, overflowBelow)
        if scrollOffset != previous { offsets[node] = scrollOffset }
    }

    func scrolledContent(in frame: CGRect) -> CGRect {
        contentBox(in: frame).offsetBy(dx: 0, dy: -scrollOffset)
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
        acceptsWheel = box.overflow.allowsWheel || parent?.acceptsWheel == true
        clip = parent?.clip.intersection(bounds) ?? bounds
    }

    func ancestor(of id: ObjectIdentifier) -> ScrollPort? {
        id == ObjectIdentifier(box.node) ? parent : self
    }
}

extension CGRect {
    package func verticalRevealOffset(in viewport: CGRect) -> Double {
        guard !isNull, !viewport.isNull else { return 0 }
        let top = minY - viewport.minY
        let bottom = maxY - viewport.maxY
        if top < 0, bottom < 0 { return max(top, bottom) }
        if top > 0, bottom > 0 { return min(top, bottom) }
        return 0
    }
}
