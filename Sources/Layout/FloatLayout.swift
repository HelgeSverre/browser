import CoreGraphics
import Foundation
import Graphics

extension Box {
    var usesPercentageHeight: Bool {
        self["height"].contains("%") || self["min-height"].contains("%")
            || self["max-height"].contains("%") || node["height"]?.contains("%") == true
    }

    // A block laid out as a flex or grid item has no inherited float
    // context. With unchanged dimensions, making its height definite only
    // affects the height basis passed to in-flow children. Inline containers
    // can hide block descendants that participate in this same context.
    func canReuseBlockLayout(atHeight height: Double) -> Bool {
        guard display == "block", !isReplaced, preferredRatio == nil, frame.height == height else {
            return false
        }
        return children.allSatisfy {
            $0.outOfFlow || (!$0.isInlineContainer && !$0.usesPercentageHeight)
        }
    }
}

extension Engine {
    func blockWithFloats(_ box: Box, width: Double, height: Double?, parent: BlockParent?) -> Double {
        let inherited = parent?.context(for: box, width: width)
        let context = inherited ?? FloatContext(width: width)
        var y = 0.0
        var adjoining = AdjoiningMargins()
        var inlineRun: [InlineContent] = []
        var hasInFlowBox = false
        let collapseStart = inherited != nil && box.border.top == 0 && box.padding.top == 0
        let collapseEnd =
            inherited != nil && box.border.bottom == 0 && box.padding.bottom == 0
            && height == nil
        var endsWithClearance = false

        func flushInlineRun() {
            guard !inlineRun.isEmpty else { return }
            let top = y + adjoining.value
            let lineHeight = inline(
                inlineRun,
                in: box,
                y: top,
                width: width,
                floats: context.bottom > top ? context : nil
            )
            if lineHeight > 0 {
                hasInFlowBox = true
                endsWithClearance = false
                y = top + lineHeight
                adjoining = AdjoiningMargins()
            }
            inlineRun.removeAll(keepingCapacity: true)
        }

        func visit(_ child: Box, inlineContext: InlineContext? = nil) {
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
                placeFloat(child, in: context, at: y + adjoining.value, height: height)
                return
            }
            // CSS 2 §9.2.1.1: an in-flow block splits the surrounding inline
            // ancestors. Keep the original tree for painting and positioning,
            // and carry the inline context only for the runs on either side.
            if child.isInlineContainer {
                prepare(child, width: width)
                let inlineParent = InlineContext(child, parent: inlineContext)
                if inlineParent.decorated { inlineRun.append(.edge(.start, inlineParent)) }
                for item in child.children where !item.outOfFlow { visit(item, inlineContext: inlineParent) }
                if inlineParent.decorated { inlineRun.append(.edge(.end, inlineParent)) }
                return
            }
            if child.display.hasPrefix("inline") || child.node.tag == "#text" {
                inlineRun.append(.box(child, inlineContext))
                return
            }
            flushInlineRun()

            let margin = preparedMargin(of: child, available: width)
            adjoining.include(margin.top)
            let clearance = context.cleared(-.infinity, by: clearMode(of: child))
            let joinsStart = collapseStart && !hasInFlowBox && clearance <= 0
            let placement = BlockParent(
                floats: context,
                y: y,
                margins: adjoining,
                clearance: clearance,
                joining: joinsStart ? parent : nil
            )
            layout(child, width: width, height: height, parent: placement)
            let top = placement.top
            adjoining = joinsStart ? AdjoiningMargins() : placement.start
            let hasClearance = top > y + adjoining.value
            child.frame.origin = CGPoint(x: child.margin.left, y: top)
            if !hasClearance, child.frame.height == 0, child.display == "block",
                child.lines.isEmpty, !child.isReplaced
            {
                // No border, padding, line or clearance separates the margins.
                // Preserve both signed extrema until a real box ends the chain.
                adjoining.include(placement.through)
            } else {
                hasInFlowBox = true
                endsWithClearance = hasClearance && child.frame.height == 0
                y = top + child.frame.height
                adjoining = AdjoiningMargins()
            }
            adjoining.include(placement.end)
            adjoining.include(margin.bottom)
        }
        for child in box.children where !child.outOfFlow { visit(child) }
        flushInlineRun()

        if !hasInFlowBox, inherited != nil, box.extras.height == 0, box.display == "block",
            height == nil || height == 0
        {
            parent?.through = adjoining
            return 0
        }
        if collapseEnd, !endsWithClearance {
            parent?.end = adjoining
            return y
        }
        let normalFlowBottom = y + adjoining.value
        return inherited == nil ? max(normalFlowBottom, context.bottom) : normalFlowBottom
    }
}

extension Engine {
    struct FloatRecord {
        let side: FloatSide
        var marginBox: CGRect
    }

    enum FloatSide { case left, right }

    enum ClearMode { case none, left, right, both }

    struct FloatSpan {
        var left: Double
        var right: Double
        var width: Double { max(0, right - left) }
    }

    final class BlockParent {
        let floats: FloatContext
        let firstFloat: Int
        let y: Double
        let clearance: Double
        let joined: BlockParent?
        var start: AdjoiningMargins
        var end = AdjoiningMargins()
        var through = AdjoiningMargins()

        // CSS 2 §8.3.1: the first in-flow child's margin joins the parent's
        // even when the parent has clearance. Resolve this shared edge before
        // measuring descendant lines against any floats.
        var top: Double { joined == nil ? max(y + start.value, clearance) : 0 }

        init(
            floats: FloatContext,
            y: Double,
            margins: AdjoiningMargins,
            clearance: Double,
            joining parent: BlockParent?
        ) {
            self.floats = floats
            firstFloat = floats.count
            self.y = y
            self.clearance = clearance
            start = margins
            joined = parent?.joined ?? parent
            if let joined {
                let oldTop = joined.top
                joined.start.include(margins)
                floats.moveFloats(from: joined.firstFloat, by: joined.top - oldTop)
            }
        }

        func context(for box: Box, width: Double) -> FloatContext? {
            guard box.display == "block", box.node.tag != "html",
                !box.overflow.scrollable
            else { return nil }
            let offset = CGPoint(
                x: box.margin.left + box.border.left + box.padding.left,
                y: box.border.top + box.padding.top
            )
            return floats.nested(at: offset, width: width, placement: self)
        }
    }

    // CSS 2 §9.5 and §10.6.7: float margin boxes belong to the formatting
    // context. Descendants query them relative to their own content origin.
    struct FloatContext {
        private final class Storage {
            var records: [FloatRecord] = []
            var bottom = -Double.infinity
        }

        let width: Double
        private let offset: CGPoint
        private let edge: BlockParent?
        private var origin: CGPoint {
            CGPoint(x: offset.x, y: offset.y + (edge?.top ?? 0))
        }
        private let storage: Storage
        var count: Int { storage.records.count }
        var bottom: Double { storage.bottom - origin.y }

        init(width: Double) {
            self.width = width
            offset = .zero
            edge = nil
            storage = Storage()
        }

        private init(width: Double, offset: CGPoint, edge: BlockParent, storage: Storage) {
            self.width = width
            self.offset = offset
            self.edge = edge
            self.storage = storage
        }

        func nested(at inset: CGPoint, width: Double, placement: BlockParent) -> Self {
            let base = placement.joined == nil ? origin : offset
            let point = CGPoint(x: base.x + inset.x, y: base.y + inset.y)
            return Self(width: width, offset: point, edge: placement.joined ?? placement, storage: storage)
        }

        func span(at y: Double, lineHeight: Double) -> FloatSpan {
            let probe = CGRect(x: origin.x, y: y + origin.y, width: width, height: max(1 / 64, lineHeight))
            var left = 0.0
            var right = width
            for record in storage.records where record.marginBox.intersects(probe) {
                switch record.side {
                case .left: left = max(left, record.marginBox.maxX - origin.x)
                case .right: right = min(right, record.marginBox.minX - origin.x)
                }
            }
            return FloatSpan(left: min(width, left), right: max(0, right))
        }

        func cleared(_ y: Double, by clear: ClearMode) -> Double {
            guard clear != .none else { return y }
            var result = y
            for record in storage.records
            where clear == .both || (record.side == .left && clear == .left)
                || (record.side == .right && clear == .right)
            {
                result = max(result, record.marginBox.maxY - origin.y)
            }
            return result
        }

        func nextBottom(after y: Double) -> Double? {
            storage.records.lazy.map { $0.marginBox.maxY - origin.y }.filter { $0 > y }.min()
        }

        func add(_ record: FloatRecord) {
            let bounds = record.marginBox.offsetBy(dx: origin.x, dy: origin.y)
            storage.records.append(FloatRecord(side: record.side, marginBox: bounds))
            storage.bottom = max(storage.bottom, bounds.maxY)
        }

        // A float may precede the first in-flow child. Its local frame stays
        // fixed when the child's margin moves their common ancestor.
        func moveFloats(from start: Int, by delta: Double) {
            guard delta != 0, start < count else { return }
            for index in start..<count {
                storage.records[index].marginBox.origin.y += delta
            }
            storage.bottom = storage.records.map { $0.marginBox.maxY }.max() ?? -.infinity
        }
    }
}

extension Engine {
    fileprivate func placeFloat(
        _ child: Box,
        in context: FloatContext,
        at initialY: Double,
        height: Double?
    ) {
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
                layout(
                    child,
                    width: availableContent,
                    height: height,
                    forcedWidth: max(0, preferred - margin.horizontal)
                )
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

    fileprivate func floatOuterWidth(_ child: Box, available: Double, containingWidth: Double) -> Double {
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

    fileprivate func preparedMargin(of child: Box, available: Double) -> Edges {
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

    fileprivate func blockifyFloat(_ box: Box) {
        switch box.display {
        case "inline": box.display = "block"
        case "inline-table": box.display = "table"
        case "inline-flex": box.display = "flex"
        case "inline-grid": box.display = "grid"
        default: break
        }
    }

    fileprivate func clearMode(of box: Box) -> ClearMode {
        switch box["clear"].lowercased() {
        case "left", "inline-start": return .left
        case "right", "inline-end": return .right
        case "both": return .both
        default: return .none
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
