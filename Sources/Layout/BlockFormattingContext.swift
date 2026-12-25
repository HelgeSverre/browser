import CSS
import Foundation

extension Box {
    /// CSS 2 §9.4.1 and CSS Containment 2 §3. Floats outside such a box cannot shorten its
    /// lines, and its own floats and child margins stay inside it.
    var establishesFormattingContext: Bool {
        if display != "block" && display != "list-item" { return true }
        return overflow.scrollable || isReplaced || isFlowButton || hasLayoutContainment
            || select != nil || usesTextControl || nativeControlSize != nil
            || node.namespace == .html && ["hr", "fieldset", "img"].contains(node.tag)
    }
}

extension ComputedStyle {
    /// `content-visibility` turns on the same containment as `contain: content`.
    var hasLayoutContainment: Bool {
        if let value = self["contain"], value != "none" {
            let effects = ["layout", "paint", "content", "strict"]
            if splitWhitespace(value.lowercased()).contains(where: effects.contains) { return true }
        }
        return self["content-visibility"].map { ["auto", "hidden"].contains($0.lowercased()) } == true
    }
}

extension Engine {
    /// CSS 2 §9.5. The border box of a formatting context must not overlap a float's margin box.
    /// Narrow an automatic width to the space that the floats leave over the whole height of the
    /// box. Move the box below a float only when it cannot fit beside it.
    func layoutBesideFloats(
        _ box: Box,
        in floats: FloatContext,
        height: Double?,
        parent: BlockParent
    ) -> CGPoint {
        let width = floats.width
        let margin = box.margin
        let minimum = box.isTable ? minimumContentWidth(of: box, width: width) : 0
        var y = parent.top
        while true {
            var span = floats.span(at: y, lineHeight: 0)
            while true {
                // The margins can lie behind the floats.
                let left = max(margin.left, span.left)
                let available = max(0, min(width - margin.right, span.right) - left)
                layout(
                    box,
                    width: width,
                    height: height,
                    availableWidth: max(minimum, available),
                    parent: parent
                )
                let covered = floats.span(at: y, lineHeight: box.frame.height)
                let isNarrower = covered.left > span.left || covered.right < span.right
                if box.frame.width <= available || !span.isNarrowed(in: width) && !isNarrower {
                    guard isNarrower else {
                        let start = box["margin-left"] == "auto" ? box.margin.left : 0
                        return CGPoint(x: left + start, y: y)
                    }
                    // A narrower box can be taller and reach further floats.
                    span.left = max(span.left, covered.left)
                    span.right = min(span.right, covered.right)
                    continue
                }
                break
            }
            // Below the last float the full width is available again.
            guard let next = floats.nextBottom(after: y) else {
                return CGPoint(x: box.margin.left, y: y)
            }
            y = next
        }
    }
}

extension Engine.FloatSpan {
    fileprivate func isNarrowed(in width: Double) -> Bool { left > 0 || right < width }
}

extension Edges {
    /// The space beside a formatting context's border box that shares its line with floats, whose
    /// total width is `floats`. The margin on the side of a float can lie behind it.
    func besideFloats(width floats: Double, left hasLeft: Bool, right hasRight: Bool) -> Double {
        switch (hasLeft, hasRight) {
        case (true, false): max(floats, left) + right
        case (false, true): left + max(floats, right)
        default: max(floats, horizontal)
        }
    }
}
