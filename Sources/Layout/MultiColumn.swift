import CSS
import CoreGraphics
import CoreText
import Foundation
import Graphics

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

    /// Lay out a multi-column container (CSS Multicol 1).
    func multiColumn(_ box: Box, width: Double, height: Double?) -> Double {
        box.columnRules.removeAll(keepingCapacity: true)
        box.columnFragments = nil
        let geometry = usedColumns(for: box, availableWidth: width)
        let fillAuto = box["column-fill"].lowercased() == "auto"

        // Partition in-flow children into segments separated by `column-span: all`.
        enum Segment {
            case columns([Box])
            case spanner(Box)
        }
        var segments: [Segment] = []
        var current: [Box] = []
        for child in box.children where !child.outOfFlow {
            let isSpanner =
                child["column-span"].lowercased() == "all" && child.displayKind != .inline
                && !child.displayKind.isInlinePrefixed
                && child.node.tag != "#text"
            if isSpanner {
                if !current.isEmpty {
                    segments.append(.columns(current))
                    current.removeAll(keepingCapacity: true)
                }
                segments.append(.spanner(child))
            } else {
                current.append(child)
            }
        }
        if !current.isEmpty { segments.append(.columns(current)) }

        var y = 0.0
        var prevBottomMargin = 0.0
        var hasContent = false
        var directFragments: [ColumnFragmentSlice] = []

        for segment in segments {
            switch segment {
            case .spanner(let spanner):
                let margin = preparedMargin(of: spanner, available: width)
                layout(spanner, width: width, height: nil)
                spanner.columnFragments = nil
                let gap = hasContent ? collapseColumnMargins(prevBottomMargin, margin.top) : margin.top
                spanner.frame.origin = CGPoint(x: spanner.margin.left, y: y + gap)
                y += gap + spanner.frame.height
                prevBottomMargin = margin.bottom
                hasContent = true

            case .columns(let children):
                let remaining = height.map { max(0, $0 - y) }
                let rowResult = layoutColumnSegment(
                    children,
                    in: box,
                    startY: y,
                    columnCount: geometry.count,
                    columnWidth: geometry.width,
                    gap: geometry.gap,
                    containerWidth: width,
                    autoFillHeight: fillAuto ? remaining : nil
                )
                y += rowResult.height
                prevBottomMargin = 0
                hasContent = hasContent || rowResult.height > 0 || rowResult.usedColumns > 0
                directFragments.append(contentsOf: rowResult.directFragments)
                if rowResult.usedColumns > geometry.count {
                    if box.style.directionKind.isRTL {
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

        if !directFragments.isEmpty { box.columnFragments = directFragments }
        return hasContent ? y + prevBottomMargin : 0
    }

    private struct ColumnSlice {
        let childIndex: Int
        let sourceTop: Double
        let sourceBottom: Double
        let marginTop: Double
        let marginBottom: Double
        let breakBefore: Bool
        let breakAfter: Bool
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
        _ children: [Box],
        in container: Box,
        startY: Double,
        columnCount: Int,
        columnWidth: Double,
        gap: Double,
        containerWidth: Double,
        autoFillHeight: Double?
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
        let hasBlocks = children.contains {
            !$0.displayKind.isInlinePrefixed && $0.displayKind != .inline && $0.node.tag != "#text"
        }
        if !hasBlocks {
            let lineStart = container.lines.count
            let sourceStart = container.textSources.count
            var lines: InlineLines?
            let run = children.map { InlineContent.box($0, nil) }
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
                            breakAfter: false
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
        var blockChildren: [Box] = []
        var slices: [ColumnSlice] = []
        for child in children {
            guard
                !child.displayKind.isInlinePrefixed && child.displayKind != .inline
                    && child.node.tag != "#text"
            else {
                continue
            }
            let margin = preparedMargin(of: child, available: columnWidth)
            layout(child, width: columnWidth, height: nil)
            child.columnFragments = nil
            let index = blockChildren.count
            blockChildren.append(child)
            let breakBefore = isForcedColumnBreak(child["break-before"])
            let breakAfter = isForcedColumnBreak(child["break-after"])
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
                        breakAfter: breakAfter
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
            let child = blockChildren[index]
            let columns = groupedByColumn(placements)
            if columns.count == 1, let only = columns.first {
                child.columnFragments = nil
                child.frame.origin = CGPoint(
                    x: columnX(only.col) + child.margin.left,
                    y: startY + (only.slices.first?.y ?? 0)
                )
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
                child.frame.origin = CGPoint(x: child.margin.left, y: startY)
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
            return packGreedy(slices, targetHeight: autoFillHeight)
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
        for _ in 0..<32 {
            let mid = (lo + hi) / 2
            let attempt = packGreedy(slices, targetHeight: mid)
            if attempt.usedColumns <= columnCount {
                hi = mid
            } else {
                lo = mid
            }
        }
        return packGreedy(slices, targetHeight: hi)
    }

    private func packGreedy(
        _ slices: [ColumnSlice],
        targetHeight: Double
    ) -> (placements: [PlacedSlice], height: Double, usedColumns: Int) {
        var placements: [PlacedSlice] = []
        placements.reserveCapacity(slices.count)
        var col = 0
        var yInCol = 0.0
        var prevBottom = 0.0
        var hasItem = false
        var maxHeight = 0.0
        let epsilon = 0.01

        for slice in slices {
            if slice.breakBefore && hasItem {
                col += 1
                yInCol = 0
                prevBottom = 0
                hasItem = false
            }
            var topGap = hasItem ? collapseColumnMargins(prevBottom, slice.marginTop) : 0
            if hasItem && yInCol + topGap + slice.height > targetHeight + epsilon {
                col += 1
                yInCol = 0
                prevBottom = 0
                hasItem = false
                topGap = 0
            }
            let itemY = yInCol + topGap
            placements.append(PlacedSlice(slice: slice, column: col, y: itemY))
            yInCol = itemY + slice.height
            prevBottom = slice.marginBottom
            hasItem = true
            maxHeight = max(maxHeight, yInCol)
            if slice.breakAfter {
                col += 1
                yInCol = 0
                prevBottom = 0
                hasItem = false
            }
        }
        let usedColumns = (placements.map(\.column).max() ?? -1) + 1
        return (placements, maxHeight, usedColumns)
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
                    breakAfter: breakAfter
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
                    breakAfter: isLast && breakAfter
                )
            )
        }
        return result
    }

    private func isForcedColumnBreak(_ raw: String) -> Bool {
        switch raw.lowercased() {
        case "column", "page", "always": true
        default: false
        }
    }

    private func isUnbreakableInColumns(_ box: Box) -> Bool {
        switch box["break-inside"].lowercased() {
        case "avoid", "avoid-column": return true
        default: break
        }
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
