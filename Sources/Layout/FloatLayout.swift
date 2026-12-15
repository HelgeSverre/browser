import CoreGraphics
import Foundation
import Graphics

// CSS 2.2 §9.5 floats are maintained per block formatting context.  The
// context records the margin boxes of direct float children, because margins
// participate in the available horizontal space for following content.
extension Engine {
    func blockWithFloats(_ box: Box, width: Double, height: Double?) -> Double {
        var context = FloatContext(width: width)
        var y = 0.0
        var adjoining = AdjoiningMargins()
        var inlineRun: [Box] = []
        var hasInFlowBox = false

        func flushInlineRun() {
            guard !inlineRun.isEmpty else { return }
            let top = y + adjoining.value
            let span = context.span(at: top, lineHeight: box.lineHeight)
            let beforeCommand = box.lines.count
            let beforeLink = box.interactionFragments.count
            let lineHeight = inline(inlineRun, in: box, y: top, width: span.width)
            shiftInlineOutput(
                box,
                commandsFrom: beforeCommand,
                linksFrom: beforeLink,
                by: span.left
            )
            shiftAtomicInlineFrames(inlineRun, by: span.left)
            if lineHeight > 0 {
                hasInFlowBox = true
                y = top + lineHeight
                adjoining = AdjoiningMargins()
            }
            inlineRun.removeAll(keepingCapacity: true)
        }

        for child in box.children where !child.outOfFlow {
            // Float participation is determined before inline collection.
            // CSS 2.2 blockifies an inline-level floated box, so an inline
            // `span { float:left }` establishes a block-level float rather
            // than becoming part of this line's inline formatting context.
            if floatSide(of: child) != nil {
                flushInlineRun()
                blockifyFloat(child)
                // A preceding in-flow end margin moves a following float's
                // margin box. The float remains out of flow, so retain the
                // pending margin for a later ordinary sibling.
                placeFloat(child, in: &context, at: y + adjoining.value, height: height)
                continue
            }
            if child.display.hasPrefix("inline") || child.node.tag == "#text" {
                inlineRun.append(child)
                continue
            }
            flushInlineRun()

            let margin = preparedMargin(of: child, available: width)
            adjoining.include(margin.top)
            let hypothetical = y + adjoining.value
            let top = context.cleared(hypothetical, by: clearMode(of: child))

            if isTransparentFloatCarrier(child) {
                // Floats in a block that shares its parent's formatting context
                // can occupy the same row as subsequent sibling floats.
                let origin = CGPoint(x: margin.left, y: top)
                child.frame = CGRect(x: origin.x, y: origin.y, width: width - margin.horizontal, height: 0)
                for grandchild in child.flow where floatSide(of: grandchild) != nil {
                    blockifyFloat(grandchild)
                    placeFloat(grandchild, in: &context, at: top, height: height)
                    grandchild.frame.origin.x -= origin.x
                    grandchild.frame.origin.y -= origin.y
                }
                adjoining.include(margin.bottom)
                continue
            }

            // A normal-flow block box keeps its containing block's width and
            // can paint behind floats. Its inline descendants are handled by
            // their own formatting context. Restricting this border box to the
            // open float span would incorrectly shrink its background/border.
            layout(child, width: width, height: height)
            // CSS 2 §10.3.3 distributes positive space to automatic margins
            // once the block's used width (including min/max constraints) is known.
            let remaining = max(0, width - child.frame.width - child.margin.horizontal)
            if child["margin-left"] == "auto" {
                child.margin.left = child["margin-right"] == "auto" ? (remaining / 2).layoutUnit() : remaining
            }
            if child["margin-right"] == "auto" {
                child.margin.right = remaining - (child["margin-left"] == "auto" ? child.margin.left : 0)
            }
            child.frame.origin = CGPoint(x: child.margin.left, y: top)
            if top == hypothetical, child.frame.height == 0, child.display == "block",
                child.lines.isEmpty, !child.isReplaced {
                // No border, padding, line or clearance separates the margins.
                // Preserve both signed extrema until a real box ends the chain.
                adjoining.include(child.emptyMargins)
            } else {
                hasInFlowBox = true
                y = top + child.frame.height
                adjoining = AdjoiningMargins()
            }
            adjoining.include(margin.bottom)
        }
        flushInlineRun()

        let containsFloats = box.display == "flow-root" || box.display == "inline-block"
            || box.display == "table-cell" || box.outOfFlow || floatSide(of: box) != nil
            || ["hidden", "scroll", "auto"].contains(box["overflow"]) || box.node.tag == "html"
        if !hasInFlowBox, !containsFloats, box.extras.height == 0, box.display == "block",
           context.records.isEmpty, height == nil || height == 0 {
            box.emptyMargins = adjoining
            return 0
        }
        let normalFlowBottom = y + adjoining.value
        return containsFloats || !hasInFlowBox ? max(normalFlowBottom, context.bottom) : normalFlowBottom
    }
}

private extension Engine {
    struct FloatRecord {
        let side: FloatSide
        let marginBox: CGRect
    }

    enum FloatSide { case left, right }

    enum ClearMode { case none, left, right, both }

    struct FloatSpan {
        var left: Double
        var right: Double
        var width: Double { max(0, right - left) }
    }

    struct FloatContext {
        let width: Double
        var records: [FloatRecord] = []

        var bottom: Double { records.map { Double($0.marginBox.maxY) }.max() ?? 0 }

        func span(at y: Double, lineHeight: Double) -> FloatSpan {
            let probe = CGRect(x: 0, y: y, width: width, height: max(1 / 64, lineHeight))
            let active = records.filter { $0.marginBox.intersects(probe) }
            let left = active.filter { $0.side == .left }.map { Double($0.marginBox.maxX) }.max() ?? 0
            let right = active.filter { $0.side == .right }.map { Double($0.marginBox.minX) }.min() ?? width
            return FloatSpan(left: min(width, max(0, left)), right: min(width, max(0, right)))
        }

        func cleared(_ y: Double, by clear: ClearMode) -> Double {
            guard clear != .none else { return y }
            return records
                .filter { clear == .both || ($0.side == .left && clear == .left) || ($0.side == .right && clear == .right) }
                .filter { Double($0.marginBox.maxY) > y }
                .map { Double($0.marginBox.maxY) }
                .max() ?? y
        }

        func nextBottom(after y: Double) -> Double? {
            records
                .map { Double($0.marginBox.maxY) }
                .filter { $0 > y }
                .min()
        }

        mutating func add(_ record: FloatRecord) { records.append(record) }
    }

    func placeFloat(_ child: Box, in context: inout FloatContext, at initialY: Double, height: Double?) {
        guard let side = floatSide(of: child) else { return }
        let margin = preparedMargin(of: child, available: context.width)
        var y = context.cleared(initialY, by: clearMode(of: child))

        while true {
            let span = context.span(at: y, lineHeight: max(1, child.lineHeight))
            let availableContent = max(0, span.width - margin.horizontal)
            let preferred = floatOuterWidth(child, available: span.width, containingWidth: context.width)
            if preferred > span.width, span.width < context.width, let next = context.nextBottom(after: y) {
                y = next
            } else {
                layout(child, width: availableContent, height: height, forcedWidth: max(0, preferred - margin.horizontal))
                let outerWidth = Double(child.frame.width) + margin.horizontal
                let x: Double
                switch side {
                case .left: x = span.left + margin.left
                case .right: x = span.right - outerWidth + margin.left
                }
                child.frame.origin = CGPoint(x: x, y: y + margin.top)
                let marginBox = CGRect(
                    x: child.frame.minX - margin.left,
                    y: child.frame.minY - margin.top,
                    width: child.frame.width + margin.horizontal,
                    height: child.frame.height + margin.vertical
                )
                context.add(FloatRecord(side: side, marginBox: marginBox))
                return
            }
        }
    }

    func floatOuterWidth(_ child: Box, available: Double, containingWidth: Double) -> Double {
        if let specified = child.dimension("width", containingWidth) {
            return specified + child.margin.horizontal
        }
        // The full preferred width is an intentionally conservative substitute
        // for min/max-content sizing until independent intrinsic contributions
        // are represented. Clamping it produces the CSS shrink-to-fit result
        // for normal text, images, and legacy fixed-width descendants.
        let preferred = intrinsic(child, width: max(containingWidth, 1)) + child.margin.horizontal
        return min(max(0, available), max(0, preferred))
    }

    func preparedMargin(of child: Box, available: Double) -> Edges {
        prepare(child, width: available)
        return child.margin
    }

    func floatSide(of box: Box) -> FloatSide? {
        switch box["float"].lowercased() {
        case "left", "inline-start": return .left
        case "right", "inline-end": return .right
        default: return nil
        }
    }

    func blockifyFloat(_ box: Box) {
        switch box.display {
        case "inline": box.display = "block"
        case "inline-table": box.display = "table"
        case "inline-flex": box.display = "flex"
        case "inline-grid": box.display = "grid"
        default: break
        }
    }

    func isTransparentFloatCarrier(_ box: Box) -> Bool {
        let directFlow = box.flow
        guard !directFlow.isEmpty,
              directFlow.allSatisfy({ floatSide(of: $0) != nil }),
              !box.display.contains("flex"), !box.display.contains("grid"), box.display != "table",
              !["hidden", "scroll", "auto", "clip"].contains(box["overflow"]),
              box["position"].isEmpty || box["position"] == "static",
              box["clear"].isEmpty || box["clear"] == "none",
              box["height"].isEmpty || box["height"] == "auto"
        else { return false }
        return box.margin.horizontal == 0 && box.margin.vertical == 0
            && box.padding.horizontal == 0 && box.padding.vertical == 0
            && box.border.horizontal == 0 && box.border.vertical == 0
    }

    func clearMode(of box: Box) -> ClearMode {
        switch box["clear"].lowercased() {
        case "left", "inline-start": return .left
        case "right", "inline-end": return .right
        case "both": return .both
        default: return .none
        }
    }

    func shiftInlineOutput(_ box: Box, commandsFrom commandIndex: Int, linksFrom linkIndex: Int, by x: Double) {
        guard x != 0 else { return }
        for index in commandIndex..<box.lines.count {
            box.lines[index] = box.lines[index].offset(CGPoint(x: x, y: 0))
        }
        for index in linkIndex..<box.interactionFragments.count {
            box.interactionFragments[index].0 = box.interactionFragments[index].0.offsetBy(dx: x, dy: 0)
        }
    }

    func shiftAtomicInlineFrames(_ run: [Box], by x: Double) {
        guard x != 0 else { return }
        for box in run where box.display.hasPrefix("inline") && box.node.tag != "#text" {
            box.frame.origin.x += x
        }
    }
}

/// A chain of adjoining margins collapses to the largest positive plus the
/// most negative. Combining successive pairs would lose one of those extrema.
struct AdjoiningMargins {
    private var positive = 0.0
    private var negative = 0.0
    var value: Double { positive + negative }

    mutating func include(_ margin: Double) {
        positive = max(positive, margin)
        negative = min(negative, margin)
    }

    mutating func include(_ margins: Self) {
        include(margins.positive)
        include(margins.negative)
    }
}
