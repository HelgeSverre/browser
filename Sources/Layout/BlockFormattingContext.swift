import CSS
import Foundation

extension Box {
    /// CSS 2 §9.4.1 and CSS Containment 2 §3. Floats outside such a box cannot shorten its
    /// lines, and its own floats and child margins stay inside it.
    var establishesFormattingContext: Bool {
        if displayKind != .block && displayKind != .listItem { return true }
        return overflow.scrollable || isReplaced || isFlowButton || hasLayoutContainment
            || isMultiColumn || select != nil || usesTextControl || nativeControlSize != nil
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
    /// The size of a formatting context depends only on these values during one layout.
    struct BesideFloatsKey: Hashable {
        let box: ObjectIdentifier
        let width: Double
        let height: Double?
        let available: Double
    }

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
        let own =
            intrinsicKeywordWidth(of: box, width: width, available: 0) ?? box.dimension("width", width)
        let content = box.isTable ? minimumContentWidth(of: box, width: width) : 0
        // No float makes the box narrower than this, so skip the places where it cannot fit.
        let least = box.clampWidth(own ?? content, in: width)
        // Floats do not narrow a natural width. Negative margins widen a box without any space.
        let natural = box.isReplaced && !box.fillsAvailableWidth ? width - margin.horizontal : content
        let minimum = max(natural, -margin.horizontal)
        var y = parent.top
        while true {
            var span = floats.span(at: y, lineHeight: 0)
            while !span.isNarrowed(in: width) || least <= span.width {
                let isNarrowed = span.isNarrowed(in: width)
                // The margins can lie behind the floats.
                let left = isNarrowed ? max(margin.left, span.left) : margin.left
                let right = isNarrowed ? min(width - margin.right, span.right) : width - margin.right
                let available = max(minimum, right - left)
                let key = BesideFloatsKey(
                    box: ObjectIdentifier(box),
                    width: width,
                    height: height,
                    available: available
                )
                // Nested contexts are measured again for each width of the outer one. Remember the
                // sizes, or the work doubles at every level.
                let known = besideFloatsSizes[key]
                if known == nil {
                    layout(box, width: width, height: height, availableWidth: available, parent: parent)
                    besideFloatsSizes[key] = box.frame.size
                }
                let size = known ?? box.frame.size
                guard !isNarrowed || size.width <= span.width else { break }
                let covered = floats.span(at: y, lineHeight: size.height)
                guard covered.left > span.left || covered.right < span.right else {
                    if known != nil {
                        layout(
                            box,
                            width: width,
                            height: height,
                            availableWidth: available,
                            parent: parent
                        )
                    }
                    let start = box["margin-left"] == "auto" ? box.margin.left : 0
                    return CGPoint(x: left + start, y: y)
                }
                // A narrower box can be taller and reach further floats.
                span.left = max(span.left, covered.left)
                span.right = min(span.right, covered.right)
            }
            guard let next = floats.nextBottom(after: y) else {
                layout(
                    box,
                    width: width,
                    height: height,
                    availableWidth: max(minimum, width - margin.horizontal),
                    parent: parent
                )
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
