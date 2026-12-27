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

extension Box {
    /// Whether a block container lays this in-flow child out as a block, not as inline content.
    fileprivate var isBlockLevelInFlow: Bool {
        !(isInlineContainer || displayKind == .inline || displayKind.isInlinePrefixed
            || node.tag == "#text" || isWordBreakOpportunity)
    }

    /// `margin` without the edges that the parent's `margin-trim` removes. An `auto` margin
    /// keeps its used value.
    func trimmingMargins(_ margin: Edges) -> Edges {
        guard !trimmedMargins.isEmpty else { return margin }
        var result = margin
        if trimmedMargins.contains(.top), self["margin-top"] != "auto" { result.top = 0 }
        if trimmedMargins.contains(.right), self["margin-right"] != "auto" { result.right = 0 }
        if trimmedMargins.contains(.bottom), self["margin-bottom"] != "auto" { result.bottom = 0 }
        if trimmedMargins.contains(.left), self["margin-left"] != "auto" { result.left = 0 }
        return result
    }
}

extension Engine {
    /// CSS Box 4 §3.1 `margin-trim` on a block container: the first and last in-flow block-level
    /// children lose their block-start and block-end margins, and every in-flow block-level child
    /// loses its inline-start and inline-end margins. Inline content, floats and out-of-flow boxes
    /// keep theirs. Horizontal writing modes only.
    func trimChildMargins(of box: Box, excluding legend: Box?) {
        var trim = box.style.marginTrimKind
        if box.style.writingModeKind.isVertical { trim = [] }
        guard !trim.isEmpty || box.trimsChildMargins else { return }
        box.trimsChildMargins = !trim.isEmpty
        let inFlow = box.children.filter {
            $0 !== legend && !$0.isOutsideMarker && !$0.outOfFlow && floatSide(of: $0) == nil
                && !$0.isCollapsibleWhitespace
        }
        let rtl = box.style.directionKind.isRTL
        let inlineStart: TrimmedEdges = rtl ? .right : .left
        let inlineEnd: TrimmedEdges = rtl ? .left : .right
        for child in box.children {
            var edges: TrimmedEdges = []
            if let position = inFlow.firstIndex(where: { $0 === child }), child.isBlockLevelInFlow {
                if trim.contains(.inlineStart) { edges.insert(inlineStart) }
                if trim.contains(.inlineEnd) { edges.insert(inlineEnd) }
                if trim.contains(.blockStart), position == 0 { edges.insert(.top) }
                if trim.contains(.blockEnd), position == inFlow.count - 1 { edges.insert(.bottom) }
            }
            if child.trimmedMargins != edges {
                child.trimmedMargins = edges
                child.preparedState = nil
            }
        }
    }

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
        parent: BlockParent,
        isRTL: Bool = false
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
                    let leftAuto = box["margin-left"] == "auto"
                    let rightAuto = box["margin-right"] == "auto"
                    if isRTL, !leftAuto, !rightAuto {
                        return CGPoint(x: right - box.frame.width, y: y)
                    }
                    let start = leftAuto ? box.margin.left : 0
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
                let leftAuto = box["margin-left"] == "auto"
                let rightAuto = box["margin-right"] == "auto"
                let x =
                    isRTL && !leftAuto && !rightAuto
                    ? width - box.frame.width - margin.right
                    : box.margin.left
                return CGPoint(x: x, y: y)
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
