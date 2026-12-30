import CSS
import CoreGraphics
import Foundation
import Graphics

extension Box {
    var usesPercentageHeight: Bool {
        self["height"].contains("%") || self["min-height"].contains("%")
            || self["max-height"].contains("%") || node["height"]?.contains("%") == true
    }

    var isFlowButton: Bool {
        (node.tag == "button" && node.namespace == .html || node.isButtonInput)
            && !isFlex && !isGrid && !isTable
    }

    private var usesPercentageRowGap: Bool {
        let rowGap = self["row-gap"]
        let raw = rowGap.isEmpty ? self["gap"] : rowGap
        guard !raw.isEmpty, raw != "normal" else { return false }
        let parts = splitWhitespace(raw)
        return (parts.first ?? raw).contains("%")
    }

    private var hasDefaultMinHeight: Bool {
        let value = self["min-height"]
        return value.isEmpty || value == "auto" || value == "0" || value == "0px"
    }

    private var hasAutoHeight: Bool {
        let value = self["height"]
        return (value.isEmpty || value == "auto") && node["height"] == nil
    }

    private var hasNoMaxHeight: Bool {
        let value = self["max-height"]
        return value.isEmpty || value == "none"
    }

    func hasNoPercentageHeightInFlowDescendants() -> Bool {
        for child in children where !child.outOfFlow {
            if child.usesPercentageHeight { return false }
            if child.isInlineContainer && !child.hasNoPercentageHeightInFlowDescendants() {
                return false
            }
        }
        return true
    }

    private var gridRowsDependOnDefiniteHeight: Bool {
        if usesPercentageRowGap { return true }
        for property in [self["grid-template-rows"], self["grid-auto-rows"]] where !property.isEmpty {
            let lower = property.lowercased()
            if lower.contains("%") || lower.contains("fr") || lower.contains("auto-fill")
                || lower.contains("auto-fit") || lower.contains("minmax(")
                || lower.contains("fit-content(")
            {
                return true
            }
        }
        return false
    }

    private var flexDependsOnDefiniteHeight: Bool {
        if usesPercentageRowGap { return true }
        guard flexDirectionKind.isColumn else { return false }
        if flexWrapKind.wraps { return true }
        guard hasDefaultMinHeight, overflowExtent.height == 0 else { return true }
        // Making a column flex container's height definite activates flexible sizing
        // and passes a definite height basis to each in-flow item.
        for child in children where !child.outOfFlow {
            let basis = child["flex-basis"]
            if !basis.isEmpty, basis != "auto", basis != "content",
                basis != "min-content", basis != "max-content", basis != "fit-content"
            {
                return true
            }
            let grow = child["flex-grow"]
            if !grow.isEmpty, grow != "0" { return true }
            let shorthand = child["flex"]
            if !shorthand.isEmpty, shorthand != "none", shorthand != "initial" { return true }
            let shrink = child["flex-shrink"]
            if !shrink.isEmpty, shrink != "0", !child.hasNoMaxHeight { return true }
            if !child.canReuseAtCurrentHeight { return true }
        }
        return false
    }

    private var hasNonStartAlignContent: Bool {
        let raw = self["align-content"].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let alignment = BoxAlignment(raw)
        if alignment.isSafe || alignment.isUnsafe { return true }
        switch alignment.kind {
        case .normal, .stretch, .start, .flexStart, .baseline, .firstBaseline: return false
        default: return true
        }
    }

    private var canReuseAtCurrentHeight: Bool {
        guard !isReplaced, preferredRatio == nil, containment != .both,
            select == nil, !usesTextControl, nativeControlSize == nil
        else { return false }
        if displayKind == .block {
            return !isFlowButton && !hasNonStartAlignContent && hasNoPercentageHeightInFlowDescendants()
        }
        if isGrid {
            guard hasDefaultMinHeight, overflowExtent.height == 0, !gridRowsDependOnDefiniteHeight else {
                return false
            }
            let alignContent = BoxAlignment(self["align-content"])
            if !alignContent.position.isEmpty,
                alignContent.isSafe || alignContent.isUnsafe
                    || (alignContent.kind != .normal && alignContent.kind != .stretch
                        && alignContent.kind != .start && alignContent.kind != .flexStart)
            {
                return false
            }
            return children.allSatisfy { $0.outOfFlow || !$0.usesPercentageHeight }
        }
        if isFlex {
            guard !flexDependsOnDefiniteHeight else { return false }
            return children.allSatisfy { $0.outOfFlow || !$0.usesPercentageHeight }
        }
        return false
    }

    // A flex or grid item has no inherited float context. When stretching to
    // `targetHeight` cannot affect descendant sizes or positions, reuse the
    // existing layout (updating block frame height directly when growing).
    func reuseLayoutIfPossible(atHeight targetHeight: Double) -> Bool {
        guard !isReplaced, preferredRatio == nil, containment != .both,
            select == nil, !usesTextControl, nativeControlSize == nil
        else { return false }

        if display == "block" {
            guard !isFlowButton, !hasNonStartAlignContent, hasNoPercentageHeightInFlowDescendants() else {
                return false
            }
            if frame.height == targetHeight { return true }
            guard targetHeight > frame.height, overflowExtent.height == 0,
                hasAutoHeight, hasNoMaxHeight
            else { return false }
            frame.size.height = targetHeight
            overflowExtent.height = 0
            return true
        }

        guard frame.height == targetHeight else { return false }
        return canReuseAtCurrentHeight
    }
}

extension Engine {
    func blockWithFloats(_ box: Box, width: Double, height: Double?, parent: BlockParent?) -> Double {
        if box.writingModeKind.isVertical, let height,
            let extent = verticalBlocks(in: box, width: width, height: height)
        {
            return extent
        }
        let inherited = parent?.context(for: box, width: width)
        let activeFirstLine = FirstLineStyle.resolve(
            for: box,
            sheet: sheet,
            inherited: propagatedFirstLine
        )
        let ownClamp = inherited == nil ? LegacyFlexbox(box.style)?.lineClamp.map(LineClamp.init) : nil
        let context = inherited ?? FloatContext(width: width, clamp: ownClamp)
        if hasRuby, box.border.top > 0 { context.clearLastLine() }
        let outerFloats = context.count
        let clamp = context.clamp
        /// Where the last line that shows ends, and where the lines after it do.
        var clamped: Double?
        var contentBottom = 0.0
        var y = 0.0
        var adjoining = AdjoiningMargins()
        var inlineRun: [InlineContent] = []
        var hasInlineFloat = false
        var hasInlineContent = false
        var needsInlinePositions = false
        var hasInFlowBox = false
        var isFirstLine = true
        let collapseStart = inherited != nil && box.border.top == 0 && box.padding.top == 0
        let collapseEnd =
            inherited != nil && box.border.bottom == 0 && box.padding.bottom == 0
            && height == nil
        var endsWithClearance = false

        let isRTL = box.directionKind.isRTL

        // HTML §15.5.8: the first in-flow <legend> child of a <fieldset> straddles its top border.
        let renderedLegend =
            box.node.namespace == .html && box.node.tag == "fieldset"
            ? box.children.first {
                $0.node.namespace == .html && $0.node.tag == "legend"
                    && !$0.outOfFlow && floatSide(of: $0) == nil && $0.displayKind != .none
            }
            : nil
        if let legend = renderedLegend {
            layout(legend, width: width, height: nil, fitContentWidth: true)
            let legendMargin = preparedMargin(of: legend, available: width)
            let legendX = Self.blockHorizontalOffset(
                for: legend,
                textAlign: .start,
                availableWidth: width,
                isRTL: isRTL
            )
            let legendOuterHeight = legend.frame.height + legendMargin.vertical
            let borderTopInset = max(0, (legendOuterHeight - box.border.top) / 2)
            let legendBorderY =
                legendOuterHeight >= box.border.top
                ? legendMargin.top
                : (box.border.top - legendOuterHeight) / 2 + legendMargin.top
            legend.frame.origin = CGPoint(
                x: legendX,
                y: legendBorderY - (box.border.top + box.padding.top)
            )
            let notchMinX = box.border.left + box.padding.left + legendX
            box.legendLayout = FieldsetLegendLayout(
                borderTopInset: borderTopInset,
                notchMinX: notchMinX,
                notchMaxX: notchMinX + legend.frame.width,
                borderTopWidth: box.border.top
            )
            y = max(0, legendOuterHeight - box.border.top)
            hasInFlowBox = true
        }

        func flushInlineRun() {
            guard !inlineRun.isEmpty else { return }
            let top = y + adjoining.value
            let passedClamp = clamp?.isReached != false
            var lines = needsInlinePositions ? InlineLines() : nil
            let firstSource = box.textSources.count
            let firstFloat = context.count
            let floats = hasInlineFloat || context.bottom > top ? context : nil
            let lineHeight =
                hasInlineContent
                ? inline(
                    inlineRun,
                    in: box,
                    y: top,
                    width: width,
                    floats: floats,
                    startsBlock: isFirstLine,
                    spaceAbove: context.spaceAboveFirstLine(in: box),
                    clamp: clamp,
                    firstLine: isFirstLine ? activeFirstLine : nil,
                    lines: &lines
                ) : 0
            if let lines {
                placeStaticBoxes(
                    in: inlineRun,
                    of: box,
                    lines: lines,
                    sources: box.textSources[firstSource...],
                    // The margins of a box without content collapse through its start edge.
                    end: lineHeight == 0 && collapseStart && !hasInFlowBox ? y : top + lineHeight,
                    width: width,
                    floats: floats,
                    earlierFloats: firstFloat
                )
            }
            if lineHeight > 0 {
                isFirstLine = false
                hasInFlowBox = true
                endsWithClearance = false
                y = top + lineHeight
                if hasRuby { context.recordLastLine(in: box, bottom: y) }
                if let clamp, !passedClamp, clamp.isReached {
                    contentBottom = y
                    y = clamp.bottom
                    clamped = y
                }
                adjoining = AdjoiningMargins()
            }
            inlineRun.removeAll(keepingCapacity: true)
            hasInlineFloat = false
            hasInlineContent = false
            needsInlinePositions = false
        }

        func visit(_ child: Box, inlineContext: InlineContext? = nil) {
            if child === renderedLegend { return }
            if child.isOutsideMarker { return }
            if child.outOfFlow {
                inlineRun.append(.outOfFlow(child, inlineContext))
                needsInlinePositions = true
                return
            }
            if child.node.tag != "#text", floatSide(of: child) != nil {
                blockifyFloat(child)
                // CSS 2 §10.3.5 sizes a float against the containing block.
                // Its position depends on the line at its source location.
                let previousFirstLine = propagatedFirstLine
                propagatedFirstLine = nil
                defer { propagatedFirstLine = previousFirstLine }
                layout(child, width: width, height: height, fitContentWidth: true)
                inlineRun.append(.float(child))
                hasInlineFloat = true
                hasInlineContent = true
                return
            }
            // CSS 2 §9.2.1.1: an in-flow block splits the surrounding inline
            // ancestors. Keep the original tree for painting and positioning,
            // and carry the inline context only for the runs on either side.
            if child.isWordBreakOpportunity {
                inlineRun.append(.wordBreak)
                return
            }
            if child.isInlineContainer {
                prepare(child, width: width)
                child.resolveInlineOffset(in: width, height: height)
                child.inlineFragments = nil
                // Masks, clip shapes, sticky boxes and backdrop filters also need the place of the box.
                let isContainingBlock =
                    containsPositioned(in: child) || child.hasClipPath || child.hasImageMask
                    || child.positioning == .sticky || child.hasBackdropFilter
                let inlineParent = InlineContext(
                    child,
                    parent: inlineContext,
                    isContainingBlock: isContainingBlock,
                    hasRubyChild: hasRuby && child.children.contains { $0.displayKind == .ruby }
                )
                if isContainingBlock { needsInlinePositions = true }
                if inlineParent.decorated {
                    inlineRun.append(.edge(.start, inlineParent))
                    hasInlineContent = true
                }
                for item in child.children { visit(item, inlineContext: inlineParent) }
                if inlineParent.decorated {
                    inlineRun.append(.edge(.end, inlineParent))
                    hasInlineContent = true
                }
                return
            }
            if child.displayKind.isInlineLevel || child.node.tag == "#text" {
                inlineRun.append(.box(child, inlineContext))
                hasInlineContent = true
                return
            }
            flushInlineRun()
            // The block's own first line can use the padding and the spare
            // descent before it. A nested block cannot borrow that padding.
            if hasRuby, !hasInFlowBox, box.padding.top > 0 { context.clearLastLine() }
            isFirstLine = false
            clamp?.startBlock()
            let passedClamp = clamp?.isReached != false

            let margin = preparedMargin(of: child, available: width)
            adjoining.include(margin.top)
            let clearance = context.cleared(-.infinity, by: clearMode(of: child, isRTL: isRTL))
            let joinsStart = collapseStart && !hasInFlowBox && clearance <= 0
            let placement = BlockParent(
                floats: context,
                y: y,
                margins: adjoining,
                clearance: clearance,
                joining: joinsStart ? parent : nil
            )
            let origin: CGPoint
            let descendsFirstLine =
                isFirstLine && !hasInFlowBox && !child.isFlex && !child.isGrid
                && !child.isTable && !child.isReplaced && !child.isMultiColumn
            let previousFirstLine = propagatedFirstLine
            propagatedFirstLine = descendsFirstLine ? activeFirstLine : nil
            defer { propagatedFirstLine = previousFirstLine }
            if context.bottom > placement.top, child.establishesFormattingContext {
                origin = layoutBesideFloats(
                    child,
                    in: context.rectangular,
                    height: height,
                    parent: placement,
                    isRTL: isRTL
                )
            } else {
                layout(child, width: width, height: height, parent: placement)
                let x = Self.blockHorizontalOffset(
                    for: child,
                    textAlign: box.textAlignKind,
                    availableWidth: width,
                    isRTL: isRTL
                )
                origin = CGPoint(x: x, y: placement.top)
            }
            if isRTL, origin.x < 0 {
                box.startOverflow = max(box.startOverflow, -origin.x)
            }
            let top = origin.y
            adjoining = joinsStart ? AdjoiningMargins() : placement.start
            let hasClearance = top > y + adjoining.value
            child.frame.origin = origin
            if hasRuby, child.establishesFormattingContext || child.border.vertical != 0 {
                context.clearLastLine()
            }
            if !hasClearance, child.frame.height == 0, child.displayKind == .block,
                child.lines.isEmpty, !child.establishesFormattingContext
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
            if !passedClamp, clamp?.isReached == true { clamped = y }
            adjoining.include(placement.end)
            adjoining.include(margin.bottom)
        }
        trimChildMargins(of: box, excluding: renderedLegend)
        for child in box.children { visit(child) }
        flushInlineRun()
        if box.isListItem, let marker = box.markerBox, marker.isOutsideMarker {
            let bottom = placeOutsideMarker(
                marker,
                of: box,
                width: width,
                height: y,
                beside: context,
                before: outerFloats
            )
            if !hasInFlowBox, bottom > y { adjoining = AdjoiningMargins() }
            hasInFlowBox = true
            y = bottom
        }

        ownClamp?.finish()
        if let clamped, clamp?.hasMore == true {
            box.overflowExtent.height = max(contentBottom, y)
            return clamped
        }
        if !hasInFlowBox, inherited != nil, box.extras.height == 0, box.displayKind == .block,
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
        var shapeExclusion: FloatShapeExclusion? = nil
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
            guard box.node.tag != "html", !box.establishesFormattingContext else { return nil }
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
            var latestTop = -Double.infinity
            var lastLine: (box: Box, bottom: Double, localBottom: Double)?
            let clamp: LineClamp?

            init(clamp: LineClamp?) { self.clamp = clamp }
        }

        let width: Double
        private let offset: CGPoint
        private let edge: BlockParent?
        private var origin: CGPoint {
            CGPoint(x: offset.x, y: offset.y + (edge?.top ?? 0))
        }
        private let storage: Storage
        private let usesShapeExclusion: Bool
        var count: Int { storage.records.count }
        var bottom: Double { storage.bottom - origin.y }
        /// CSS 2 §9.5.1 rule 5: no later float starts above this position.
        var latestTop: Double { storage.latestTop - origin.y }
        /// The limit on the lines of the whole formatting context.
        var clamp: LineClamp? { storage.clamp }

        /// A view over the same float context that ignores `shape-outside` contours,
        /// for float-vs-float placement and BFC avoidance (CSS Shapes 1 §6.1).
        var rectangular: Self {
            Self(
                width: width,
                offset: offset,
                edge: edge,
                storage: storage,
                usesShapeExclusion: false
            )
        }

        init(width: Double, clamp: LineClamp? = nil) {
            self.width = width
            offset = .zero
            edge = nil
            storage = Storage(clamp: clamp)
            usesShapeExclusion = true
        }

        private init(
            width: Double,
            offset: CGPoint,
            edge: BlockParent?,
            storage: Storage,
            usesShapeExclusion: Bool = true
        ) {
            self.width = width
            self.offset = offset
            self.edge = edge
            self.storage = storage
            self.usesShapeExclusion = usesShapeExclusion
        }

        func nested(at inset: CGPoint, width: Double, placement: BlockParent) -> Self {
            let base = placement.joined == nil ? origin : offset
            let point = CGPoint(x: base.x + inset.x, y: base.y + inset.y)
            return Self(
                width: width,
                offset: point,
                edge: placement.joined ?? placement,
                storage: storage,
                usesShapeExclusion: usesShapeExclusion
            )
        }

        // Plain blocks share line clearance in the same formatting context.
        // Keep the position in context coordinates so an empty block between
        // lines adds space without replacing the previous line.
        func recordLastLine(in box: Box, bottom: Double) {
            storage.lastLine = (box, origin.y + bottom, bottom)
        }

        func clearLastLine() { storage.lastLine = nil }

        func spaceAboveFirstLine(in box: Box) -> Double {
            guard box.border.top == 0 else { return box.padding.top }
            let margin = max(0, edge?.start.value ?? 0)
            guard let previous = storage.lastLine else { return box.padding.top + margin }
            var gap = origin.y - previous.bottom
            // Count spare leading only when the final baseline accounts for
            // the line's full height. An under annotation can occupy the rest.
            if let baseline = previous.box.textBaseline(last: true) {
                let height = previous.box.lineHeight
                let descent = height - previous.box.fontMetrics.baseline(lineHeight: height)
                let remaining = previous.localBottom - baseline
                if remaining <= descent {
                    gap += max(0, remaining - RubyLayout.EmBox(previous.box).below)
                }
            }
            return max(0, gap)
        }

        /// The space between the floats at a line, or only between those before the given index.
        func span(at y: Double, lineHeight: Double, before end: Int = .max) -> FloatSpan {
            let probe = CGRect(x: origin.x, y: y + origin.y, width: width, height: max(1 / 64, lineHeight))
            var left = 0.0
            var right = width
            for record in storage.records.prefix(end) where record.marginBox.intersects(probe) {
                if usesShapeExclusion, let exclusion = record.shapeExclusion {
                    guard
                        let extent = exclusion.horizontalExtent(
                            yMin: probe.minY,
                            yMax: probe.maxY,
                            in: record.marginBox
                        )
                    else { continue }
                    switch record.side {
                    case .left: left = max(left, extent.upperBound - origin.x)
                    case .right: right = min(right, extent.lowerBound - origin.x)
                    }
                } else {
                    switch record.side {
                    case .left: left = max(left, record.marginBox.maxX - origin.x)
                    case .right: right = min(right, record.marginBox.minX - origin.x)
                    }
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
            storage.records.lazy.map { record in
                let maxY: Double
                if usesShapeExclusion, let exclusion = record.shapeExclusion {
                    maxY = record.marginBox.minY + exclusion.maxLocalY
                } else {
                    maxY = record.marginBox.maxY
                }
                return maxY - origin.y
            }.filter { $0 > y }.min()
        }

        func add(_ record: FloatRecord) {
            let bounds = record.marginBox.offsetBy(dx: origin.x, dy: origin.y)
            storage.records.append(
                FloatRecord(side: record.side, marginBox: bounds, shapeExclusion: record.shapeExclusion)
            )
            storage.bottom = max(storage.bottom, bounds.maxY)
            storage.latestTop = max(storage.latestTop, bounds.minY)
        }

        // A float may precede the first in-flow child. Its local frame stays
        // fixed when the child's margin moves their common ancestor.
        func moveFloats(from start: Int, by delta: Double) {
            guard delta != 0, start < count else { return }
            for index in start..<count {
                storage.records[index].marginBox.origin.y += delta
            }
            storage.bottom = storage.records.map { $0.marginBox.maxY }.max() ?? -.infinity
            storage.latestTop = storage.records.map { $0.marginBox.minY }.max() ?? -.infinity
        }
    }
}

extension Engine {
    func placeFloat(_ child: Box, in context: FloatContext, at initialY: Double, isRTL: Bool = false) {
        guard let side = floatSide(of: child, isRTL: isRTL) else { return }
        let margin = child.margin
        let outerWidth = child.frame.width + margin.horizontal
        var y = context.cleared(max(initialY, context.latestTop), by: clearMode(of: child, isRTL: isRTL))

        var span = context.rectangular.span(at: y, lineHeight: child.lineHeight)
        while outerWidth > span.width, span.width < context.width,
            let next = context.rectangular.nextBottom(after: y)
        {
            y = next
            span = context.rectangular.span(at: y, lineHeight: child.lineHeight)
        }
        let x = side == .left ? span.left : span.right - outerWidth
        child.frame.origin = CGPoint(x: x + margin.left, y: y + margin.top)
        let marginBox = CGRect(x: x, y: y, width: outerWidth, height: child.frame.height + margin.vertical)
        let shapeExclusion = FloatShapeExclusion(
            box: child,
            marginBox: marginBox,
            containingWidth: context.width,
            images: images,
            scale: scale
        )
        context.add(FloatRecord(side: side, marginBox: marginBox, shapeExclusion: shapeExclusion))
    }

    func preparedMargin(of child: Box, available: Double) -> Edges {
        prepare(child, width: available)
        return child.margin
    }

    /// CSS Logical 1 §4.1: `inline-start`/`inline-end` map against the containing block's direction.
    func floatSide(of box: Box, isRTL: Bool = false) -> FloatSide? {
        switch box.floatSideKind {
        case .left: return .left
        case .right: return .right
        case .inlineStart: return isRTL ? .right : .left
        case .inlineEnd: return isRTL ? .left : .right
        default: return nil
        }
    }

    fileprivate func blockifyFloat(_ box: Box) {
        box.blockifyDisplay()
    }

    /// CSS Logical 1 §4.1: `inline-start`/`inline-end` clear against the containing block's direction.
    func clearMode(of box: Box, isRTL: Bool = false) -> ClearMode {
        switch box.clearSideKind {
        case .left: return .left
        case .right: return .right
        case .inlineStart: return isRTL ? .right : .left
        case .inlineEnd: return isRTL ? .left : .right
        case .both: return .both
        default: return .none
        }
    }

    /// HTML §15.3.4 and CSS 2.2 §10.3.3: align non-auto-margin block children.
    /// Overconstrained blocks ignore `margin-right` in LTR and `margin-left` in RTL.
    fileprivate static func blockHorizontalOffset(
        for child: Box,
        textAlign: TextAlign,
        availableWidth: Double,
        isRTL: Bool = false
    ) -> Double {
        let leftAuto = child["margin-left"] == "auto"
        let rightAuto = child["margin-right"] == "auto"
        guard !leftAuto, !rightAuto else { return child.margin.left }
        let free = max(0, availableWidth - child.frame.width - child.margin.horizontal)
        switch textAlign {
        case .webkitCenter: return child.margin.left + (free / 2).layoutUnit()
        case .webkitRight: return child.margin.left + free
        case .webkitLeft: return child.margin.left
        default:
            return isRTL ? availableWidth - child.frame.width - child.margin.right : child.margin.left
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
