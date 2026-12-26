import CSS
import CoreGraphics
import CoreText
import Foundation
import Graphics

/// Task-local typed keyword enum for CSS Multicol 1 `column-span`.
private enum ColumnSpanKind {
    case none
    case all

    init(_ raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).asciiLowercased {
        case "all": self = .all
        default: self = .none
        }
    }
}

/// Task-local typed keyword enum for CSS Multicol 1 `column-fill`.
private enum ColumnFillKind {
    case balance
    case auto

    init(_ raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).asciiLowercased {
        case "auto": self = .auto
        default: self = .balance
        }
    }
}

/// Task-local typed keyword enum for CSS Fragmentation 3 `break-before`,
/// `break-after`, and `break-inside` directives in multi-column layout.
private enum ColumnBreakDirective: Equatable {
    case auto
    case forced
    case avoid

    init(_ raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).asciiLowercased {
        case "column", "page", "always", "all", "left", "right", "recto", "verso":
            self = .forced
        case "avoid", "avoid-column", "avoid-page":
            self = .avoid
        default:
            self = .auto
        }
    }
}

/// A vertical rule drawn between two adjacent populated columns (CSS Multicol 1 §4).
struct ColumnRuleSegment: Equatable {
    let x: Double
    let y: Double
    let height: Double
}

/// A clipped slice of a box's inline lines placed into a column.
/// `sourceRect` is in the box's border-box coordinates; `destination` is relative to its frame origin.
struct ColumnFragmentSlice: Equatable {
    let sourceRect: CGRect
    let destination: CGPoint
}

extension Box {
    /// CSS Multicol 1 §2: a non-replaced block container with a positive `column-count` or non-auto `column-width`.
    var isMultiColumn: Bool {
        guard displayKind.isBlockAlignableContainer else { return false }
        guard !isFlex, !isGrid, !isTable, !isReplaced, !usesTextControl, select == nil,
            nativeControlSize == nil
        else { return false }
        if let count = Int(self["column-count"]), count >= 1 { return true }
        let width = self["column-width"].lowercased()
        return !width.isEmpty && width != "auto"
    }

    func paintColumnRules(
        in content: CGRect,
        viewport: CGRect,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
        guard !columnRules.isEmpty else { return }
        let ruleWidth = borderWidth(
            styleKey: "column-rule-style",
            widthKey: "column-rule-width",
            scale: scale
        )
        guard ruleWidth > 0 else { return }
        let ruleColor = resolvedColor("column-rule-color") ?? color
        guard ruleColor.w > 0 else { return }
        let pattern = BorderPattern(rawValue: self["column-rule-style"].lowercased())
        for segment in columnRules where segment.height > 0 {
            let strip = CGRect(
                x: content.minX + segment.x - ruleWidth / 2,
                y: content.minY + segment.y,
                width: ruleWidth,
                height: segment.height
            )
            commands.appendBorder(
                strip,
                color: ruleColor,
                pattern: pattern,
                isHorizontal: false,
                viewport: viewport,
                scale: scale
            )
        }
    }
}

extension Engine {
    /// CSS Multicol 1 §3.4 pseudo-algorithm for used column count, width, and gap.
    func usedColumns(for box: Box, availableWidth width: Double) -> (
        count: Int, width: Double, gap: Double
    ) {
        let gapRaw = box["column-gap"].lowercased()
        let gap: Double =
            if gapRaw.isEmpty || gapRaw == "normal" {
                box.fontSize
            } else {
                max(0, box.length(gapRaw, width) ?? box.fontSize)
            }
        let widthRaw = box["column-width"].lowercased()
        let specWidth: Double? =
            if widthRaw.isEmpty || widthRaw == "auto" {
                nil
            } else {
                box.length(widthRaw, width).map { max(1, $0) }
            }
        let specCount = Int(box["column-count"]).flatMap { $0 >= 1 ? $0 : nil }
        let count: Int
        switch (specWidth, specCount) {
        case (nil, nil):
            count = 1
        case (nil, let c?):
            count = c
        case (let w?, nil):
            count = max(1, Int(floor((width + gap) / (w + gap))))
        case (let w?, let c?):
            count = min(c, max(1, Int(floor((width + gap) / (w + gap)))))
        }
        let colWidth = max(0, (width - Double(count - 1) * gap) / Double(count))
        return (count, colWidth, gap)
    }

    func measureMultiColumnWidth(of box: Box, width: Double, maxContent: Bool) -> Double {
        let gapRaw = box["column-gap"].lowercased()
        let gap: Double =
            if gapRaw.isEmpty || gapRaw == "normal" {
                box.fontSize
            } else {
                max(0, box.length(gapRaw, width) ?? box.fontSize)
            }
        let widthRaw = box["column-width"].lowercased()
        let specWidth: Double? =
            if widthRaw.isEmpty || widthRaw == "auto" {
                nil
            } else {
                box.length(widthRaw, width).map { max(0, $0) }
            }
        let specCount = Int(box["column-count"]).flatMap { $0 >= 1 ? $0 : nil }
        if !maxContent {
            if let specWidth { return specWidth }
            return preferredInlineWidth(of: box, width: width, percentagesAreAuto: true)
        }
        if let specCount, let specWidth {
            return Double(specCount) * specWidth + Double(specCount - 1) * gap
        }
        if let specCount {
            let widest =
                box.children.filter { !$0.outOfFlow }.map {
                    intrinsicContentWidth(of: $0, width: width, percentagesAreAuto: true, maxContent: true)
                }.max() ?? 0
            return Double(specCount) * widest + Double(specCount - 1) * gap
        }
        if let specWidth { return specWidth }
        return preferredInlineWidth(of: box, width: width, percentagesAreAuto: true)
    }

    /// Whether `box` is an in-flow block-level `column-span: all` element (CSS Multicol 1 §6.1).
    private func isColumnSpanner(_ box: Box) -> Bool {
        guard !box.outOfFlow, !box.floatSideKind.isFloating, !box.isOutsideMarker else { return false }
        guard !box.isInlineContainer, box.displayKind != .inline, !box.displayKind.isInlinePrefixed,
            box.node.tag != "#text"
        else { return false }
        return ColumnSpanKind(box["column-span"]) == .all
    }

    /// CSS Multicol 1 §6.1: nested spanners are only found within the same BFC.
    /// Floats, out-of-flow boxes, non-visible overflow, flow-root/flex/grid/table,
    /// containment/replaced boxes, and nested multicol containers establish boundaries.
    private func establishesColumnSpanBoundary(_ box: Box) -> Bool {
        if box.outOfFlow || box.floatSideKind.isFloating || box.isOutsideMarker { return true }
        if box.establishesFormattingContext { return true }
        if box.overflow.x != .visible || box.overflow.y != .visible { return true }
        if box.isInlineContainer || box.node.tag == "#text" { return true }
        return false
    }

    /// Recursively detects whether `box` contains an in-flow block-level `column-span: all`
    /// descendant in the same BFC, recording every split ancestor in `splitAncestors`.
    private func collectSplitAncestors(
        in container: Box,
        splitAncestors: inout Set<ObjectIdentifier>
    ) -> Bool {
        var found = false
        for child in container.children where !child.outOfFlow {
            if isColumnSpanner(child) {
                found = true
            } else if !establishesColumnSpanBoundary(child),
                collectSplitAncestors(in: child, splitAncestors: &splitAncestors)
            {
                splitAncestors.insert(ObjectIdentifier(child))
                found = true
            }
        }
        return found
    }

    private struct ColumnFlowItem {
        let box: Box
        /// Horizontal border+padding+margin inset accumulated from enclosing split block ancestors.
        let ancestorInsetLeft: Double
        let ancestorInsetRight: Double
    }

    /// Lay out a multi-column container (CSS Multicol 1).
    func multiColumn(_ box: Box, width: Double, height: Double?) -> Double {
        box.columnRules.removeAll(keepingCapacity: true)
        box.columnFragments = nil
        let geometry = usedColumns(for: box, availableWidth: width)
        let fillAuto = ColumnFillKind(box["column-fill"]) == .auto
        let isRTL = box.style.directionKind.isRTL

        // Detect whether any in-flow block descendant inside the same BFC contains a nested spanner.
        var splitAncestors = Set<ObjectIdentifier>()
        _ = collectSplitAncestors(in: box, splitAncestors: &splitAncestors)

        // Partition in-flow content into balanced column segments, spanners, and split-ancestor bounds.
        enum Segment {
            case columns([ColumnFlowItem])
            case spanner(Box)
            case openAncestor(Box)
            case closeAncestor(Box)
        }
        var segments: [Segment] = []
        var current: [ColumnFlowItem] = []

        func flushCurrent() {
            guard !current.isEmpty else { return }
            segments.append(.columns(current))
            current.removeAll(keepingCapacity: true)
        }

        func collectSegments(
            of parent: Box,
            insetLeft: Double,
            insetRight: Double
        ) {
            let hasBlocksOrSpanners = parent.children.contains { child in
                !child.outOfFlow
                    && (isColumnSpanner(child)
                        || splitAncestors.contains(ObjectIdentifier(child))
                        || (!child.displayKind.isInlinePrefixed && child.displayKind != .inline
                            && child.node.tag != "#text"))
            }
            for child in parent.children where !child.outOfFlow {
                if hasBlocksOrSpanners && child.isCollapsibleWhitespace { continue }
                if isColumnSpanner(child) {
                    flushCurrent()
                    segments.append(.spanner(child))
                } else if splitAncestors.contains(ObjectIdentifier(child)) {
                    prepare(child, width: width)
                    child.columnFragments = nil
                    if current.isEmpty {
                        segments.append(.openAncestor(child))
                    }
                    let childInsetLeft =
                        insetLeft + child.margin.left + child.border.left + child.padding.left
                    let childInsetRight =
                        insetRight + child.margin.right + child.border.right + child.padding.right
                    collectSegments(of: child, insetLeft: childInsetLeft, insetRight: childInsetRight)
                    if current.isEmpty {
                        segments.append(.closeAncestor(child))
                    }
                } else {
                    current.append(
                        ColumnFlowItem(
                            box: child,
                            ancestorInsetLeft: insetLeft,
                            ancestorInsetRight: insetRight
                        )
                    )
                }
            }
        }

        collectSegments(of: box, insetLeft: 0, insetRight: 0)
        flushCurrent()

        var y = 0.0
        var pendingMargin = 0.0
        var hasPendingMargin = false
        var hasContent = false
        var directFragments: [ColumnFragmentSlice] = []
        var multicolOrigins: [ObjectIdentifier: CGPoint] = [:]

        func addCollapsedMargin(_ value: Double) {
            if hasPendingMargin {
                pendingMargin = collapseColumnMargins(pendingMargin, value)
            } else {
                pendingMargin = value
                hasPendingMargin = true
            }
        }

        func flushPendingMargin() {
            guard hasPendingMargin else { return }
            y += pendingMargin
            pendingMargin = 0
            hasPendingMargin = false
        }

        for segment in segments {
            switch segment {
            case .openAncestor(let ancestor):
                addCollapsedMargin(ancestor.margin.top)
                let topExtra = ancestor.border.top + ancestor.padding.top
                if topExtra > 0 {
                    flushPendingMargin()
                    y += topExtra
                    hasContent = true
                }

            case .closeAncestor(let ancestor):
                let bottomExtra = ancestor.border.bottom + ancestor.padding.bottom
                if bottomExtra > 0 {
                    flushPendingMargin()
                    y += bottomExtra
                    hasContent = true
                }
                addCollapsedMargin(ancestor.margin.bottom)

            case .spanner(let spanner):
                let margin = preparedMargin(of: spanner, available: width)
                layout(spanner, width: width, height: nil)
                spanner.columnFragments = nil
                addCollapsedMargin(margin.top)
                flushPendingMargin()
                let leftAuto =
                    spanner["margin-left"].trimmingCharacters(in: .whitespacesAndNewlines) == "auto"
                let rightAuto =
                    spanner["margin-right"].trimmingCharacters(in: .whitespacesAndNewlines) == "auto"
                let spannerX: Double
                if leftAuto && rightAuto {
                    spannerX = max(0, (width - spanner.frame.width) / 2)
                } else if leftAuto {
                    spannerX = max(0, width - spanner.frame.width - spanner.margin.right)
                } else if rightAuto {
                    spannerX = spanner.margin.left
                } else if isRTL {
                    spannerX = width - spanner.frame.width - spanner.margin.right
                } else {
                    spannerX = spanner.margin.left
                }
                let origin = CGPoint(x: spannerX, y: y)
                spanner.frame.origin = origin
                multicolOrigins[ObjectIdentifier(spanner)] = origin
                y += spanner.frame.height
                hasContent = true
                addCollapsedMargin(margin.bottom)

            case .columns(let items):
                flushPendingMargin()
                let remaining = height.map { max(0, $0 - y) }
                let rowResult = layoutColumnSegment(
                    items,
                    in: box,
                    startY: y,
                    columnCount: geometry.count,
                    columnWidth: geometry.width,
                    gap: geometry.gap,
                    containerWidth: width,
                    autoFillHeight: fillAuto ? remaining : nil,
                    multicolOrigins: &multicolOrigins
                )
                y += rowResult.height
                hasContent = hasContent || rowResult.height > 0 || rowResult.usedColumns > 0
                directFragments.append(contentsOf: rowResult.directFragments)
                if rowResult.usedColumns > geometry.count {
                    if isRTL {
                        let overflow =
                            Double(rowResult.usedColumns - geometry.count) * (geometry.width + geometry.gap)
                        box.startOverflow = max(box.startOverflow, overflow)
                    } else {
                        let totalWidth =
                            Double(rowResult.usedColumns) * (geometry.width + geometry.gap) - geometry.gap
                        box.overflowExtent.width = max(box.overflowExtent.width, totalWidth - width)
                    }
                }
            }
        }

        if !splitAncestors.isEmpty {
            finalizeSplitAncestors(
                in: box,
                splitAncestors: splitAncestors,
                multicolWidth: width,
                multicolOrigins: &multicolOrigins
            )
        }

        if !directFragments.isEmpty { box.columnFragments = directFragments }
        flushPendingMargin()
        return hasContent ? y : 0
    }

    /// Computes frames for split block ancestors bottom-up and converts their direct children's
    /// multicol-content-relative origins into parent-content-relative coordinates for painting/hit-testing.
    private func finalizeSplitAncestors(
        in container: Box,
        splitAncestors: Set<ObjectIdentifier>,
        multicolWidth: Double,
        multicolOrigins: inout [ObjectIdentifier: CGPoint]
    ) {
        func finalize(_ ancestor: Box) {
            for child in ancestor.children where splitAncestors.contains(ObjectIdentifier(child)) {
                finalize(child)
            }
            var minY = Double.infinity
            var maxY = -Double.infinity
            for child in ancestor.children where !child.outOfFlow {
                guard let origin = multicolOrigins[ObjectIdentifier(child)] else { continue }
                if let fragments = child.columnFragments, !fragments.isEmpty {
                    for fragment in fragments {
                        let top = origin.y + fragment.destination.y
                        let bottom = top + fragment.sourceRect.height
                        minY = min(minY, top)
                        maxY = max(maxY, bottom)
                    }
                } else {
                    minY = min(minY, origin.y)
                    maxY = max(maxY, origin.y + child.frame.height)
                }
            }
            let contentTop = minY.isFinite ? minY : 0
            let contentBottom = maxY.isFinite ? max(contentTop, maxY) : contentTop
            let frameWidth = max(0, multicolWidth - ancestor.margin.horizontal)
            let frameOrigin = CGPoint(
                x: ancestor.margin.left,
                y: contentTop - ancestor.border.top - ancestor.padding.top
            )
            let frameHeight = (contentBottom - contentTop) + ancestor.extras.height
            ancestor.frame = CGRect(
                origin: frameOrigin,
                size: CGSize(width: frameWidth, height: frameHeight)
            )
            multicolOrigins[ObjectIdentifier(ancestor)] = frameOrigin

            let contentOrigin = CGPoint(
                x: frameOrigin.x + ancestor.border.left + ancestor.padding.left,
                y: frameOrigin.y + ancestor.border.top + ancestor.padding.top
            )
            for child in ancestor.children where !child.outOfFlow {
                guard let childMulticolOrigin = multicolOrigins[ObjectIdentifier(child)] else { continue }
                child.frame.origin = CGPoint(
                    x: childMulticolOrigin.x - contentOrigin.x,
                    y: childMulticolOrigin.y - contentOrigin.y
                )
            }
        }

        for child in container.children where splitAncestors.contains(ObjectIdentifier(child)) {
            finalize(child)
        }
    }

    private struct ColumnSlice {
        let childIndex: Int
        let sourceTop: Double
        let sourceBottom: Double
        let marginTop: Double
        let marginBottom: Double
        let breakBefore: Bool
        let breakAfter: Bool
        let avoidBreakBefore: Bool
        let avoidBreakAfter: Bool
        var height: Double { max(0, sourceBottom - sourceTop) }
    }

    private struct PlacedSlice {
        let slice: ColumnSlice
        let column: Int
        let y: Double
    }

    private struct ColumnSegmentResult {
        let height: Double
        let usedColumns: Int
        let directFragments: [ColumnFragmentSlice]
    }

    private func layoutColumnSegment(
        _ items: [ColumnFlowItem],
        in container: Box,
        startY: Double,
        columnCount: Int,
        columnWidth: Double,
        gap: Double,
        containerWidth: Double,
        autoFillHeight: Double?,
        multicolOrigins: inout [ObjectIdentifier: CGPoint]
    ) -> ColumnSegmentResult {
        let isRTL = container.style.directionKind.isRTL
        let columnStride = columnWidth + gap
        func columnX(_ col: Int) -> Double {
            isRTL ? Double(columnCount - 1 - col) * columnStride : Double(col) * columnStride
        }
        func columnRuleX(after col: Int) -> Double {
            isRTL ? columnX(col) - gap / 2 : columnX(col) + columnWidth + gap / 2
        }

        // Check whether this segment consists purely of inline/text content.
        let hasBlocks = items.contains {
            !$0.box.displayKind.isInlinePrefixed && $0.box.displayKind != .inline
                && $0.box.node.tag != "#text"
        }
        if !hasBlocks {
            let lineStart = container.lines.count
            let sourceStart = container.textSources.count
            var lines: InlineLines?
            let run = items.map { InlineContent.box($0.box, nil) }
            let rawHeight = inline(run, in: container, y: 0, width: columnWidth, lines: &lines)
            guard rawHeight > 0 else {
                return ColumnSegmentResult(height: 0, usedColumns: 0, directFragments: [])
            }
            let sources = Array(container.textSources[sourceStart...])
            let bands = extractLineBands(from: sources)
            let totalSlices: [ColumnSlice] =
                if bands.count >= 2 {
                    sliceBands(
                        bands,
                        childIndex: 0,
                        totalHeight: rawHeight,
                        marginTop: 0,
                        marginBottom: 0,
                        breakBefore: false,
                        breakAfter: false,
                        avoidBreakBefore: false,
                        avoidBreakAfter: false,
                        orphans: fragmentationLineLimit("orphans", on: container),
                        widows: fragmentationLineLimit("widows", on: container)
                    )
                } else {
                    [
                        ColumnSlice(
                            childIndex: 0,
                            sourceTop: 0,
                            sourceBottom: rawHeight,
                            marginTop: 0,
                            marginBottom: 0,
                            breakBefore: false,
                            breakAfter: false,
                            avoidBreakBefore: false,
                            avoidBreakAfter: false
                        )
                    ]
                }
            let packed = packSlices(
                totalSlices,
                columnCount: columnCount,
                autoFillHeight: autoFillHeight
            )
            var fragments: [ColumnFragmentSlice] = []
            for (col, slices) in groupedByColumn(packed.placements) {
                guard let first = slices.first, let last = slices.last else { continue }
                let sourceTop = first.slice.sourceTop
                let sourceBottom = last.slice.sourceBottom
                let rect = CGRect(
                    x: 0,
                    y: sourceTop,
                    width: columnWidth,
                    height: max(0, sourceBottom - sourceTop)
                )
                let dest = CGPoint(
                    x: columnX(col),
                    y: startY + first.y
                )
                fragments.append(ColumnFragmentSlice(sourceRect: rect, destination: dest))
            }
            if packed.usedColumns >= 2 {
                for col in 0..<(packed.usedColumns - 1) {
                    container.columnRules.append(
                        ColumnRuleSegment(x: columnRuleX(after: col), y: startY, height: packed.height)
                    )
                }
            }
            _ = lineStart
            return ColumnSegmentResult(
                height: packed.height,
                usedColumns: packed.usedColumns,
                directFragments: fragments
            )
        }

        // Block-level items inside the column segment.
        var blockItems: [ColumnFlowItem] = []
        var slices: [ColumnSlice] = []
        for item in items {
            let child = item.box
            guard
                !child.displayKind.isInlinePrefixed && child.displayKind != .inline
                    && child.node.tag != "#text"
            else {
                continue
            }
            let itemWidth = max(0, columnWidth - item.ancestorInsetLeft - item.ancestorInsetRight)
            let margin = preparedMargin(of: child, available: itemWidth)
            layout(child, width: itemWidth, height: nil)
            child.columnFragments = nil
            let index = blockItems.count
            blockItems.append(item)
            let beforeDirective = ColumnBreakDirective(child["break-before"])
            let afterDirective = ColumnBreakDirective(child["break-after"])
            let breakBefore = beforeDirective == .forced
            let breakAfter = afterDirective == .forced
            let avoidBreakBefore = beforeDirective == .avoid
            let avoidBreakAfter = afterDirective == .avoid
            let avoidInside = isUnbreakableInColumns(child)
            let bands = avoidInside ? [] : extractLineBands(from: child.textSources)
            if bands.count >= 2 && !child.hasBackground
                && child.border.horizontal + child.border.vertical == 0
            {
                slices.append(
                    contentsOf: sliceBands(
                        bands,
                        childIndex: index,
                        totalHeight: child.frame.height,
                        marginTop: margin.top,
                        marginBottom: margin.bottom,
                        breakBefore: breakBefore,
                        breakAfter: breakAfter,
                        avoidBreakBefore: avoidBreakBefore,
                        avoidBreakAfter: avoidBreakAfter,
                        orphans: fragmentationLineLimit("orphans", on: child),
                        widows: fragmentationLineLimit("widows", on: child)
                    )
                )
            } else {
                slices.append(
                    ColumnSlice(
                        childIndex: index,
                        sourceTop: 0,
                        sourceBottom: child.frame.height,
                        marginTop: margin.top,
                        marginBottom: margin.bottom,
                        breakBefore: breakBefore,
                        breakAfter: breakAfter,
                        avoidBreakBefore: avoidBreakBefore,
                        avoidBreakAfter: avoidBreakAfter
                    )
                )
            }
        }

        guard !slices.isEmpty else {
            return ColumnSegmentResult(height: 0, usedColumns: 0, directFragments: [])
        }
        let packed = packSlices(slices, columnCount: columnCount, autoFillHeight: autoFillHeight)

        // Apply placements back to block children.
        var byChild: [Int: [PlacedSlice]] = [:]
        for placement in packed.placements {
            byChild[placement.slice.childIndex, default: []].append(placement)
        }
        for (index, placements) in byChild {
            let item = blockItems[index]
            let child = item.box
            let columns = groupedByColumn(placements)
            if columns.count == 1, let only = columns.first {
                child.columnFragments = nil
                let origin = CGPoint(
                    x: columnX(only.col) + item.ancestorInsetLeft + child.margin.left,
                    y: startY + (only.slices.first?.y ?? 0)
                )
                child.frame.origin = origin
                multicolOrigins[ObjectIdentifier(child)] = origin
            } else {
                var fragments: [ColumnFragmentSlice] = []
                for (col, group) in columns {
                    guard let first = group.first, let last = group.last else { continue }
                    let sourceTop = first.slice.sourceTop
                    let sourceBottom = last.slice.sourceBottom
                    fragments.append(
                        ColumnFragmentSlice(
                            sourceRect: CGRect(
                                x: 0,
                                y: sourceTop,
                                width: child.frame.width,
                                height: max(0, sourceBottom - sourceTop)
                            ),
                            destination: CGPoint(
                                x: columnX(col),
                                y: first.y
                            )
                        )
                    )
                }
                let origin = CGPoint(x: item.ancestorInsetLeft + child.margin.left, y: startY)
                child.frame.origin = origin
                multicolOrigins[ObjectIdentifier(child)] = origin
                child.columnFragments = fragments
            }
        }

        if packed.usedColumns >= 2 {
            for col in 0..<(packed.usedColumns - 1) {
                container.columnRules.append(
                    ColumnRuleSegment(x: columnRuleX(after: col), y: startY, height: packed.height)
                )
            }
        }

        return ColumnSegmentResult(
            height: packed.height,
            usedColumns: packed.usedColumns,
            directFragments: []
        )
    }

    private func packSlices(
        _ slices: [ColumnSlice],
        columnCount: Int,
        autoFillHeight: Double?
    ) -> (placements: [PlacedSlice], height: Double, usedColumns: Int) {
        if let autoFillHeight {
            let packed = packGreedy(slices, targetHeight: autoFillHeight)
            return (packed.placements, packed.height, packed.usedColumns)
        }
        let maxSingle = slices.map(\.height).max() ?? 0
        var total = 0.0
        var prevBottom = 0.0
        var started = false
        for slice in slices {
            let gap = started ? collapseColumnMargins(prevBottom, slice.marginTop) : 0
            total += gap + slice.height
            prevBottom = slice.marginBottom
            started = true
        }
        var lo = max(maxSingle, total / Double(max(1, columnCount)))
        var hi = max(lo, total)
        let atTotal = packGreedy(slices, targetHeight: hi)
        let minBrokenAvoids = atTotal.brokenAvoids
        var best = atTotal
        for _ in 0..<32 {
            let mid = (lo + hi) / 2
            let attempt = packGreedy(slices, targetHeight: mid)
            if attempt.usedColumns <= columnCount && attempt.brokenAvoids <= minBrokenAvoids {
                hi = mid
                if attempt.height < best.height
                    || (attempt.height == best.height && attempt.usedColumns < best.usedColumns)
                {
                    best = attempt
                }
            } else {
                lo = mid
            }
        }
        let finalAttempt = packGreedy(slices, targetHeight: hi)
        if finalAttempt.usedColumns <= columnCount && finalAttempt.brokenAvoids <= minBrokenAvoids
            && finalAttempt.height <= best.height
        {
            return (finalAttempt.placements, finalAttempt.height, finalAttempt.usedColumns)
        }
        return (best.placements, best.height, best.usedColumns)
    }

    private func packGreedy(
        _ slices: [ColumnSlice],
        targetHeight: Double
    ) -> (placements: [PlacedSlice], height: Double, usedColumns: Int, brokenAvoids: Int) {
        var placements: [PlacedSlice] = []
        placements.reserveCapacity(slices.count)
        var col = 0
        var colStartIndex = 0
        var yInCol = 0.0
        var prevBottom = 0.0
        var hasItem = false
        var brokenAvoids = 0
        let epsilon = 0.01

        /// CSS Fragmentation 3 §3.1: forced breaks take precedence over avoid-break rules.
        func isForcedBreak(after prevIndex: Int, before nextIndex: Int) -> Bool {
            slices[prevIndex].breakAfter || slices[nextIndex].breakBefore
        }

        func shouldAvoidBreak(after prevIndex: Int, before nextIndex: Int) -> Bool {
            guard !isForcedBreak(after: prevIndex, before: nextIndex) else { return false }
            return slices[prevIndex].avoidBreakAfter || slices[nextIndex].avoidBreakBefore
        }

        func chainHeight(from start: Int, through end: Int) -> Double {
            var y = 0.0
            var previousBottom = 0.0
            for index in start...end {
                let s = slices[index]
                let gap = index > start ? collapseColumnMargins(previousBottom, s.marginTop) : 0
                y += gap + s.height
                previousBottom = s.marginBottom
            }
            return y
        }

        for index in slices.indices {
            let slice = slices[index]
            if slice.breakBefore && hasItem {
                col += 1
                colStartIndex = index
                yInCol = 0
                prevBottom = 0
                hasItem = false
            }
            var topGap = hasItem ? collapseColumnMargins(prevBottom, slice.marginTop) : 0
            if hasItem && yInCol + topGap + slice.height > targetHeight + epsilon {
                var pulledChain = false
                if shouldAvoidBreak(after: index - 1, before: index) {
                    var chainStart = index - 1
                    while chainStart > colStartIndex,
                        shouldAvoidBreak(after: chainStart - 1, before: chainStart)
                    {
                        chainStart -= 1
                    }
                    // Pull the contiguous avoid chain to the next column only when
                    // the current column retains at least one leading slice and the
                    // chain plus the incoming slice fits within the column height.
                    if chainStart > colStartIndex,
                        chainHeight(from: chainStart, through: index) <= targetHeight + epsilon
                    {
                        placements.removeLast(index - chainStart)
                        col += 1
                        colStartIndex = chainStart
                        yInCol = 0
                        prevBottom = 0
                        for pulledIndex in chainStart..<index {
                            let pulled = slices[pulledIndex]
                            let gap =
                                pulledIndex > chainStart
                                ? collapseColumnMargins(prevBottom, pulled.marginTop) : 0
                            let pulledY = yInCol + gap
                            placements.append(PlacedSlice(slice: pulled, column: col, y: pulledY))
                            yInCol = pulledY + pulled.height
                            prevBottom = pulled.marginBottom
                        }
                        topGap = collapseColumnMargins(prevBottom, slice.marginTop)
                        hasItem = true
                        pulledChain = true
                    } else {
                        brokenAvoids += 1
                    }
                }
                if !pulledChain {
                    col += 1
                    colStartIndex = index
                    yInCol = 0
                    prevBottom = 0
                    hasItem = false
                    topGap = 0
                }
            }
            let itemY = yInCol + topGap
            placements.append(PlacedSlice(slice: slice, column: col, y: itemY))
            yInCol = itemY + slice.height
            prevBottom = slice.marginBottom
            hasItem = true
            if slice.breakAfter {
                col += 1
                colStartIndex = index + 1
                yInCol = 0
                prevBottom = 0
                hasItem = false
            }
        }
        var maxHeight = 0.0
        for placement in placements {
            maxHeight = max(maxHeight, placement.y + placement.slice.height)
        }
        let usedColumns = (placements.map(\.column).max() ?? -1) + 1
        return (placements, maxHeight, usedColumns, brokenAvoids)
    }

    private func groupedByColumn(_ placements: [PlacedSlice]) -> [(col: Int, slices: [PlacedSlice])] {
        var result: [(col: Int, slices: [PlacedSlice])] = []
        for placement in placements {
            if let last = result.indices.last, result[last].col == placement.column {
                result[last].slices.append(placement)
            } else {
                result.append((placement.column, [placement]))
            }
        }
        return result
    }

    private func extractLineBands(from sources: [TextSource]) -> [(top: Double, bottom: Double)] {
        let sorted = sources.map { ($0.bounds.minY, $0.bounds.maxY) }
            .filter { $0.1 > $0.0 }
            .sorted { $0.0 < $1.0 }
        var bands: [(top: Double, bottom: Double)] = []
        for (top, bottom) in sorted {
            if let last = bands.indices.last, top < bands[last].bottom - 1 {
                bands[last].bottom = max(bands[last].bottom, bottom)
            } else {
                bands.append((top, bottom))
            }
        }
        return bands
    }

    private func fragmentationLineLimit(_ property: String, on box: Box) -> Int {
        guard let raw = box.style[property]?.trimmingCharacters(in: .whitespacesAndNewlines),
            let value = Int(raw), value >= 1
        else { return 2 }
        return value
    }

    private func sliceBands(
        _ bands: [(top: Double, bottom: Double)],
        childIndex: Int,
        totalHeight: Double,
        marginTop: Double,
        marginBottom: Double,
        breakBefore: Bool,
        breakAfter: Bool,
        avoidBreakBefore: Bool,
        avoidBreakAfter: Bool,
        orphans: Int,
        widows: Int
    ) -> [ColumnSlice] {
        let count = bands.count
        guard count > 0 else { return [] }
        let minOrphans = max(1, orphans)
        let minWidows = max(1, widows)
        // CSS Fragmentation §4.2: when a block has fewer lines than orphans + widows,
        // keep it indivisible (overflow-safe comparison).
        if minOrphans >= count || minWidows > count - minOrphans {
            return [
                ColumnSlice(
                    childIndex: childIndex,
                    sourceTop: 0,
                    sourceBottom: totalHeight,
                    marginTop: marginTop,
                    marginBottom: marginBottom,
                    breakBefore: breakBefore,
                    breakAfter: breakAfter,
                    avoidBreakBefore: avoidBreakBefore,
                    avoidBreakAfter: avoidBreakAfter
                )
            ]
        }
        var groups: [Range<Int>] = [0..<minOrphans]
        for index in minOrphans..<(count - minWidows) {
            groups.append(index..<(index + 1))
        }
        groups.append((count - minWidows)..<count)

        var result: [ColumnSlice] = []
        result.reserveCapacity(groups.count)
        for (groupIndex, range) in groups.enumerated() {
            let isFirst = groupIndex == 0
            let isLast = groupIndex == groups.count - 1
            let top = isFirst ? 0 : (bands[range.lowerBound - 1].bottom + bands[range.lowerBound].top) / 2
            let bottom =
                isLast ? totalHeight : (bands[range.upperBound - 1].bottom + bands[range.upperBound].top) / 2
            result.append(
                ColumnSlice(
                    childIndex: childIndex,
                    sourceTop: top,
                    sourceBottom: bottom,
                    marginTop: isFirst ? marginTop : 0,
                    marginBottom: isLast ? marginBottom : 0,
                    breakBefore: isFirst && breakBefore,
                    breakAfter: isLast && breakAfter,
                    avoidBreakBefore: isFirst && avoidBreakBefore,
                    avoidBreakAfter: isLast && avoidBreakAfter
                )
            )
        }
        return result
    }

    private func isUnbreakableInColumns(_ box: Box) -> Bool {
        if ColumnBreakDirective(box["break-inside"]) == .avoid { return true }
        return box.isReplaced || box.isFlex || box.isGrid || box.isTable || box.isMultiColumn
            || box.usesTextControl || box.select != nil || box.nativeControlSize != nil
    }

    private func collapseColumnMargins(_ a: Double, _ b: Double) -> Double {
        if a >= 0 && b >= 0 { return max(a, b) }
        if a < 0 && b < 0 { return min(a, b) }
        return a + b
    }
}

extension DrawCommand {
    /// Conservative vertical bounds for slicing inline draw commands across column fragments.
    var verticalBounds: (minY: Double, maxY: Double)? {
        switch self {
        case .fill(let rect, _, _), .image(_, let rect, _), .gradient(_, let rect),
            .tile(_, let rect, _, _):
            (rect.minY, rect.maxY)
        case .stroke(let rect, _, let width, _):
            (rect.minY - width / 2, rect.maxY + width / 2)
        case .text(_, let font, _, let origin, _):
            (origin.y - CTFontGetAscent(font), origin.y + CTFontGetDescent(font))
        case .strokedText(_, let font, _, let origin, _, let stroke):
            (
                origin.y - CTFontGetAscent(font) - stroke.width * 0.5,
                origin.y + CTFontGetDescent(font) + stroke.width * 0.5
            )
        case .shadow, .clip, .clipOut, .restore, .group:
            nil
        }
    }
}
