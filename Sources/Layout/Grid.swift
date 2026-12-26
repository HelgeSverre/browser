import CSS
import CoreGraphics
import Foundation

// CSS Grid, implemented as the layout phase described by CSS Grid 2 §12.
// The implementation deliberately keeps the parser beside the layout code: track
// lists are computed CSS values, so this is the last place where their syntax is
// needed. It accepts the subset emitted by the cascade plus useful author forms
// such as `repeat()`, `minmax()`, `fit-content()`, percentages and `fr` units.

extension Engine {
    /// `widthLimits` and `heightLimits` bound a size that is not definite.
    private func placeGrid(
        _ box: Box,
        width: Double?,
        height: Double?,
        widthLimits: ClosedRange<Double> = 0 ... .infinity,
        heightLimits: ClosedRange<Double> = 0 ... .infinity,
        isEmpty: Bool = false,
        subgrid: SubgridContext? = nil
    ) -> (
        items: [Box], placements: [GridPlacement], columns: GridTrackList, rows: GridTrackList,
        columnGap: Double, rowGap: Double
    ) {
        let columnGap =
            if let colSubgrid = subgrid?.columns {
                subgridGap(for: box, axis: .column, parentGap: colSubgrid.gap, basis: width ?? 0)
            } else {
                box.gap(vertical: false, basis: width ?? 0)
            }
        let rowGap =
            if let rowSubgrid = subgrid?.rows {
                subgridGap(for: box, axis: .row, parentGap: rowSubgrid.gap, basis: height ?? width ?? 0)
            } else {
                box.gap(vertical: true, basis: height ?? width ?? 0)
            }
        // Whitespace-only text nodes do not generate anonymous grid items,
        // including when their inherited white-space mode preserves them.
        let items = (isEmpty ? [] : box.flow).lazy
            .filter { !$0.isWhitespaceOnlyText }
            .sorted { $0.order < $1.order }
        let areas = gridAreas(box["grid-template-areas"])
        var columnAxis = gridAxis(
            .column,
            in: box,
            items: items,
            areas: areas,
            basis: width ?? 0,
            available: width,
            limits: widthLimits,
            gap: columnGap,
            minimum: areas.values.map { $0.columns.upperBound }.max() ?? 0,
            subgrid: subgrid?.columns
        )
        var rowAxis = gridAxis(
            .row,
            in: box,
            items: items,
            areas: areas,
            basis: height ?? width ?? 0,
            available: height,
            limits: heightLimits,
            gap: rowGap,
            minimum: areas.values.map { $0.rows.upperBound }.max() ?? 0,
            subgrid: subgrid?.rows
        )
        let placements = gridPlacements(
            items,
            columns: &columnAxis,
            rows: &rowAxis,
            flow: box["grid-auto-flow"]
        )
        columnAxis.collapseEmptyTracks(placements, span: \.columns)
        rowAxis.collapseEmptyTracks(placements, span: \.rows)
        if !isEmpty {
            trimGridItemMargins(
                of: box,
                items: items,
                placements: placements,
                columns: columnAxis.tracks,
                rows: rowAxis.tracks
            )
        }
        return (items, placements, columnAxis, rowAxis, columnGap, rowGap)
    }

    /// CSS Box 4 §3.1 `margin-trim` on a grid container: items whose grid area touches a trimmed
    /// container edge lose their non-auto margin on that edge. Horizontal writing modes only.
    private func trimGridItemMargins(
        of box: Box,
        items: [Box],
        placements: [GridPlacement],
        columns: [GridTrack],
        rows: [GridTrack]
    ) {
        var trim = box.style.marginTrimKind
        if box.style.writingModeKind.isVertical { trim = [] }
        guard !trim.isEmpty || box.trimsChildMargins else { return }
        box.trimsChildMargins = !trim.isEmpty
        if trim.isEmpty {
            for child in box.children where !child.trimmedMargins.isEmpty {
                child.trimmedMargins = []
                child.preparedState = nil
            }
            return
        }
        let isRTL = box.directionKind.isRTL
        let inlineStart: TrimmedEdges = isRTL ? .right : .left
        let inlineEnd: TrimmedEdges = isRTL ? .left : .right
        let firstColumn = columns.firstIndex { $0 != .collapsed }
        let lastColumn = columns.lastIndex { $0 != .collapsed }
        let firstRow = rows.firstIndex { $0 != .collapsed }
        let lastRow = rows.lastIndex { $0 != .collapsed }

        var itemEdges: [ObjectIdentifier: TrimmedEdges] = Dictionary(minimumCapacity: items.count)
        for (item, placement) in zip(items, placements) {
            var edges: TrimmedEdges = []
            if let firstColumn, let lastColumn {
                let colRange = placement.columns.clamped(to: columns.indices)
                if !colRange.isEmpty {
                    if trim.contains(.inlineStart), colRange.lowerBound <= firstColumn {
                        edges.insert(inlineStart)
                    }
                    if trim.contains(.inlineEnd), colRange.upperBound - 1 >= lastColumn {
                        edges.insert(inlineEnd)
                    }
                }
            }
            if let firstRow, let lastRow {
                let rowRange = placement.rows.clamped(to: rows.indices)
                if !rowRange.isEmpty {
                    if trim.contains(.blockStart), rowRange.lowerBound <= firstRow {
                        edges.insert(.top)
                    }
                    if trim.contains(.blockEnd), rowRange.upperBound - 1 >= lastRow {
                        edges.insert(.bottom)
                    }
                }
            }
            itemEdges[ObjectIdentifier(item)] = edges
        }
        for child in box.children {
            let edges = itemEdges[ObjectIdentifier(child)] ?? []
            if child.trimmedMargins != edges {
                child.trimmedMargins = edges
                child.preparedState = nil
            }
        }
    }

    /// CSS Grid §12.6–7. With indefinite space, flexible columns share the
    /// largest fraction required by any item, including items spanning tracks.
    /// `width` and `height` are those of the containing block.
    func preferredGridWidth(
        of box: Box,
        width: Double,
        height: Double?,
        constraint: WidthConstraint
    ) -> Double {
        if box.usesPercentageHeight { definiteHeight.isUsed = true }
        func content(_ limits: ClosedRange<Double>, extra: Double) -> ClosedRange<Double> {
            max(0, limits.lowerBound - extra)...max(0, limits.upperBound - extra)
        }
        let heightLimits = box.heightLimits(in: height)
        let ownHeight = box.dimension("height", height ?? 0, percentagesAreAuto: height == nil)
            .map {
                max(0, max(heightLimits.lowerBound, min($0, heightLimits.upperBound)) - box.extras.height)
            }
        let grid = placeGrid(
            box,
            width: nil,
            height: ownHeight,
            widthLimits: content(
                box.widthLimits(in: width, percentagesAreAuto: true),
                extra: box.extras.width
            ),
            heightLimits: content(heightLimits, extra: box.extras.height)
        )
        let tracks = grid.columns.tracks
        let gap = grid.columnGap
        let minimum = constraint == .minContent
        let gutters = gap * Double(max(0, grid.columns.visibleTrackCount - 1))
        var sizes = tracks.map { track -> Double in
            switch track {
            case .fit: return 0
            case .minmax(let lower, .fixed(let upper)) where constraint == .maxContent:
                return max(gridMinimum(lower, basis: 0), upper)
            default: return gridMinimum(track, basis: 0)
            }
        }
        var fraction = 0.0
        for index in tracks.indices {
            if let factor = tracks[index].flexFactor, factor > 0 {
                fraction = max(fraction, sizes[index] / max(1, factor))
            }
        }

        var spanning: [(columns: Range<Int>, width: Double)] = []
        var flexibleSpans: [(item: Box, range: Range<Int>, startExtra: Double, endExtra: Double)] = []
        func outerWidth(of item: Box, extra: Double = 0) -> Double {
            let measure = intrinsic(item, width: 0, percentagesAreAuto: true, maxContent: true)
            return max(0, measure + item.margin.horizontal + extra).layoutUnit(.up, scale: scale)
        }
        var columnEntries: [(item: Box, range: Range<Int>, startExtra: Double, endExtra: Double)] = []
        var edgeFloors: [(index: Int, extra: Double)] = []
        for (item, placement) in zip(grid.items, grid.placements) {
            let columns = placement.columns.clamped(to: tracks.indices)
            guard !columns.isEmpty else { continue }
            if subgridAxisTemplate(item, axis: .column) != nil {
                collectSubgridColumnContributions(
                    subgrid: item,
                    parentRange: columns,
                    parentRootIndices: Array(columns),
                    parentRowRange: subgridAxisTemplate(item, axis: .row) != nil
                        ? placement.rows.clamped(to: grid.rows.tracks.indices) : nil,
                    parentGap: gap,
                    parentIsRTL: box.directionKind.isRTL,
                    parentColumnAxis: grid.columns,
                    parentRowAxis: grid.rows,
                    parentStartLoss: nil,
                    parentEndLoss: nil,
                    into: &columnEntries,
                    edgeFloors: &edgeFloors
                )
            } else {
                columnEntries.append((item, columns, 0, 0))
            }
        }
        for (trackIndex, extra) in edgeFloors where tracks.indices.contains(trackIndex) {
            if !tracks[trackIndex].isFixed && !(minimum && tracks[trackIndex].hasFixedMinimum) {
                sizes[trackIndex] = max(sizes[trackIndex], extra)
            }
        }
        for entry in columnEntries {
            let item = entry.item
            let columns = entry.range
            let extra = entry.startExtra + entry.endExtra
            let index = columns.lowerBound
            let track = tracks[index]
            if columns.count > 1, columns.contains(where: { tracks[$0].flexFactor != nil }) {
                flexibleSpans.append(entry)
                continue
            }
            if columns.count == 1, minimum ? track.hasFixedMinimum : track.isFixed { continue }
            if let factor = track.flexFactor, minimum || factor < 1, track.minimumTrack == .auto {
                let floor = gridColumnContribution(of: item, for: .auto) + extra
                sizes[index] = max(sizes[index], max(0, floor).layoutUnit(.up, scale: scale))
                if minimum { continue }
            }
            let useMinimum =
                (minimum && (columns.count > 1 || track.minimumTrack != .maxContent))
                || (columns.count == 1 && track.usesMinimumContribution)
            let outer =
                useMinimum
                ? max(0, minimumIntrinsicWidth(of: item, width: 0) + item.margin.horizontal + extra)
                    .layoutUnit(.up, scale: scale)
                : outerWidth(of: item, extra: extra)
            if columns.count > 1 {
                spanning.append((columns, outer))
            } else if !minimum, let factor = track.flexFactor {
                fraction = max(fraction, outer / max(1, factor))
            } else {
                var limit = outer
                switch track {
                case .fit(let cap) where !minimum:
                    let lower = max(
                        0,
                        minimumIntrinsicWidth(of: item, width: 0) + item.margin.horizontal + extra
                    )
                    limit = max(lower, min(cap, outer))
                case .minmax(.auto, .fixed(let cap)):
                    // CSS Grid §6.6 limits an automatic content-based minimum
                    // by the fixed maximum, preserving explicit size floors.
                    if item.dimension("width", 0, percentagesAreAuto: true) == nil {
                        let lower = item.dimension("min-width", 0) ?? 0
                        limit = max(lower + item.margin.horizontal + extra, min(cap, outer))
                    }
                default: break
                }
                sizes[index] = max(sizes[index], limit)
            }
        }
        // Size intrinsic spans before using their bases in mixed flexible spans.
        for (columns, contribution) in spanning.sorted(by: { $0.columns.count < $1.columns.count }) {
            let recipients = columns.filter { minimum ? !tracks[$0].hasFixedMinimum : !tracks[$0].isFixed }
            guard !recipients.isEmpty else { continue }
            let extra = max(0, contribution - trackSpan(sizes, range: columns, gap: gap))
            for index in recipients { sizes[index] += extra / Double(recipients.count) }
        }
        gridGrowFlexibleTracks(
            &sizes,
            tracks: tracks,
            spans: flexibleSpans.map { ($0.item, $0.range) },
            gap: gap
        ) {
            item,
            sizing in
            // Look up the matching entry's extra MBP/gap adjustment.
            let extra = flexibleSpans.first { $0.item === item }.map { $0.startExtra + $0.endExtra } ?? 0
            return max(0, gridColumnContribution(of: item, for: sizing, hasContentMinimum: false) + extra)
        }
        guard constraint != .minContent else { return sizes.reduce(gutters, +) }
        for entry in flexibleSpans {
            let space =
                outerWidth(of: entry.item, extra: entry.startExtra + entry.endExtra)
                - Double(entry.range.count - 1) * gap
            fraction = max(fraction, gridFraction(sizes, tracks: tracks, in: entry.range, space: space))
        }
        for index in tracks.indices {
            if let factor = tracks[index].flexFactor {
                sizes[index] = max(sizes[index], fraction * factor)
            }
        }
        return sizes.reduce(gutters, +)
    }

    /// The size of the explicit tracks of a grid without items, for a grid that ignores its contents.
    func emptyGridSize(of box: Box, axis: GridAxis) -> Double {
        let grid = placeGrid(box, width: nil, height: nil, isEmpty: true)
        let (list, gap) = axis == .column ? (grid.columns, grid.columnGap) : (grid.rows, grid.rowGap)
        let explicit = [
            axis == .column ? "grid-template-columns" : "grid-template-rows", "grid-template-areas",
        ]
        guard explicit.contains(where: { !box[$0].isEmpty && box[$0] != "none" }) else { return 0 }
        let gutters = gap * Double(max(0, list.visibleTrackCount - 1))
        return list.tracks.reduce(gutters) { total, track in
            if case .fit = track { return total }
            return total + max(gridMinimum(track, basis: 0), gridMaximum(track, basis: 0) ?? 0)
        }
    }

    /// Lays out a grid container and returns the height of its tracks. `heightLimits` bound an
    /// indefinite height. All sizes are those of the content box.
    func grid(
        _ box: Box,
        width: Double,
        height: Double?,
        heightLimits: ClosedRange<Double> = 0 ... .infinity
    ) -> Double {
        let activeSubgrid = box.gridGeometry?.pendingSubgrid
        box.gridGeometry?.pendingSubgrid = nil
        let (items, placements, columnAxis, rowAxis, columnGap, rowGap) = placeGrid(
            box,
            width: width,
            height: height,
            heightLimits: heightLimits,
            subgrid: activeSubgrid
        )
        let columns = columnAxis.tracks
        let rows = rowAxis.tracks
        let columnCount = columnAxis.visibleTrackCount
        let rowCount = rowAxis.visibleTrackCount
        let rowGutters = rowGap * Double(max(0, rowCount - 1))

        let isRTL = box.directionKind.isRTL
        let columnSizes: [Double]
        let columnOrigin: (start: Double, gap: Double)
        if let colSubgrid = activeSubgrid?.columns {
            let edges = subgridAxisEdges(of: box, axis: .column)
            columnSizes = resolveSubgridTracks(
                parentSizes: colSubgrid.sizes,
                parentGap: colSubgrid.gap,
                subgridGap: columnGap,
                startMBP: edges.start,
                endMBP: edges.end
            )
            columnOrigin = (start: 0, gap: columnGap)
        } else {
            (columnSizes, columnOrigin) = resolveGridColumns(
                columns: columns,
                columnAxis: columnAxis,
                columnGap: columnGap,
                rowAxis: rowAxis,
                items: items,
                placements: placements,
                width: width,
                justifyContent: box["justify-content"],
                isRTL: isRTL
            )
        }

        // Measure intrinsic rows at the final grid area width, including any
        // distributed space between columns spanned by the item (Grid §12.1).
        let rowBasis = height ?? 0
        let rowSizes: [Double]
        let rowOrigin: (start: Double, gap: Double)
        var rowBaselines: [RowBaselineGroup]
        if let rowSubgrid = activeSubgrid?.rows {
            let edges = subgridAxisEdges(of: box, axis: .row)
            rowSizes = resolveSubgridTracks(
                parentSizes: rowSubgrid.sizes,
                parentGap: rowSubgrid.gap,
                subgridGap: rowGap,
                startMBP: edges.start,
                endMBP: edges.end
            )
            rowOrigin = (start: 0, gap: rowGap)
            rowBaselines = [RowBaselineGroup](repeating: RowBaselineGroup(), count: rowCount)
        } else {
            let resolved = resolveGridRows(
                box: box,
                rows: rows,
                rowAxis: rowAxis,
                rowGap: rowGap,
                rowGutters: rowGutters,
                rowBasis: rowBasis,
                height: height,
                heightLimits: heightLimits,
                columns: columns,
                columnAxis: columnAxis,
                columnSizes: columnSizes,
                columnOrigin: columnOrigin,
                items: items,
                placements: placements
            )
            rowSizes = resolved.sizes
            rowOrigin = resolved.origin
            rowBaselines = resolved.baselines
        }

        let contentHeight = rowSizes.reduce(rowGutters, +)
        let columnStarts = gridStarts(
            columnSizes,
            tracks: columns,
            gap: columnOrigin.gap,
            isRTL: isRTL
        )
        let rowStarts = gridStarts(rowSizes, tracks: rows, gap: rowOrigin.gap)
        for (index, item) in items.enumerated() {
            let placement = placements[index]
            let columnStartIndex = isRTL ? placement.columns.upperBound - 1 : placement.columns.lowerBound
            let x = columnOrigin.start + columnStarts[columnStartIndex]
            let y = rowOrigin.start + rowStarts[placement.rows.lowerBound]
            let cellWidth = trackSpan(columnSizes, range: placement.columns, gap: columnOrigin.gap)
            let cellHeight = trackSpan(rowSizes, range: placement.rows, gap: rowOrigin.gap)
            let itemSubgrid = subgridContext(
                for: item,
                parentIsRTL: isRTL,
                placement: placement,
                columnSizes: columnSizes,
                columnGap: columnOrigin.gap,
                columnAxis: columnAxis,
                rowSizes: rowSizes,
                rowGap: rowOrigin.gap,
                rowAxis: rowAxis
            )
            let isColumnSubgrid = itemSubgrid?.columns != nil
            let isRowSubgrid = itemSubgrid?.rows != nil
            let horizontal = gridSelf(item, axis: .column, container: box)
            let vertical = gridSelf(item, axis: .row, container: box)
            let autoLeft = !isColumnSubgrid && item["margin-left"] == "auto"
            let autoRight = !isColumnSubgrid && item["margin-right"] == "auto"
            let autoTop = !isRowSubgrid && item["margin-top"] == "auto"
            let autoBottom = !isRowSubgrid && item["margin-bottom"] == "auto"
            let stretchesX = isColumnSubgrid || (horizontal == "stretch" && !autoLeft && !autoRight)
            let stretchesY = isRowSubgrid || (vertical == "stretch" && !autoTop && !autoBottom)
            let prevGeometry = item.gridGeometry
            if let itemSubgrid {
                item.gridGeometry = GridGeometry(pendingSubgrid: itemSubgrid)
            }
            defer {
                if itemSubgrid != nil, item.gridGeometry?.pendingSubgrid != nil {
                    item.gridGeometry = prevGeometry
                }
            }
            layout(
                item,
                width: cellWidth,
                height: cellHeight,
                stretch: (stretchesX, stretchesY),
                fitContentWidth: !stretchesX,
                forcedWidth: (autoLeft || autoRight)
                    ? nil
                    : gridFilledWidth(
                        of: item,
                        in: cellWidth,
                        height: cellHeight,
                        container: box
                    )
            )
            var resolvedMargin = item.margin
            let freeX = max(0, cellWidth - Double(item.frame.width) - resolvedMargin.horizontal)
            if autoLeft && autoRight {
                let half = (freeX / 2).layoutUnit()
                resolvedMargin.left = half
                resolvedMargin.right = freeX - half
            } else if autoLeft {
                resolvedMargin.left = freeX
            } else if autoRight {
                resolvedMargin.right = freeX
            }
            let freeY = max(0, cellHeight - Double(item.frame.height) - resolvedMargin.vertical)
            if autoTop && autoBottom {
                let half = (freeY / 2).layoutUnit()
                resolvedMargin.top = half
                resolvedMargin.bottom = freeY - half
            } else if autoTop {
                resolvedMargin.top = freeY
            } else if autoBottom {
                resolvedMargin.bottom = freeY
            }
            item.margin = resolvedMargin
            let offsetX =
                (autoLeft || autoRight || isColumnSubgrid)
                ? 0
                : gridAlignOffset(
                    horizontal,
                    available: cellWidth - resolvedMargin.horizontal,
                    used: Double(item.frame.width),
                    isRTL: isRTL,
                    selfRTL: item.directionKind.isRTL
                )
            let verticalPosition = BoxAlignment(vertical).kind
            let isFirstBaseline =
                !autoTop && !autoBottom && !isRowSubgrid && placement.rows.count == 1
                && (verticalPosition == .baseline || verticalPosition == .firstBaseline)
                && rowBaselines[placement.rows.lowerBound].hasFirst
            let isLastBaseline =
                !autoTop && !autoBottom && !isRowSubgrid && placement.rows.count == 1
                && verticalPosition == .lastBaseline
                && rowBaselines[placement.rows.lowerBound].hasLast
            let offsetY: Double
            if autoTop || autoBottom || isRowSubgrid {
                offsetY = 0
            } else if isFirstBaseline {
                let baseline = item.firstBaseline ?? Double(item.frame.height)
                offsetY =
                    rowBaselines[placement.rows.lowerBound].firstAscent - resolvedMargin.top - baseline
            } else if isLastBaseline {
                let baseline = item.lastBaseline ?? Double(item.frame.height)
                offsetY =
                    cellHeight - resolvedMargin.top
                    - rowBaselines[placement.rows.lowerBound].lastDescent - baseline
            } else {
                offsetY = gridAlignOffset(
                    vertical,
                    available: cellHeight - resolvedMargin.vertical,
                    used: Double(item.frame.height)
                )
            }
            item.frame.origin.x = CGFloat(x + offsetX + resolvedMargin.left)
            item.frame.origin.y = CGFloat(y + offsetY + resolvedMargin.top)
        }
        if rowCount > 0, let firstItem = items.first {
            let firstContentBaseline =
                rowBaselines[0].hasFirst
                ? rowOrigin.start + rowStarts[0] + rowBaselines[0].firstAscent
                : Double(firstItem.frame.minY) + (firstItem.firstBaseline ?? Double(firstItem.frame.height))
            box.firstGridBaseline = box.border.top + box.padding.top + firstContentBaseline
        } else {
            box.firstGridBaseline = nil
        }
        if rowCount > 0, let lastItem = items.last {
            let lastRow = rowCount - 1
            let lastContentBaseline =
                rowBaselines[lastRow].hasLast
                ? rowOrigin.start + rowStarts[lastRow] + rowSizes[lastRow] - rowBaselines[lastRow].lastDescent
                : Double(lastItem.frame.minY) + (lastItem.lastBaseline ?? Double(lastItem.frame.height))
            box.lastGridBaseline = box.border.top + box.padding.top + lastContentBaseline
        } else {
            box.lastGridBaseline = nil
        }
        box.resolvedGridColumns = serializeGridTracks(columnSizes, axis: columnAxis)
        box.resolvedGridRows = serializeGridTracks(rowSizes, axis: rowAxis)
        box.gridGeometry = GridGeometry(
            columns: GridAxisGeometry(
                starts: columnStarts.map { columnOrigin.start + $0 },
                ends: zip(columnStarts, columnSizes).map { columnOrigin.start + $0 + $1 },
                gap: columnOrigin.gap,
                explicitOffset: columnAxis.offset,
                lookup: columnAxis.lookup,
                hasTracks: columnAxis.hasDeclaredOrGeneratedTracks && !columnSizes.isEmpty,
                isRTL: isRTL
            ),
            rows: GridAxisGeometry(
                starts: rowStarts.map { rowOrigin.start + $0 },
                ends: zip(rowStarts, rowSizes).map { rowOrigin.start + $0 + $1 },
                gap: rowOrigin.gap,
                explicitOffset: rowAxis.offset,
                lookup: rowAxis.lookup,
                hasTracks: rowAxis.hasDeclaredOrGeneratedTracks && !rowSizes.isEmpty,
                isRTL: false
            )
        )
        return contentHeight
    }

    private struct RowBaselineGroup {
        var firstAscent = 0.0
        var firstDescent = 0.0
        var lastAscent = 0.0
        var lastDescent = 0.0
        var hasFirst = false
        var hasLast = false
    }

    private func resolveGridColumns(
        columns: [GridTrack],
        columnAxis: GridTrackList,
        columnGap: Double,
        rowAxis: GridTrackList,
        items: [Box],
        placements: [GridPlacement],
        width: Double,
        justifyContent: String,
        isRTL: Bool = false
    ) -> (sizes: [Double], origin: (start: Double, gap: Double)) {
        let columnCount = columnAxis.visibleTrackCount
        let columnGutters = columnGap * Double(max(0, columnCount - 1))
        var columnSizes = columns.map { gridMinimum($0, basis: width) }
        var columnLimits = gridInitialGrowthLimits(columns, bases: columnSizes, basis: width)
        var columnEntries: [(item: Box, range: Range<Int>, startExtra: Double, endExtra: Double)] = []
        var edgeFloors: [(index: Int, extra: Double)] = []
        for (index, item) in items.enumerated() {
            let range = placements[index].columns.clamped(to: columns.indices)
            guard !range.isEmpty else { continue }
            if subgridAxisTemplate(item, axis: .column) != nil {
                collectSubgridColumnContributions(
                    subgrid: item,
                    parentRange: range,
                    parentRootIndices: Array(range),
                    parentRowRange: subgridAxisTemplate(item, axis: .row) != nil
                        ? placements[index].rows.clamped(to: rowAxis.tracks.indices) : nil,
                    parentGap: columnGap,
                    parentIsRTL: isRTL,
                    parentColumnAxis: columnAxis,
                    parentRowAxis: rowAxis,
                    parentStartLoss: nil,
                    parentEndLoss: nil,
                    into: &columnEntries,
                    edgeFloors: &edgeFloors
                )
            } else {
                columnEntries.append((item, range, 0, 0))
            }
        }
        for (trackIndex, extra) in edgeFloors where columns.indices.contains(trackIndex) {
            if columns[trackIndex].hasIntrinsicMinimum {
                columnSizes[trackIndex] = max(columnSizes[trackIndex], extra)
            }
        }
        var spanningColumns: [(item: Box, range: Range<Int>, startExtra: Double, endExtra: Double)] = []
        var flexibleColumnSpans: [(item: Box, range: Range<Int>, startExtra: Double, endExtra: Double)] = []
        for entry in columnEntries {
            let item = entry.item
            let range = entry.range
            let extra = entry.startExtra + entry.endExtra
            if range.count == 1 {
                let trackIndex = range.lowerBound
                let track = columns[trackIndex]
                if track.hasIntrinsicMinimum {
                    let fixedMax = gridMaximum(track, basis: width)
                    let adjustedMax = fixedMax.map { max(0, $0 - extra) }
                    let contribution = max(
                        0,
                        gridColumnContribution(
                            of: item,
                            for: track.minimumTrack,
                            fixedMax: adjustedMax
                        ) + extra
                    )
                    columnSizes[trackIndex] = max(columnSizes[trackIndex], contribution)
                }
                if track.hasIntrinsicMaximum {
                    let sizing: GridTrack = track.maximumTrack == .minContent ? .minContent : .maxContent
                    let contribution = max(0, gridColumnContribution(of: item, for: sizing) + extra)
                    columnLimits[trackIndex] = max(columnLimits[trackIndex] ?? 0, contribution)
                }
            } else if range.contains(where: { columns[$0].flexFactor != nil }) {
                flexibleColumnSpans.append(entry)
            } else {
                spanningColumns.append(entry)
            }
        }
        for entry in spanningColumns.sorted(by: { $0.range.count < $1.range.count }) {
            let item = entry.item
            let range = entry.range
            let extra = entry.startExtra + entry.endExtra
            let intrinsicMin = range.filter { columns[$0].hasIntrinsicMinimum }
            if !intrinsicMin.isEmpty {
                let minimumContribution = max(0, gridColumnContribution(of: item, for: .auto) + extra)
                let deficit = max(
                    0,
                    minimumContribution - trackSpan(columnSizes, range: range, gap: columnGap)
                )
                gridDistributeToBases(
                    &columnSizes,
                    limits: columnLimits,
                    recipients: intrinsicMin,
                    extra: deficit,
                    allowBeyondLimit: true
                )
            }
            let contentMin = range.filter {
                columns[$0].minimumTrack == .minContent || columns[$0].minimumTrack == .maxContent
            }
            if !contentMin.isEmpty {
                let minContent = max(0, gridColumnContribution(of: item, for: .minContent) + extra)
                let deficit = max(0, minContent - trackSpan(columnSizes, range: range, gap: columnGap))
                gridDistributeToBases(
                    &columnSizes,
                    limits: columnLimits,
                    recipients: contentMin,
                    extra: deficit,
                    allowBeyondLimit: true
                )
            }
            let maxContentMin = range.filter { columns[$0].minimumTrack == .maxContent }
            if !maxContentMin.isEmpty {
                let maxContent = max(0, gridColumnContribution(of: item, for: .maxContent) + extra)
                let deficit = max(0, maxContent - trackSpan(columnSizes, range: range, gap: columnGap))
                gridDistributeToBases(
                    &columnSizes,
                    limits: columnLimits,
                    recipients: maxContentMin,
                    extra: deficit,
                    allowBeyondLimit: true
                )
            }
            for trackIndex in range {
                if let limit = columnLimits[trackIndex], limit < columnSizes[trackIndex] {
                    columnLimits[trackIndex] = columnSizes[trackIndex]
                }
            }
            let intrinsicMax = range.filter { columns[$0].hasIntrinsicMaximum }
            if !intrinsicMax.isEmpty {
                let minContent = max(0, gridColumnContribution(of: item, for: .minContent) + extra)
                gridDistributeToLimits(
                    &columnLimits,
                    bases: columnSizes,
                    range: range,
                    gap: columnGap,
                    recipients: intrinsicMax,
                    contribution: minContent
                )
            }
            let maxContentMax = range.filter {
                columns[$0].maximumTrack == .maxContent || columns[$0].maximumTrack == .auto
            }
            if !maxContentMax.isEmpty {
                let maxContent = max(0, gridColumnContribution(of: item, for: .maxContent) + extra)
                gridDistributeToLimits(
                    &columnLimits,
                    bases: columnSizes,
                    range: range,
                    gap: columnGap,
                    recipients: maxContentMax,
                    contribution: maxContent
                )
            }
        }
        gridGrowFlexibleTracks(
            &columnSizes,
            tracks: columns,
            spans: flexibleColumnSpans.map { ($0.item, $0.range) },
            gap: columnGap
        ) { item, sizing in
            let extra =
                flexibleColumnSpans.first { $0.item === item }.map { $0.startExtra + $0.endExtra } ?? 0
            return max(0, gridColumnContribution(of: item, for: sizing, hasContentMinimum: false) + extra)
        }
        let resolvedColumnLimits = gridResolveLimits(columnLimits, bases: columnSizes)
        gridMaximizeTracks(
            &columnSizes,
            limits: resolvedColumnLimits,
            available: width,
            gutters: columnGutters
        )
        gridExpandFlexible(&columnSizes, tracks: columns, available: width, gutters: columnGutters)
        if gridUsesStretchContent(justifyContent) {
            gridStretchAutomatic(&columnSizes, tracks: columns, available: width, gutters: columnGutters)
        }
        let contentWidth = columnSizes.reduce(columnGutters, +)
        let origin = Self.distributeGridColumns(
            justifyContent,
            free: width - contentWidth,
            count: columnCount,
            baseGap: columnGap,
            isRTL: isRTL
        )
        return (columnSizes, origin)
    }

    /// Distributes column tracks along the inline axis, resolving `justify-content` against `isRTL`.
    private static func distributeGridColumns(
        _ rawAlignment: String,
        free: Double,
        count: Int,
        baseGap: Double,
        isRTL: Bool
    ) -> (start: Double, gap: Double) {
        let base = Self.distributeContent(rawAlignment, free: free, count: count, baseGap: baseGap)
        guard isRTL else { return base }
        let alignment = BoxAlignment(rawAlignment)
        if free < 0,
            alignment.isSafe || alignment.kind == .spaceAround || alignment.kind == .spaceEvenly
        {
            return (free, base.gap)
        }
        switch alignment.kind {
        case .normal, .stretch, .start, .flexStart, .selfStart, .right:
            return (free, base.gap)
        case .end, .flexEnd, .selfEnd, .left:
            return (0, base.gap)
        case .spaceBetween where count <= 1 || free < 0:
            return (free, base.gap)
        default:
            return alignment.position.isEmpty ? (free, base.gap) : base
        }
    }

    private func resolveGridRows(
        box: Box,
        rows: [GridTrack],
        rowAxis: GridTrackList,
        rowGap: Double,
        rowGutters: Double,
        rowBasis: Double,
        height: Double?,
        heightLimits: ClosedRange<Double>,
        columns: [GridTrack],
        columnAxis: GridTrackList,
        columnSizes: [Double],
        columnOrigin: (start: Double, gap: Double),
        items: [Box],
        placements: [GridPlacement]
    ) -> (sizes: [Double], origin: (start: Double, gap: Double), baselines: [RowBaselineGroup]) {
        let rowCount = rowAxis.visibleTrackCount
        var rowSizes = rows.map { gridMinimum($0, basis: rowBasis) }
        var rowLimits = gridInitialGrowthLimits(rows, bases: rowSizes, basis: rowBasis)

        struct RowMeasureEntry {
            let item: Box
            let container: Box
            let range: Range<Int>
            let cellWidth: Double
            let extra: Double
            let subgridColumns: SubgridAxisContext?
        }

        var entries: [RowMeasureEntry] = []
        var edgeFloors: [(index: Int, extra: Double)] = []
        for index in items.indices {
            let item = items[index]
            let range = placements[index].rows.clamped(to: rows.indices)
            guard !range.isEmpty else { continue }
            let colRange = placements[index].columns.clamped(to: columns.indices)
            let cellWidth = trackSpan(columnSizes, range: colRange, gap: columnOrigin.gap)
            if subgridAxisTemplate(item, axis: .row) != nil {
                var subEntries: [SubgridRowContribution] = []
                collectSubgridRowContributions(
                    subgrid: item,
                    parentCellWidth: cellWidth,
                    parentColRange: colRange,
                    parentColSizes: columnSizes,
                    parentColGap: columnOrigin.gap,
                    parentColAxis: columnAxis,
                    parentIsRTL: box.directionKind.isRTL,
                    parentRowRange: range,
                    parentRowGap: rowGap,
                    parentRowAxis: rowAxis,
                    parentLeftLoss: nil,
                    parentRightLoss: nil,
                    into: &subEntries,
                    edgeFloors: &edgeFloors
                )
                for sub in subEntries {
                    entries.append(
                        RowMeasureEntry(
                            item: sub.item,
                            container: sub.container,
                            range: sub.range,
                            cellWidth: sub.cellWidth,
                            extra: sub.startExtra + sub.endExtra,
                            subgridColumns: sub.subgridColumns
                        )
                    )
                }
            } else {
                let colSubgrid =
                    subgridAxisTemplate(item, axis: .column) != nil
                    ? makeSubgridAxisContext(
                        range: colRange,
                        sizes: columnSizes,
                        gap: columnOrigin.gap,
                        axis: columnAxis,
                        reversed: box.directionKind.isRTL != item.directionKind.isRTL
                    ) : nil
                entries.append(
                    RowMeasureEntry(
                        item: item,
                        container: box,
                        range: range,
                        cellWidth: cellWidth,
                        extra: 0,
                        subgridColumns: colSubgrid
                    )
                )
            }
        }

        for (rowIndex, extra) in edgeFloors where rows.indices.contains(rowIndex) {
            if rows[rowIndex].hasIntrinsicMinimum {
                rowSizes[rowIndex] = max(rowSizes[rowIndex], extra)
            }
        }

        var measuredItems = [Bool](repeating: false, count: entries.count)
        func measureItemHeight(_ index: Int) -> Double {
            let entry = entries[index]
            let item = entry.item
            if !measuredItems[index] {
                let id = ObjectIdentifier(item)
                let cellWidth = entry.cellWidth
                let isColSubgrid = entry.subgridColumns != nil
                prepare(item, width: cellWidth)
                if !isColSubgrid, let cached = columnMinimums[id], cached.width == cellWidth {
                    return max(0, cached.height + item.margin.vertical + entry.extra)
                }
                let horizontal = gridSelf(item, axis: .column, container: entry.container)
                let stretchesX = isColSubgrid || horizontal == "stretch"
                let prevGeometry = item.gridGeometry
                if let colSubgrid = entry.subgridColumns {
                    item.gridGeometry = GridGeometry(pendingSubgrid: SubgridContext(columns: colSubgrid))
                }
                defer {
                    if entry.subgridColumns != nil, item.gridGeometry?.pendingSubgrid != nil {
                        item.gridGeometry = prevGeometry
                    }
                }
                layout(
                    item,
                    width: cellWidth,
                    stretch: (stretchesX, false),
                    fitContentWidth: !stretchesX,
                    forcedWidth: gridFilledWidth(
                        of: item,
                        in: cellWidth,
                        height: nil,
                        container: entry.container
                    )
                )
                if !isColSubgrid {
                    columnMinimums[id] = (cellWidth, Double(item.frame.height))
                }
                measuredItems[index] = true
            }
            return max(0, Double(item.frame.height) + item.margin.vertical + entry.extra)
        }
        func rowMinimum(
            of index: Int,
            fixedMax: Double? = nil,
            hasContentMinimum: Bool = true
        ) -> Double {
            let entry = entries[index]
            prepare(entry.item, width: entry.cellWidth)
            let adjustedMax = fixedMax.map { max(0, $0 - entry.extra) }
            return max(
                0,
                gridRowMinimumContribution(
                    of: entry.item,
                    measured: max(0, measureItemHeight(index) - entry.extra),
                    height: height,
                    fixedMax: adjustedMax,
                    hasContentMinimum: hasContentMinimum
                ) + entry.extra
            )
        }
        var spanningRows: [(index: Int, range: Range<Int>)] = []
        var flexibleRowSpans: [(item: Int, range: Range<Int>)] = []
        for index in entries.indices {
            let range = entries[index].range
            guard !range.isEmpty else { continue }
            if range.count == 1 {
                let row = range.lowerBound
                let track = rows[row]
                if track.hasIntrinsicMinimum {
                    let contribution =
                        track.minimumTrack == .auto
                        ? rowMinimum(of: index, fixedMax: gridMaximum(track, basis: rowBasis))
                        : measureItemHeight(index)
                    rowSizes[row] = max(rowSizes[row], contribution)
                }
                if track.hasIntrinsicMaximum {
                    rowLimits[row] = max(rowLimits[row] ?? 0, measureItemHeight(index))
                }
            } else if range.contains(where: { rows[$0].flexFactor != nil }) {
                flexibleRowSpans.append((index, range))
            } else {
                spanningRows.append((index, range))
            }
        }
        for (index, range) in spanningRows.sorted(by: { $0.range.count < $1.range.count }) {
            let intrinsicMin = range.filter { rows[$0].hasIntrinsicMinimum }
            let intrinsicMax = range.filter { rows[$0].hasIntrinsicMaximum }
            guard !intrinsicMin.isEmpty || !intrinsicMax.isEmpty else { continue }
            let measured = measureItemHeight(index)
            if !intrinsicMin.isEmpty {
                let extra = max(0, rowMinimum(of: index) - trackSpan(rowSizes, range: range, gap: rowGap))
                gridDistributeToBases(
                    &rowSizes,
                    limits: rowLimits,
                    recipients: intrinsicMin,
                    extra: extra,
                    allowBeyondLimit: true
                )
            }
            let contentMin = range.filter {
                rows[$0].minimumTrack == .minContent || rows[$0].minimumTrack == .maxContent
            }
            if !contentMin.isEmpty {
                let extra = max(0, measured - trackSpan(rowSizes, range: range, gap: rowGap))
                gridDistributeToBases(
                    &rowSizes,
                    limits: rowLimits,
                    recipients: contentMin,
                    extra: extra,
                    allowBeyondLimit: true
                )
            }
            for row in range {
                if let limit = rowLimits[row], limit < rowSizes[row] {
                    rowLimits[row] = rowSizes[row]
                }
            }
            if !intrinsicMax.isEmpty {
                gridDistributeToLimits(
                    &rowLimits,
                    bases: rowSizes,
                    range: range,
                    gap: rowGap,
                    recipients: intrinsicMax,
                    contribution: measured
                )
            }
        }
        gridGrowFlexibleTracks(
            &rowSizes,
            tracks: rows,
            spans: flexibleRowSpans,
            gap: rowGap
        ) { item, sizing in
            sizing == .auto ? rowMinimum(of: item, hasContentMinimum: false) : measureItemHeight(item)
        }
        // CSS Grid 2 §11.6: compute per-row first/last baseline groups and grow intrinsic rows
        // to accommodate max ascent + max descent before final row distribution and placement.
        var rowBaselines = [RowBaselineGroup](repeating: RowBaselineGroup(), count: rowCount)
        for index in entries.indices {
            let entry = entries[index]
            let item = entry.item
            guard entry.container === box else { continue }
            let range = entry.range
            guard range.count == 1 else { continue }
            let autoTop = item["margin-top"] == "auto"
            let autoBottom = item["margin-bottom"] == "auto"
            guard !autoTop, !autoBottom else { continue }
            let position = BoxAlignment(gridSelf(item, axis: .row, container: box)).kind
            let isFirst = position == .baseline || position == .firstBaseline
            let isLast = position == .lastBaseline
            guard isFirst || isLast else { continue }
            let row = range.lowerBound
            if !measuredItems[index] {
                let cellWidth = entry.cellWidth
                let isColSubgrid = entry.subgridColumns != nil
                let horizontal = gridSelf(item, axis: .column, container: box)
                let autoLeft = !isColSubgrid && item["margin-left"] == "auto"
                let autoRight = !isColSubgrid && item["margin-right"] == "auto"
                let stretchesX = isColSubgrid || (horizontal == "stretch" && !autoLeft && !autoRight)
                let prevGeometry = item.gridGeometry
                if let colSubgrid = entry.subgridColumns {
                    item.gridGeometry = GridGeometry(pendingSubgrid: SubgridContext(columns: colSubgrid))
                }
                defer {
                    if entry.subgridColumns != nil, item.gridGeometry?.pendingSubgrid != nil {
                        item.gridGeometry = prevGeometry
                    }
                }
                layout(
                    item,
                    width: cellWidth,
                    height: rowSizes[row],
                    stretch: (stretchesX, false),
                    fitContentWidth: !stretchesX,
                    forcedWidth: (autoLeft || autoRight)
                        ? nil
                        : gridFilledWidth(
                            of: item,
                            in: cellWidth,
                            height: rowSizes[row],
                            container: box
                        )
                )
                measuredItems[index] = true
            }
            if isFirst {
                let baseline = item.firstBaseline ?? Double(item.frame.height)
                rowBaselines[row].firstAscent = max(
                    rowBaselines[row].firstAscent,
                    item.margin.top + baseline
                )
                rowBaselines[row].firstDescent = max(
                    rowBaselines[row].firstDescent,
                    Double(item.frame.height) - baseline + item.margin.bottom
                )
                rowBaselines[row].hasFirst = true
            } else {
                let baseline = item.lastBaseline ?? Double(item.frame.height)
                rowBaselines[row].lastAscent = max(
                    rowBaselines[row].lastAscent,
                    item.margin.top + baseline
                )
                rowBaselines[row].lastDescent = max(
                    rowBaselines[row].lastDescent,
                    Double(item.frame.height) - baseline + item.margin.bottom
                )
                rowBaselines[row].hasLast = true
            }
        }
        for row in 0..<rowCount where rows[row].hasIntrinsicMinimum {
            let group = rowBaselines[row]
            if group.hasFirst {
                rowSizes[row] = max(rowSizes[row], group.firstAscent + group.firstDescent)
            }
            if group.hasLast {
                rowSizes[row] = max(rowSizes[row], group.lastAscent + group.lastDescent)
            }
        }

        gridGrowRows(
            &rowSizes,
            tracks: rows,
            limits: gridResolveLimits(rowLimits, bases: rowSizes),
            height: height,
            heightLimits: heightLimits,
            gutters: rowGutters,
            stretches: gridUsesStretchContent(box["align-content"])
        ) { sizes in
            gridExpandIndefiniteFlexibleRows(
                &sizes,
                tracks: rows,
                ranges: entries.map(\.range),
                gap: rowGap,
                measure: measureItemHeight
            )
        }

        let contentHeight = rowSizes.reduce(rowGutters, +)
        let usedHeight = height ?? max(heightLimits.lowerBound, min(contentHeight, heightLimits.upperBound))
        let rowOrigin = Self.distributeContent(
            box["align-content"],
            free: usedHeight - contentHeight,
            count: rowCount,
            baseGap: rowGap
        )
        return (rowSizes, rowOrigin, rowBaselines)
    }

    /// CSS Grid 2 §9.1: computes the containing block of an absolutely positioned
    /// grid child from its grid-placement properties. Lines that are `auto`,
    /// unresolved spans, non-existent named lines, or outside the existing implicit
    /// grid snap to the grid container's padding edge.
    func gridAbsoluteContainingBlock(for child: Box, in parent: Box, paddingBox: CGRect) -> CGRect {
        guard let geometry = parent.gridGeometry else { return paddingBox }
        let x = geometry.columns.resolve(
            for: child,
            axis: .column,
            paddingStart: Double(paddingBox.minX),
            paddingEnd: Double(paddingBox.maxX)
        )
        let y = geometry.rows.resolve(
            for: child,
            axis: .row,
            paddingStart: Double(paddingBox.minY),
            paddingEnd: Double(paddingBox.maxY)
        )
        return CGRect(
            x: x.start,
            y: y.start,
            width: max(0, x.end - x.start),
            height: max(0, y.end - y.start)
        )
    }

    private func serializeGridTracks(_ sizes: [Double], axis: GridTrackList) -> String {
        guard axis.hasDeclaredOrGeneratedTracks, !sizes.isEmpty else { return "none" }
        var parts: [String] = []
        parts.reserveCapacity(sizes.count * 2 + 1)
        func appendNames(_ index: Int) {
            guard axis.lineNames.indices.contains(index), !axis.lineNames[index].isEmpty else { return }
            parts.append("[\(axis.lineNames[index].joined(separator: " "))]")
        }
        for (index, size) in sizes.enumerated() {
            appendNames(index)
            parts.append("\(cssOMNumber(size == 0 ? 0 : size))px")
        }
        appendNames(sizes.count)
        return parts.joined(separator: " ")
    }
}

extension Engine {
    // CSS Grid §5.4 recommends supporting lines −10,000…10,000. Use
    // this range for numeric expansion, where one integer can request
    // more storage than is addressable. Explicit lists and actual items
    // are already represented by the input and can grow beyond it.
    private static let gridExpansionRange = 10_000
    fileprivate static let gridGrowthTolerance = 0.0001

    enum GridAxis { case row, column }

    fileprivate struct GridCell {
        let row: Int
        let column: Int
    }

    private typealias GridOccupancy = [Int: IndexSet]

    fileprivate struct GridPlacement {
        var columns: Range<Int>
        var rows: Range<Int>

        var transposed: GridPlacement { GridPlacement(columns: rows, rows: columns) }
    }

    fileprivate struct GridAxisPlacement {
        let range: Range<Int>?
        let span: Int

        init(start: Int?, end: Int?, span: Int) {
            self.span = span
            switch (start, end) {
            case (let start?, let end?) where start != end:
                range = min(start, end)..<max(start, end)
            case (let start?, _):
                range = start..<(start + span)
            case (nil, let end?):
                range = (end - span)..<end
            case (nil, nil):
                range = nil
            }
        }
    }

    struct GridGeometry {
        fileprivate let columns: GridAxisGeometry
        fileprivate let rows: GridAxisGeometry
        fileprivate var pendingSubgrid: SubgridContext?

        fileprivate init(columns: GridAxisGeometry, rows: GridAxisGeometry) {
            self.columns = columns
            self.rows = rows
            self.pendingSubgrid = nil
        }

        fileprivate init(pendingSubgrid: SubgridContext) {
            self.columns = .empty
            self.rows = .empty
            self.pendingSubgrid = pendingSubgrid
        }
    }

    fileprivate struct GridAxisGeometry {
        static let empty = GridAxisGeometry(
            starts: [],
            ends: [],
            gap: 0,
            explicitOffset: 0,
            lookup: GridLineLookup(lineNames: [], areas: [:], explicitTrackCount: 0),
            hasTracks: false,
            isRTL: false
        )

        let starts: [Double]
        let ends: [Double]
        let gap: Double
        let explicitOffset: Int
        let lookup: GridLineLookup
        let hasTracks: Bool
        let isRTL: Bool

        func resolve(
            for item: Box,
            axis: GridAxis,
            paddingStart: Double,
            paddingEnd: Double
        ) -> (start: Double, end: Double) {
            let (rawStart, rawEnd) = lookup.placementSides(for: item, axis: axis)
            let range = resolveLines(start: rawStart, end: rawEnd, axis: axis)
            if isRTL {
                let right =
                    range.start.map { $0 >= ends.count ? starts[starts.count - 1] : ends[$0] } ?? paddingEnd
                let left = range.end.map { $0 <= 0 ? ends[0] : starts[$0 - 1] } ?? paddingStart
                return (left, max(left, right))
            }
            let start = range.start.map { startEdge(of: $0) } ?? paddingStart
            let end = range.end.map { endEdge(of: $0) } ?? paddingEnd
            return (start, max(start, end))
        }

        private func startEdge(of line: Int) -> Double {
            line >= starts.count ? ends[ends.count - 1] : starts[line]
        }

        private func endEdge(of line: Int) -> Double {
            line <= 0 ? starts[0] : ends[line - 1]
        }

        private func inBounds(_ explicitLine: Int?) -> Int? {
            guard let explicitLine, hasTracks else { return nil }
            let shifted = explicitLine + explicitOffset
            return (0...starts.count).contains(shifted) ? shifted : nil
        }

        private func resolveLines(start: String, end: String, axis: GridAxis) -> (start: Int?, end: Int?) {
            if start.isEmpty && end.isEmpty { return (nil, nil) }
            var resolvedStart = lookup.line(start, axis: axis, end: false, strict: true)
            var resolvedEnd = lookup.line(end, axis: axis, end: true, strict: true)
            let startSpan = Engine.gridSpanSpec(start)
            let endSpan = Engine.gridSpanSpec(end)
            // CSS Grid 2 §8.3.1: swap reversed explicit lines; drop end if equal.
            if let s = resolvedStart, let e = resolvedEnd {
                if s > e {
                    swap(&resolvedStart, &resolvedEnd)
                } else if s == e {
                    resolvedEnd = nil
                }
            }
            // CSS Grid 2 §9.1: resolve a span against an existing anchor line;
            // unanchored spans (against auto, another span, or a non-existent line)
            // are treated as auto.
            if let startSpan {
                if let anchor = resolvedEnd, inBounds(anchor) != nil {
                    if let spanName = startSpan.name {
                        resolvedStart = lookup.resolveNamedSpan(
                            spanName,
                            count: startSpan.count,
                            from: anchor,
                            forward: false,
                            strict: true
                        )
                    } else {
                        resolvedStart = anchor - startSpan.count
                    }
                }
            } else if let endSpan {
                if let anchor = resolvedStart, inBounds(anchor) != nil {
                    if let spanName = endSpan.name {
                        resolvedEnd = lookup.resolveNamedSpan(
                            spanName,
                            count: endSpan.count,
                            from: anchor,
                            forward: true,
                            strict: true
                        )
                    } else {
                        resolvedEnd = anchor + endSpan.count
                    }
                }
            }
            return (inBounds(resolvedStart), inBounds(resolvedEnd))
        }
    }

    fileprivate struct GridLineLookup {
        let explicitTrackCount: Int
        let areas: [String: Range<Int>]
        let namedLines: [String: [Int]]

        init(
            lineNames: [[String]],
            areas: [String: Range<Int>],
            explicitTrackCount: Int,
            inheritedAreaLineNames: [[String]] = []
        ) {
            self.explicitTrackCount = explicitTrackCount
            self.areas = areas
            var namedLines: [String: [Int]] = [:]
            for (lineIndex, names) in lineNames.enumerated() {
                for lineName in names { namedLines[lineName, default: []].append(lineIndex) }
            }
            for (lineIndex, names) in inheritedAreaLineNames.enumerated() {
                for lineName in names { namedLines[lineName, default: []].append(lineIndex) }
            }
            for (areaName, range) in areas {
                namedLines["\(areaName)-start", default: []].append(range.lowerBound)
                namedLines["\(areaName)-end", default: []].append(range.upperBound)
            }
            for key in namedLines.keys { namedLines[key]?.sort() }
            self.namedLines = namedLines
        }

        func resolveNamedLine(_ lineName: String, count: Int, strict: Bool = false) -> Int? {
            let positions = namedLines[lineName] ?? []
            if count > 0 {
                if count <= positions.count { return positions[count - 1] }
                if strict { return nil }
                return min(
                    max(explicitTrackCount, Engine.gridExpansionRange),
                    explicitTrackCount + (count - positions.count)
                )
            }
            let index = positions.count + count
            if index >= 0 { return positions[index] }
            if strict { return nil }
            return max(-Engine.gridExpansionRange, index)
        }

        func resolveNamedSpan(
            _ lineName: String,
            count: Int,
            from anchor: Int,
            forward: Bool,
            strict: Bool = false
        ) -> Int? {
            let positions = namedLines[lineName] ?? []
            if forward {
                let candidates = positions.filter { $0 > anchor }
                if count <= candidates.count { return candidates[count - 1] }
                if strict { return nil }
                return min(
                    max(explicitTrackCount, Engine.gridExpansionRange),
                    max(anchor, explicitTrackCount) + (count - candidates.count)
                )
            }
            let candidates = positions.filter { $0 < anchor }
            let index = candidates.count - count
            if index >= 0 { return candidates[index] }
            if strict { return nil }
            return max(-Engine.gridExpansionRange, min(anchor, 0) + index)
        }

        func line(_ value: String, axis: GridAxis, end: Bool, strict: Bool = false) -> Int? {
            if let line = Engine.gridLinePosition(value, explicitTrackCount: explicitTrackCount) {
                return line
            }
            let pieces = splitWhitespace(value)
            guard (1...2).contains(pieces.count), pieces[0].lowercased() != "span" else { return nil }
            if pieces.count == 1 {
                let ident = pieces[0]
                if ident.lowercased() == "auto" { return nil }
                // CSS Grid 2 §8.3.1: bare ident matches `<ident>-start`/`-end` from areas or explicit lines.
                if let range = areas[ident] {
                    return end ? range.upperBound : range.lowerBound
                }
                let edgeKey = "\(ident)\(end ? "-end" : "-start")"
                if let edgePositions = namedLines[edgeKey], let first = edgePositions.first {
                    return first
                }
                return resolveNamedLine(ident, count: 1, strict: strict)
            }
            let parsed: (count: Int, ident: String)?
            if let count = Int(pieces[0]), count != 0 {
                parsed = (count, pieces[1])
            } else if let count = Int(pieces[1]), count != 0 {
                parsed = (count, pieces[0])
            } else {
                parsed = nil
            }
            guard let parsed, parsed.ident.lowercased() != "auto", parsed.ident.lowercased() != "span" else {
                return nil
            }
            return resolveNamedLine(parsed.ident, count: parsed.count, strict: strict)
        }

        func placementSides(for item: Box, axis: GridAxis) -> (start: String, end: String) {
            let property = axis == .column ? "grid-column" : "grid-row"
            let startProperty = axis == .column ? "grid-column-start" : "grid-row-start"
            let endProperty = axis == .column ? "grid-column-end" : "grid-row-end"
            let areaLines = axis == .column ? [1, 3] : [0, 2]
            let shorthandValue = item[property]
            let areaValue = item["grid-area"]
            let shorthand = shorthandValue.isEmpty ? [] : gridPlacementLines(property, shorthandValue) ?? []
            let area = areaValue.isEmpty ? [] : gridPlacementLines("grid-area", areaValue) ?? []
            func value(_ side: Int) -> String {
                let longhand = item[side == 0 ? startProperty : endProperty]
                if !longhand.isEmpty { return longhand }
                return shorthand.indices.contains(side)
                    ? shorthand[side] : area.isEmpty ? "" : area[areaLines[side]]
            }
            return (value(0), value(1))
        }
    }

    fileprivate struct GridTrackList {
        var tracks: [GridTrack]
        var lineNames: [[String]]
        let implicit: [GridTrack]
        let explicitEnd: Int
        let autoFit: Range<Int>?
        let offset: Int
        let placements: [GridAxisPlacement]
        let hasDeclaredOrGeneratedTracks: Bool
        let lookup: GridLineLookup
        let isSubgrid: Bool
        let areaLineNames: [[String]]

        var visibleTrackCount: Int { autoFit == nil ? tracks.count : tracks.count { $0 != .collapsed } }

        mutating func collapseEmptyTracks(
            _ placements: [GridPlacement],
            span: KeyPath<GridPlacement, Range<Int>>
        ) {
            guard let autoFit else { return }
            // Each occupied span opens and closes a run along this axis.
            var boundaries = [Int](repeating: 0, count: autoFit.count + 1)
            for placement in placements {
                let overlap = placement[keyPath: span].clamped(to: autoFit)
                guard !overlap.isEmpty else { continue }
                boundaries[overlap.lowerBound - autoFit.lowerBound] += 1
                boundaries[overlap.upperBound - autoFit.lowerBound] -= 1
            }
            var occupied = 0
            for (index, track) in autoFit.enumerated() {
                occupied += boundaries[index]
                if occupied == 0 { tracks[track] = .collapsed }
            }
        }

        func shifted(_ range: Range<Int>?) -> Range<Int>? {
            guard let range else { return nil }
            let raw = (range.lowerBound + offset)..<(range.upperBound + offset)
            return isSubgrid ? Engine.clampSubgridRange(raw, count: tracks.count) : raw
        }

        mutating func extend(to end: Int) {
            if isSubgrid { return }
            while tracks.count < end {
                let patternIndex =
                    tracks.count >= explicitEnd ? (tracks.count - explicitEnd) % implicit.count : 0
                tracks.append(implicit[patternIndex])
                while lineNames.count < tracks.count + 1 { lineNames.append([]) }
            }
        }
    }

    fileprivate struct SubgridAxisContext {
        let sizes: [Double]
        let gap: Double
        /// Explicit line names inherited from the parent grid for lines `0...sizes.count`.
        let lineNames: [[String]]
        /// Implicit `<area>-start`/`<area>-end` line names inherited from the parent grid.
        let areaLineNames: [[String]]
    }

    fileprivate struct SubgridContext {
        var columns: SubgridAxisContext?
        var rows: SubgridAxisContext?
    }

    fileprivate struct SubgridTemplate {
        enum Entry {
            case names([String])
            case autoRepeat([[String]])
        }
        let entries: [Entry]

        func resolveLineNames(trackCount: Int) -> [[String]] {
            let lineCount = trackCount + 1
            var result: [[String]] = []
            result.reserveCapacity(lineCount)
            let fixedCount = entries.reduce(0) { total, entry in
                if case .names = entry { return total + 1 }
                return total
            }
            var didAutoRepeat = false
            for entry in entries {
                switch entry {
                case .names(let names):
                    result.append(names)
                case .autoRepeat(let pattern):
                    guard !pattern.isEmpty else { continue }
                    if !didAutoRepeat {
                        didAutoRepeat = true
                        let remaining = max(0, lineCount - fixedCount)
                        let repeats = remaining / pattern.count
                        for _ in 0..<repeats {
                            result.append(contentsOf: pattern)
                        }
                    } else {
                        result.append(contentsOf: pattern)
                    }
                }
            }
            while result.count < lineCount { result.append([]) }
            if result.count > lineCount { result.removeLast(result.count - lineCount) }
            return result
        }
    }

    private func parseSubgridTemplate(_ template: String) -> SubgridTemplate? {
        let tokens = gridTemplateTokens(template)
        guard let first = tokens.first, first.lowercased() == "subgrid" else { return nil }
        var entries: [SubgridTemplate.Entry] = []
        var fixedLineCount = 0
        var hasAutoRepeat = false
        for token in tokens.dropFirst() {
            if let names = gridLineNames(from: token) {
                entries.append(.names(names))
                fixedLineCount += 1
            } else if token.lowercased().hasPrefix("repeat(") && token.hasSuffix(")") {
                let pieces = splitTopLevel(String(token.dropFirst(7).dropLast()), separator: ",")
                guard pieces.count == 2 else { return nil }
                let repeatKey = pieces[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let bodyTokens = gridTemplateTokens(pieces[1])
                var pattern: [[String]] = []
                for bodyToken in bodyTokens {
                    guard let names = gridLineNames(from: bodyToken) else { return nil }
                    pattern.append(names)
                }
                guard !pattern.isEmpty else { return nil }
                if repeatKey == "auto-fill" {
                    guard !hasAutoRepeat else { return nil }
                    hasAutoRepeat = true
                    entries.append(.autoRepeat(pattern))
                } else if let count = Int(repeatKey), count > 0 {
                    let room = max(0, Self.gridExpansionRange - fixedLineCount)
                    let repetitions = min(count, room / pattern.count)
                    for _ in 0..<repetitions {
                        for names in pattern {
                            entries.append(.names(names))
                            fixedLineCount += 1
                        }
                    }
                } else {
                    return nil
                }
            } else {
                return nil
            }
        }
        return SubgridTemplate(entries: entries)
    }

    private func subgridAxisTemplate(_ box: Box, axis: GridAxis) -> SubgridTemplate? {
        guard box.isGrid, !box.skipsContents else { return nil }
        // CSS Grid 2 §2.1: out-of-flow boxes do not participate in subgrid.
        guard box.positioning != .absolute, box.positioning != .fixed else { return nil }
        let property = axis == .column ? "grid-template-columns" : "grid-template-rows"
        return parseSubgridTemplate(box[property])
    }

    private func subgridGap(
        for box: Box,
        axis: GridAxis,
        parentGap: Double,
        basis: Double
    ) -> Double {
        let vertical = axis == .row
        let property = vertical ? "row-gap" : "column-gap"
        let raw = box[property].isEmpty ? box["gap"] : box[property]
        guard !raw.isEmpty, raw != "normal" else { return parentGap }
        return box.gap(vertical: vertical, basis: basis)
    }

    private func subgridAxisEdges(of box: Box, axis: GridAxis) -> (start: Double, end: Double) {
        if axis == .column {
            let left = box.margin.left + box.border.left + box.padding.left
            let right = box.margin.right + box.border.right + box.padding.right
            return box.directionKind.isRTL ? (right, left) : (left, right)
        }
        return (
            box.margin.top + box.border.top + box.padding.top,
            box.margin.bottom + box.border.bottom + box.padding.bottom
        )
    }

    /// CSS Grid 2 §2.5.1: adjust inherited parent track sizes for the subgrid's own
    /// outer margin/border/padding on its first/last edges and half the gap difference
    /// on each side adjacent to an internal gutter.
    private func resolveSubgridTracks(
        parentSizes: [Double],
        parentGap: Double,
        subgridGap: Double,
        startMBP: Double,
        endMBP: Double
    ) -> [Double] {
        let count = parentSizes.count
        guard count > 0 else { return [] }
        let halfDelta = (subgridGap - parentGap) / 2
        return (0..<count).map { index in
            var size = parentSizes[index]
            if index == 0 { size -= startMBP }
            if index == count - 1 { size -= endMBP }
            if index > 0 { size -= halfDelta }
            if index < count - 1 { size -= halfDelta }
            return max(0, size)
        }
    }

    private static func flipAreaLineName(_ name: String) -> String {
        if name.hasSuffix("-start") {
            return String(name.dropLast(6)) + "-end"
        }
        if name.hasSuffix("-end") {
            return String(name.dropLast(4)) + "-start"
        }
        return name
    }

    private func makeSubgridAxisContext(
        range: Range<Int>,
        sizes: [Double],
        gap: Double,
        axis: GridTrackList,
        reversed: Bool = false
    ) -> SubgridAxisContext? {
        guard !range.isEmpty else { return nil }
        var sliceSizes = Array(sizes[range])
        let lineCount = sliceSizes.count + 1
        var lineNames: [[String]] = (0..<lineCount).map { offset in
            let parentIndex = range.lowerBound + offset
            return axis.lineNames.indices.contains(parentIndex) ? axis.lineNames[parentIndex] : []
        }
        var areaLineNames: [[String]] = (0..<lineCount).map { offset in
            let parentIndex = range.lowerBound + offset
            return axis.areaLineNames.indices.contains(parentIndex) ? axis.areaLineNames[parentIndex] : []
        }
        for (areaName, areaRange) in axis.lookup.areas {
            let startLocal = (areaRange.lowerBound + axis.offset) - range.lowerBound
            if (0..<lineCount).contains(startLocal) {
                areaLineNames[startLocal].append("\(areaName)-start")
            }
            let endLocal = (areaRange.upperBound + axis.offset) - range.lowerBound
            if (0..<lineCount).contains(endLocal) {
                areaLineNames[endLocal].append("\(areaName)-end")
            }
        }
        if reversed {
            sliceSizes.reverse()
            lineNames.reverse()
            areaLineNames = areaLineNames.reversed().map { $0.map(Self.flipAreaLineName) }
        }
        return SubgridAxisContext(
            sizes: sliceSizes,
            gap: gap,
            lineNames: lineNames,
            areaLineNames: areaLineNames
        )
    }

    private func subgridContext(
        for item: Box,
        parentIsRTL: Bool,
        placement: GridPlacement,
        columnSizes: [Double],
        columnGap: Double,
        columnAxis: GridTrackList,
        rowSizes: [Double],
        rowGap: Double,
        rowAxis: GridTrackList
    ) -> SubgridContext? {
        let colSubgrid =
            subgridAxisTemplate(item, axis: .column) != nil
            ? makeSubgridAxisContext(
                range: placement.columns.clamped(to: columnSizes.indices),
                sizes: columnSizes,
                gap: columnGap,
                axis: columnAxis,
                reversed: parentIsRTL != item.directionKind.isRTL
            ) : nil
        let rowSubgrid =
            subgridAxisTemplate(item, axis: .row) != nil
            ? makeSubgridAxisContext(
                range: placement.rows.clamped(to: rowSizes.indices),
                sizes: rowSizes,
                gap: rowGap,
                axis: rowAxis
            ) : nil
        if colSubgrid == nil && rowSubgrid == nil { return nil }
        return SubgridContext(columns: colSubgrid, rows: rowSubgrid)
    }

    fileprivate static func clampSubgridRange(_ range: Range<Int>, count: Int) -> Range<Int> {
        guard count > 0 else { return 0..<1 }
        if range.lowerBound >= count { return (count - 1)..<count }
        if range.upperBound <= 0 { return 0..<1 }
        let start = max(0, range.lowerBound)
        let end = min(count, max(start + 1, range.upperBound))
        return start..<end
    }

    private func collectSubgridColumnContributions(
        subgrid: Box,
        parentRange: Range<Int>,
        parentRootIndices: [Int],
        parentRowRange: Range<Int>?,
        parentGap: Double,
        parentIsRTL: Bool,
        parentColumnAxis: GridTrackList,
        parentRowAxis: GridTrackList,
        parentStartLoss: [Double]?,
        parentEndLoss: [Double]?,
        into contributions: inout [(item: Box, range: Range<Int>, startExtra: Double, endExtra: Double)],
        edgeFloors: inout [(index: Int, extra: Double)]
    ) {
        let count = parentRange.count
        guard count > 0, parentRootIndices.count == count else { return }
        prepare(subgrid, width: 0)
        let subgridIsRTL = subgrid.directionKind.isRTL
        let reversed = parentIsRTL != subgridIsRTL
        let localToRoot = reversed ? Array(parentRootIndices.reversed()) : parentRootIndices
        let ownEdges = subgridAxisEdges(of: subgrid, axis: .column)
        let ownGap = subgridGap(for: subgrid, axis: .column, parentGap: parentGap, basis: 0)
        let halfDelta = (ownGap - parentGap) / 2
        let startLoss: [Double] = (0..<count).map { index in
            let inherited =
                reversed
                ? (parentEndLoss?[count - 1 - index] ?? 0)
                : (parentStartLoss?[index] ?? 0)
            return inherited + (index == 0 ? ownEdges.start : halfDelta)
        }
        let endLoss: [Double] = (0..<count).map { index in
            let inherited =
                reversed
                ? (parentStartLoss?[count - 1 - index] ?? 0)
                : (parentEndLoss?[index] ?? 0)
            return inherited + (index == count - 1 ? ownEdges.end : halfDelta)
        }
        for index in 0..<count {
            let floor = max(0, startLoss[index] + endLoss[index])
            if floor > 0 { edgeFloors.append((localToRoot[index], floor)) }
        }
        let colContext = makeSubgridAxisContext(
            range: parentRange,
            sizes: [Double](repeating: 0, count: parentColumnAxis.tracks.count),
            gap: parentGap,
            axis: parentColumnAxis,
            reversed: reversed
        )
        let rowContext = parentRowRange.flatMap {
            makeSubgridAxisContext(
                range: $0,
                sizes: [Double](repeating: 0, count: parentRowAxis.tracks.count),
                gap: 0,
                axis: parentRowAxis
            )
        }
        let placed = placeGrid(
            subgrid,
            width: nil,
            height: nil,
            subgrid: SubgridContext(columns: colContext, rows: rowContext)
        )
        for (child, localPlacement) in zip(placed.items, placed.placements) {
            let localRange = Self.clampSubgridRange(localPlacement.columns, count: count)
            let childRootIndices = Array(localToRoot[localRange])
            let mappedLow = min(childRootIndices[0], childRootIndices[childRootIndices.count - 1])
            let mappedHigh = max(childRootIndices[0], childRootIndices[childRootIndices.count - 1]) + 1
            let mappedRange = mappedLow..<mappedHigh
            let childStartLoss = Array(startLoss[localRange])
            let childEndLoss = Array(endLoss[localRange])
            if subgridAxisTemplate(child, axis: .column) != nil {
                let childRowRange: Range<Int>? =
                    subgridAxisTemplate(child, axis: .row) != nil
                    ? localPlacement.rows.clamped(to: placed.rows.tracks.indices) : nil
                collectSubgridColumnContributions(
                    subgrid: child,
                    parentRange: localRange,
                    parentRootIndices: childRootIndices,
                    parentRowRange: childRowRange,
                    parentGap: ownGap,
                    parentIsRTL: subgridIsRTL,
                    parentColumnAxis: placed.columns,
                    parentRowAxis: placed.rows,
                    parentStartLoss: childStartLoss,
                    parentEndLoss: childEndLoss,
                    into: &contributions,
                    edgeFloors: &edgeFloors
                )
            } else {
                contributions.append(
                    (
                        item: child,
                        range: mappedRange,
                        startExtra: startLoss[localRange.lowerBound],
                        endExtra: endLoss[localRange.upperBound - 1]
                    )
                )
            }
        }
    }

    private struct SubgridRowContribution {
        let item: Box
        let container: Box
        let range: Range<Int>
        let cellWidth: Double
        let startExtra: Double
        let endExtra: Double
        let subgridColumns: SubgridAxisContext?
    }

    private func collectSubgridRowContributions(
        subgrid: Box,
        parentCellWidth: Double,
        parentColRange: Range<Int>,
        parentColSizes: [Double],
        parentColGap: Double,
        parentColAxis: GridTrackList,
        parentIsRTL: Bool,
        parentRowRange: Range<Int>,
        parentRowGap: Double,
        parentRowAxis: GridTrackList,
        parentLeftLoss: [Double]?,
        parentRightLoss: [Double]?,
        into contributions: inout [SubgridRowContribution],
        edgeFloors: inout [(index: Int, extra: Double)]
    ) {
        let rowCount = parentRowRange.count
        guard rowCount > 0 else { return }
        prepare(subgrid, width: parentCellWidth)
        let subgridIsRTL = subgrid.directionKind.isRTL
        let ownRowEdges = subgridAxisEdges(of: subgrid, axis: .row)
        let ownRowGap = subgridGap(for: subgrid, axis: .row, parentGap: parentRowGap, basis: 0)
        let halfDelta = (ownRowGap - parentRowGap) / 2
        let leftLoss: [Double] = (0..<rowCount).map { index in
            let inherited = parentLeftLoss.map { $0[index] } ?? 0
            return inherited + (index == 0 ? ownRowEdges.start : halfDelta)
        }
        let rightLoss: [Double] = (0..<rowCount).map { index in
            let inherited = parentRightLoss.map { $0[index] } ?? 0
            return inherited + (index == rowCount - 1 ? ownRowEdges.end : halfDelta)
        }
        for index in 0..<rowCount {
            let floor = max(0, leftLoss[index] + rightLoss[index])
            if floor > 0 { edgeFloors.append((parentRowRange.lowerBound + index, floor)) }
        }
        let contentWidth = max(0, parentCellWidth - subgrid.extras.width - subgrid.margin.horizontal)
        let colContext =
            subgridAxisTemplate(subgrid, axis: .column) != nil
            ? makeSubgridAxisContext(
                range: parentColRange,
                sizes: parentColSizes,
                gap: parentColGap,
                axis: parentColAxis,
                reversed: parentIsRTL != subgridIsRTL
            ) : nil
        let rowContext = makeSubgridAxisContext(
            range: parentRowRange,
            sizes: [Double](repeating: 0, count: parentRowAxis.tracks.count),
            gap: parentRowGap,
            axis: parentRowAxis
        )
        let placed = placeGrid(
            subgrid,
            width: contentWidth,
            height: nil,
            subgrid: SubgridContext(columns: colContext, rows: rowContext)
        )
        let subColSizes: [Double]
        let subColOrigin: (start: Double, gap: Double)
        if let colContext {
            let colEdges = subgridAxisEdges(of: subgrid, axis: .column)
            subColSizes = resolveSubgridTracks(
                parentSizes: colContext.sizes,
                parentGap: colContext.gap,
                subgridGap: placed.columnGap,
                startMBP: colEdges.start,
                endMBP: colEdges.end
            )
            subColOrigin = (start: 0, gap: placed.columnGap)
        } else {
            (subColSizes, subColOrigin) = resolveGridColumns(
                columns: placed.columns.tracks,
                columnAxis: placed.columns,
                columnGap: placed.columnGap,
                rowAxis: placed.rows,
                items: placed.items,
                placements: placed.placements,
                width: contentWidth,
                justifyContent: subgrid["justify-content"],
                isRTL: subgridIsRTL
            )
        }
        for (child, localPlacement) in zip(placed.items, placed.placements) {
            let localRowRange = Self.clampSubgridRange(localPlacement.rows, count: rowCount)
            let localColRange = localPlacement.columns.clamped(to: subColSizes.indices)
            let start = parentRowRange.lowerBound + localRowRange.lowerBound
            let end = parentRowRange.lowerBound + localRowRange.upperBound
            let mappedRowRange = start..<end
            let childCellWidth = trackSpan(subColSizes, range: localColRange, gap: subColOrigin.gap)
            if subgridAxisTemplate(child, axis: .row) != nil {
                collectSubgridRowContributions(
                    subgrid: child,
                    parentCellWidth: childCellWidth,
                    parentColRange: localColRange,
                    parentColSizes: subColSizes,
                    parentColGap: subColOrigin.gap,
                    parentColAxis: placed.columns,
                    parentIsRTL: subgridIsRTL,
                    parentRowRange: mappedRowRange,
                    parentRowGap: ownRowGap,
                    parentRowAxis: placed.rows,
                    parentLeftLoss: Array(leftLoss[localRowRange]),
                    parentRightLoss: Array(rightLoss[localRowRange]),
                    into: &contributions,
                    edgeFloors: &edgeFloors
                )
            } else {
                let childColSubgrid =
                    subgridAxisTemplate(child, axis: .column) != nil
                    ? makeSubgridAxisContext(
                        range: localColRange,
                        sizes: subColSizes,
                        gap: subColOrigin.gap,
                        axis: placed.columns,
                        reversed: subgridIsRTL != child.directionKind.isRTL
                    ) : nil
                contributions.append(
                    SubgridRowContribution(
                        item: child,
                        container: subgrid,
                        range: mappedRowRange,
                        cellWidth: childCellWidth,
                        startExtra: leftLoss[localRowRange.lowerBound],
                        endExtra: rightLoss[localRowRange.upperBound - 1],
                        subgridColumns: childColSubgrid
                    )
                )
            }
        }
    }

    fileprivate indirect enum GridTrack: Equatable {
        case fixed(Double)
        case percentage(Double)
        case flex(Double)
        case minmax(GridTrack, GridTrack)
        case fit(Double)
        case collapsed
        case auto
        case minContent
        case maxContent

        var flexFactor: Double? {
            switch self {
            case .flex(let factor), .minmax(_, .flex(let factor)): return factor
            default: return nil
            }
        }

        /// CSS Grid §7.2.4. A flexible length alone stands for `minmax(auto, <flex>)`.
        var minimumTrack: GridTrack {
            switch self {
            case .minmax(let minimum, _): return minimum
            case .flex: return .auto
            default: return self
            }
        }

        var maximumTrack: GridTrack {
            if case .minmax(_, let maximum) = self { return maximum }
            return self
        }

        var isIntrinsicKeyword: Bool {
            switch self {
            case .auto, .minContent, .maxContent: return true
            default: return false
            }
        }

        var hasIntrinsicMinimum: Bool {
            minimumTrack.isIntrinsicKeyword
        }

        var hasIntrinsicMaximum: Bool {
            maximumTrack.isIntrinsicKeyword
        }

        var hasAutoMaximum: Bool {
            maximumTrack == .auto
        }

        var isFixed: Bool {
            switch self {
            case .fixed, .minmax(.fixed, .fixed), .collapsed: return true
            default: return false
            }
        }

        var hasFixedMinimum: Bool {
            if case .minmax(.fixed, _) = self { return true }
            return isFixed
        }

        var usesMinimumContribution: Bool {
            guard minimumTrack != .maxContent else { return false }
            switch self {
            case .minContent, .minmax(_, .minContent), .minmax(.auto, .fixed), .minmax(.minContent, .fixed):
                return true
            default: return false
            }
        }
    }

    private func gridTemplateTokens(_ source: String) -> [String] {
        var tokens: [String] = []
        var index = source.startIndex
        while index < source.endIndex {
            let character = source[index]
            if character.isWhitespace {
                index = source.index(after: index)
            } else if character == "[" {
                guard let end = source[index...].firstIndex(of: "]") else { break }
                let after = source.index(after: end)
                tokens.append(String(source[index..<after]))
                index = after
            } else {
                let start = index
                var depth = 0
                while index < source.endIndex {
                    let current = source[index]
                    if depth == 0 && (current.isWhitespace || current == "[") { break }
                    index = source.index(after: index)
                    if current == "(" {
                        depth += 1
                    } else if current == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                }
                let token = String(source[start..<index])
                if !token.isEmpty { tokens.append(token) }
            }
        }
        return tokens
    }

    private func gridLineNames(from token: String) -> [String]? {
        guard token.hasPrefix("["), token.hasSuffix("]") else { return nil }
        return splitWhitespace(String(token.dropFirst().dropLast()))
    }

    private func parseTrackSegment(
        _ tokens: [String],
        basis: Double,
        lengths: CSSLength
    ) -> (tracks: [GridTrack], lineNames: [[String]]) {
        var tracks: [GridTrack] = []
        var lineNames: [[String]] = [[]]
        for token in tokens {
            if let names = gridLineNames(from: token) {
                lineNames[tracks.count].append(contentsOf: names)
            } else {
                tracks.append(gridTrack(token, basis: basis, lengths: lengths))
                lineNames.append([])
            }
        }
        return (tracks, lineNames)
    }

    fileprivate func gridTracks(
        _ template: String,
        basis: Double,
        available: Double?,
        limits: ClosedRange<Double>,
        gap: Double,
        lengths: CSSLength
    ) -> (tracks: [GridTrack], lineNames: [[String]], autoFit: Range<Int>?) {
        guard !template.isEmpty, template != "none" else { return ([], [[]], nil) }
        enum Entry {
            case names([String])
            case track(GridTrack)
            case autoRepeat(group: [GridTrack], lineNames: [[String]], fit: Bool)
        }
        var entries: [Entry] = []
        var fixedTracks: [GridTrack] = []
        var autoGroup: (group: [GridTrack], fit: Bool)?
        for token in gridTemplateTokens(template) {
            let lowerToken = token.lowercased()
            if let names = gridLineNames(from: token) {
                entries.append(.names(names))
            } else if lowerToken.hasPrefix("repeat(") && token.hasSuffix(")") {
                let pieces = splitTopLevel(String(token.dropFirst(7).dropLast()), separator: ",")
                guard pieces.count == 2 else { continue }
                let repeatKey = pieces[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                // Grid §7.2.3.1 does not allow repeat() inside another repeat().
                let bodyTokens = gridTemplateTokens(pieces[1])
                guard !bodyTokens.contains(where: { $0.lowercased().hasPrefix("repeat(") }) else { continue }
                let segment = parseTrackSegment(bodyTokens, basis: basis, lengths: lengths)
                guard !segment.tracks.isEmpty else { continue }
                let automatic = repeatKey == "auto-fill" || repeatKey == "auto-fit"
                if automatic, autoGroup == nil {
                    autoGroup = (segment.tracks, repeatKey == "auto-fit")
                    entries.append(
                        .autoRepeat(
                            group: segment.tracks,
                            lineNames: segment.lineNames,
                            fit: repeatKey == "auto-fit"
                        )
                    )
                } else {
                    let times = automatic ? 1 : max(0, Int(repeatKey) ?? 0)
                    let room = max(0, Self.gridExpansionRange - fixedTracks.count)
                    let repetitions = min(times, max(1, room / segment.tracks.count))
                    for _ in 0..<repetitions {
                        fixedTracks.append(contentsOf: segment.tracks)
                        for (index, track) in segment.tracks.enumerated() {
                            if !segment.lineNames[index].isEmpty {
                                entries.append(.names(segment.lineNames[index]))
                            }
                            entries.append(.track(track))
                        }
                        if let trailing = segment.lineNames.last, !trailing.isEmpty {
                            entries.append(.names(trailing))
                        }
                    }
                }
            } else {
                let track = gridTrack(token, basis: basis, lengths: lengths)
                fixedTracks.append(track)
                entries.append(.track(track))
            }
        }
        let repeatCount: Int
        if let autoGroup {
            let maxExtra =
                max(0, Self.gridExpansionRange - fixedTracks.count - autoGroup.group.count)
                / autoGroup.group.count
            repeatCount = gridAutoRepeatCount(
                autoGroup.group,
                surrounding: fixedTracks,
                available: available,
                limits: limits,
                gap: gap,
                limit: maxExtra + 1
            )
        } else {
            repeatCount = 0
        }
        var tracks: [GridTrack] = []
        var lineNames: [[String]] = [[]]
        var autoFit: Range<Int>?
        for entry in entries {
            switch entry {
            case .names(let names):
                lineNames[tracks.count].append(contentsOf: names)
            case .track(let track):
                tracks.append(track)
                lineNames.append([])
            case .autoRepeat(let group, let groupLines, let fit):
                let start = tracks.count
                for _ in 0..<repeatCount {
                    lineNames[tracks.count].append(contentsOf: groupLines[0])
                    for (index, track) in group.enumerated() {
                        tracks.append(track)
                        lineNames.append(index + 1 < groupLines.count ? groupLines[index + 1] : [])
                    }
                }
                if fit { autoFit = start..<tracks.count }
            }
        }
        return (tracks, lineNames, autoFit)
    }

    /// CSS Grid 2 §7.2.3.2. The tracks fit into the size of the container or its largest size, or else
    /// fill the smallest one.
    private func gridAutoRepeatCount(
        _ group: [GridTrack],
        surrounding: [GridTrack],
        available: Double?,
        limits: ClosedRange<Double>,
        gap: Double,
        limit: Int
    ) -> Int {
        let largest = available ?? (limits.upperBound.isFinite ? limits.upperBound : nil)
        let available = largest ?? limits.lowerBound
        guard available.isFinite, gap.isFinite, limit > 1 else { return 1 }
        var stride = gap * Double(group.count)
        for track in group {
            guard let size = gridRepeatSize(track, basis: available), size.isFinite else { return 1 }
            stride += max(1, size)
        }
        var occupied = gap * Double(surrounding.count)
        for track in surrounding {
            guard let size = gridRepeatSize(track, basis: available), size.isFinite else { return 1 }
            occupied += size
        }
        // Each stride includes a trailing gutter; the whole track list has one fewer gutter.
        let count = (available - occupied + gap) / stride
        guard count >= 1 else { return 1 }
        let whole = largest == nil ? (count - Self.gridGrowthTolerance).rounded(.up) : count.rounded(.down)
        return Int(min(Double(limit), whole))
    }

    private func gridRepeatSize(_ track: GridTrack, basis: Double) -> Double? {
        switch track {
        case .fixed, .percentage:
            return gridMinimum(track, basis: basis)
        case .minmax(let minimum, let maximum):
            let lower = gridRepeatSize(minimum, basis: basis)
            guard let upper = gridRepeatSize(maximum, basis: basis) else { return lower }
            return max(lower ?? 0, upper)
        default:
            return nil
        }
    }

    fileprivate func gridTrack(_ token: String, basis: Double, lengths: CSSLength) -> GridTrack {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "auto" { return .auto }
        if value == "min-content" { return .minContent }
        if value == "max-content" { return .maxContent }
        if value.hasSuffix("fr"), let amount = Double(value.dropLast(2)) { return .flex(max(0, amount)) }
        if value.hasPrefix("minmax(") && value.hasSuffix(")") {
            let parts = splitTopLevel(String(value.dropFirst(7).dropLast()), separator: ",")
            if parts.count == 2 {
                return .minmax(
                    gridTrack(parts[0], basis: basis, lengths: lengths),
                    gridTrack(parts[1], basis: basis, lengths: lengths)
                )
            }
        }
        if value.hasPrefix("fit-content(") && value.hasSuffix(")") {
            return .fit(gridLength(String(value.dropFirst(12).dropLast()), basis: basis, lengths: lengths))
        }
        if value.hasSuffix("%"), let percent = Double(value.dropLast()) { return .percentage(percent / 100) }
        return .fixed(gridLength(value, basis: basis, lengths: lengths))
    }

    fileprivate func gridLength(_ value: String, basis: Double, lengths: CSSLength) -> Double {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return max(0, lengths.resolve(trimmed, basis: basis) ?? 0)
    }

    fileprivate func gridMinimum(_ track: GridTrack, basis: Double) -> Double {
        switch track {
        case .fixed(let value): return value
        case .percentage(let value): return basis * value
        case .fit(let value): return value
        case .minmax(let minimum, _): return gridMinimum(minimum, basis: basis)
        default: return 0
        }
    }

    /// CSS Grid §12.5 step 4. Items that span flexible tracks grow only those tracks, all items at
    /// once and in proportion to the factors.
    fileprivate func gridGrowFlexibleTracks<Item>(
        _ sizes: inout [Double],
        tracks: [GridTrack],
        spans: [(item: Item, range: Range<Int>)],
        gap: Double,
        contribution: (Item, GridTrack) -> Double
    ) {
        guard !spans.isEmpty else { return }
        for sizing in [GridTrack.auto, .minContent, .maxContent] {
            var growth = [Double](repeating: 0, count: sizes.count)
            for (item, range) in spans {
                let recipients = range.compactMap { index -> (index: Int, factor: Double)? in
                    guard let factor = tracks[index].flexFactor, factor.isFinite else { return nil }
                    let minimum = tracks[index].minimumTrack
                    let grows =
                        switch sizing {
                        case .auto: minimum.isIntrinsicKeyword
                        case .minContent: minimum == .minContent || minimum == .maxContent
                        default: minimum == .maxContent
                        }
                    return grows ? (index, factor) : nil
                }
                guard !recipients.isEmpty else { continue }
                let extra = contribution(item, sizing) - trackSpan(sizes, range: range, gap: gap)
                guard extra > Self.gridGrowthTolerance else { continue }
                // Factors that add up to less than one leave the rest of the space to equal shares.
                let factors = recipients.reduce(0) { $0 + $1.factor }
                let equal = max(0, 1 - factors) / Double(recipients.count)
                for (index, factor) in recipients {
                    growth[index] = max(growth[index], extra * (factor / max(1, factors) + equal))
                }
            }
            for index in sizes.indices { sizes[index] += growth[index] }
        }
    }

    /// CSS Grid §12.6–8. Grows rows from their minimum contributions into the height of the
    /// container. Limits stand in for an indefinite height when flexible rows would exceed or miss
    /// them. Like in other engines, rows that are not flexible keep their growth limits and overflow
    /// the maximum height, so items that clip their content do not collapse.
    private func gridGrowRows(
        _ sizes: inout [Double],
        tracks: [GridTrack],
        limits: [Double],
        height: Double?,
        heightLimits: ClosedRange<Double>,
        gutters: Double,
        stretches: Bool,
        expandFlexible: (inout [Double]) -> Void
    ) {
        gridMaximizeTracks(&sizes, limits: limits, available: height, gutters: gutters)
        if let height {
            gridExpandFlexible(&sizes, tracks: tracks, available: height, gutters: gutters)
        } else if tracks.contains(where: { $0.flexFactor != nil }) {
            let maximized = sizes
            expandFlexible(&sizes)
            let total = sizes.reduce(gutters, +)
            let bounded = max(heightLimits.lowerBound, min(total, heightLimits.upperBound))
            if bounded != total {
                sizes = maximized
                gridExpandFlexible(&sizes, tracks: tracks, available: bounded, gutters: gutters)
            }
        }
        if stretches {
            let available = height ?? heightLimits.lowerBound
            gridStretchAutomatic(&sizes, tracks: tracks, available: available, gutters: gutters)
        }
    }

    /// CSS Grid §12.7. With indefinite free space, flexible row tracks share
    /// the largest fraction required by their base sizes and the max-content
    /// height contributions of items crossing them.
    fileprivate func gridExpandIndefiniteFlexibleRows(
        _ sizes: inout [Double],
        tracks: [GridTrack],
        ranges: [Range<Int>],
        gap: Double,
        measure: (Int) -> Double
    ) {
        var fraction = 0.0
        for index in tracks.indices {
            if let factor = tracks[index].flexFactor, factor > 0, factor.isFinite {
                fraction = max(fraction, sizes[index] / max(1, factor))
            }
        }
        for (index, rawRange) in ranges.enumerated() {
            let range = rawRange.clamped(to: tracks.indices)
            let hasPositiveFlex = range.contains {
                guard let factor = tracks[$0].flexFactor else { return false }
                return factor > 0 && factor.isFinite
            }
            guard hasPositiveFlex else { continue }
            let visibleCount = range.count { tracks[$0] != .collapsed }
            let gutters = Double(max(0, visibleCount - 1)) * gap
            let space = measure(index) - gutters
            fraction = max(fraction, gridFraction(sizes, tracks: tracks, in: range, space: space))
        }
        for index in tracks.indices {
            guard let factor = tracks[index].flexFactor, factor > 0, factor.isFinite else { continue }
            sizes[index] = max(sizes[index], fraction * factor)
        }
    }

    fileprivate func gridExpandFlexible(
        _ sizes: inout [Double],
        tracks: [GridTrack],
        available: Double,
        gutters: Double
    ) {
        let used = sizes.reduce(gutters, +)
        guard used < available else { return }
        let unit = gridFraction(sizes, tracks: tracks, in: tracks.indices, space: available - gutters)
        for index in tracks.indices {
            guard let factor = tracks[index].flexFactor, factor > 0, factor.isFinite else { continue }
            sizes[index] = max(sizes[index], unit * factor)
        }
    }

    private func gridFraction(_ sizes: [Double], tracks: [GridTrack], in range: Range<Int>, space: Double)
        -> Double
    {
        var space = space
        let flexible = range.compactMap { index -> (index: Int, factor: Double)? in
            guard let factor = tracks[index].flexFactor, factor > 0, factor.isFinite else {
                space -= sizes[index]
                return nil
            }
            return (index, factor)
        }
        guard !flexible.isEmpty else { return 0 }

        // A flexible track's base is a floor for its share, not an additional cost.
        var factors = flexible.reduce(0) { $0 + $1.factor }
        // Freeze the tracks with the largest minimum per fraction first. Each
        // freeze can only reduce the unit for the remaining tracks.
        for track in flexible.sorted(by: { sizes[$0.index] / $0.factor > sizes[$1.index] / $1.factor }) {
            let hypothetical = space / max(1, factors)
            guard hypothetical * track.factor < sizes[track.index] else { break }
            space -= sizes[track.index]
            factors -= track.factor
        }
        return max(0, space / max(1, factors))
    }

    fileprivate func gridUsesStretchContent(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty || normalized == "normal" || normalized == "stretch"
    }

    fileprivate func gridStretchAutomatic(
        _ sizes: inout [Double],
        tracks: [GridTrack],
        available: Double,
        gutters: Double
    ) {
        guard available > 0 else { return }
        let free = available - sizes.reduce(gutters, +)
        guard free > 0 else { return }
        let automatic = tracks.enumerated().compactMap { index, track in track.hasAutoMaximum ? index : nil }
        guard !automatic.isEmpty else { return }
        let increment = free / Double(automatic.count)
        for index in automatic where index < sizes.count { sizes[index] += increment }
    }

    private func gridInitialGrowthLimits(
        _ tracks: [GridTrack],
        bases: [Double],
        basis: Double
    ) -> [Double?] {
        zip(tracks, bases).map { track, base in
            guard let maximum = gridMaximum(track, basis: basis) else { return nil }
            return max(base, maximum)
        }
    }

    private func gridResolveLimits(_ limits: [Double?], bases: [Double]) -> [Double] {
        zip(bases, limits).map { base, limit in
            max(base, limit ?? base)
        }
    }

    /// The outer width that an item asks of its columns. Percentages of the item refer to those columns,
    /// which have no size yet. CSS Sizing 3 §5.2.1 resolves such a minimum, padding or margin against
    /// zero and ignores such a width or maximum.
    private func gridColumnContribution(
        of item: Box,
        for sizing: GridTrack,
        fixedMax: Double? = nil,
        hasContentMinimum: Bool = true
    ) -> Double {
        prepare(item, width: 0)
        let floor = item.dimension("min-width", 0)
        func outer(_ base: Double) -> Double { max(0, max(base, floor ?? 0) + item.margin.horizontal) }
        switch sizing {
        case .minContent:
            return outer(minimumIntrinsicWidth(of: item, width: 0))
        case .maxContent:
            return outer(intrinsic(item, width: 0, percentagesAreAuto: true, maxContent: true))
        case .auto:
            if item.dimension("width", 0, percentagesAreAuto: true) != nil {
                return outer(minimumIntrinsicWidth(of: item, width: 0))
            }
            if let floor { return outer(floor) }
            // CSS Grid §6.6. The automatic minimum is zero in a scroll container and across a
            // flexible track.
            if item.isMinimumScrollContainer || !hasContentMinimum { return outer(item.extras.width) }
            return min(fixedMax ?? .infinity, outer(minimumIntrinsicWidth(of: item, width: 0)))
        default:
            return 0
        }
    }

    private func gridRowMinimumContribution(
        of item: Box,
        measured: @autoclosure () -> Double,
        height: Double?,
        fixedMax: Double? = nil,
        hasContentMinimum: Bool = true
    ) -> Double {
        if item.dimension("height", height ?? 0, percentagesAreAuto: true) != nil {
            return measured()
        }
        let minHeight = item["min-height"].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !minHeight.isEmpty && minHeight != "auto",
            let explicitMin = item.dimension("min-height", height ?? 0, percentagesAreAuto: true)
        {
            return max(0, explicitMin + item.margin.vertical)
        }
        if item.isMinimumScrollContainer || !hasContentMinimum {
            return max(0, item.extras.height + item.margin.vertical)
        }
        if let fixedMax {
            return min(fixedMax, measured())
        }
        return measured()
    }

    private func gridDistributeToBases(
        _ sizes: inout [Double],
        limits: [Double?],
        recipients: [Int],
        extra: Double,
        allowBeyondLimit: Bool
    ) {
        var remainingSpace = extra
        guard remainingSpace > Self.gridGrowthTolerance, !recipients.isEmpty else { return }
        var active = recipients
        while remainingSpace > Self.gridGrowthTolerance, !active.isEmpty {
            let share = remainingSpace / Double(active.count)
            var consumed = 0.0
            var next: [Int] = []
            for index in active {
                if let limit = limits[index] {
                    let room = max(0, limit - sizes[index])
                    let growth = min(share, room)
                    sizes[index] += growth
                    consumed += growth
                    if sizes[index] + Self.gridGrowthTolerance < limit { next.append(index) }
                } else {
                    sizes[index] += share
                    consumed += share
                    next.append(index)
                }
            }
            guard consumed > Self.gridGrowthTolerance else { break }
            remainingSpace -= consumed
            active = next
        }
        if allowBeyondLimit, remainingSpace > Self.gridGrowthTolerance {
            let share = remainingSpace / Double(recipients.count)
            for index in recipients { sizes[index] += share }
        }
    }

    private func gridDistributeToLimits(
        _ limits: inout [Double?],
        bases: [Double],
        range: Range<Int>,
        gap: Double,
        recipients: [Int],
        contribution: Double
    ) {
        guard !recipients.isEmpty else { return }
        let current =
            range.reduce(0.0) { $0 + (limits[$1] ?? bases[$1]) } + Double(max(0, range.count - 1)) * gap
        let extra = contribution - current
        guard extra > Self.gridGrowthTolerance else { return }
        let share = extra / Double(recipients.count)
        for index in recipients {
            limits[index] = (limits[index] ?? bases[index]) + share
        }
    }

    fileprivate func gridMaximizeTracks(
        _ sizes: inout [Double],
        limits: [Double],
        available: Double?,
        gutters: Double
    ) {
        guard let available else {
            for index in sizes.indices where index < limits.count {
                sizes[index] = max(sizes[index], limits[index])
            }
            return
        }
        guard available > 0 else { return }
        var free = max(0, available - sizes.reduce(gutters, +))
        var candidates = sizes.indices.compactMap { index -> (Int, Double)? in
            guard index < limits.count, limits[index] > sizes[index] else { return nil }
            return (index, limits[index])
        }
        while free > Self.gridGrowthTolerance, !candidates.isEmpty {
            let share = free / Double(candidates.count)
            var consumed = 0.0
            var remaining: [(Int, Double)] = []
            for (index, limit) in candidates {
                let growth = min(share, max(0, limit - sizes[index]))
                sizes[index] += growth
                consumed += growth
                if sizes[index] + Self.gridGrowthTolerance < limit { remaining.append((index, limit)) }
            }
            guard consumed > 0 else { break }
            free -= consumed
            candidates = remaining
        }
    }

    fileprivate func gridMaximum(_ track: GridTrack, basis: Double) -> Double? {
        switch track {
        case .fixed(let value), .fit(let value): return value
        case .percentage(let value): return basis * value
        case .collapsed: return 0
        case .minmax(_, let maximum): return gridMaximum(maximum, basis: basis)
        default: return nil
        }
    }

    fileprivate func gridAxis(
        _ axis: GridAxis,
        in container: Box,
        items: [Box],
        areas: [String: GridPlacement],
        basis: Double,
        available: Double?,
        limits: ClosedRange<Double>,
        gap: Double,
        minimum: Int,
        subgrid: SubgridAxisContext? = nil
    ) -> GridTrackList {
        let name = axis == .column ? "column" : "row"
        let templateString = container["grid-template-\(name)s"]
        let axisAreas = areas.mapValues { axis == .column ? $0.columns : $0.rows }
        if let subgrid {
            let trackCount = subgrid.sizes.count
            let tracks = [GridTrack](repeating: .auto, count: trackCount)
            let localNames =
                parseSubgridTemplate(templateString)?.resolveLineNames(trackCount: trackCount)
                ?? Array(repeating: [], count: trackCount + 1)
            let lineNames: [[String]] = (0...trackCount).map { index in
                let parent = subgrid.lineNames.indices.contains(index) ? subgrid.lineNames[index] : []
                let local = localNames.indices.contains(index) ? localNames[index] : []
                return parent + local
            }
            let lookup = GridLineLookup(
                lineNames: lineNames,
                areas: axisAreas,
                explicitTrackCount: trackCount,
                inheritedAreaLineNames: subgrid.areaLineNames
            )
            let placements = items.map { item in
                let (start, end) = lookup.placementSides(for: item, axis: axis)
                if start.isEmpty && end.isEmpty { return GridAxisPlacement(start: nil, end: nil, span: 1) }
                var resolvedStart = lookup.line(start, axis: axis, end: false)
                var resolvedEnd = lookup.line(end, axis: axis, end: true)
                var span = 1
                if let startSpan = Engine.gridSpanSpec(start) {
                    if let anchor = resolvedEnd, let spanName = startSpan.name {
                        resolvedStart = lookup.resolveNamedSpan(
                            spanName,
                            count: startSpan.count,
                            from: anchor,
                            forward: false
                        )
                        span = max(1, anchor - (resolvedStart ?? (anchor - startSpan.count)))
                    } else {
                        span = startSpan.count
                    }
                } else if let endSpan = Engine.gridSpanSpec(end) {
                    if let anchor = resolvedStart, let spanName = endSpan.name {
                        resolvedEnd = lookup.resolveNamedSpan(
                            spanName,
                            count: endSpan.count,
                            from: anchor,
                            forward: true
                        )
                        span = max(1, (resolvedEnd ?? (anchor + endSpan.count)) - anchor)
                    } else {
                        span = endSpan.count
                    }
                }
                return GridAxisPlacement(
                    start: resolvedStart,
                    end: resolvedEnd,
                    span: max(1, min(span, trackCount))
                )
            }
            return GridTrackList(
                tracks: tracks,
                lineNames: lineNames,
                implicit: [.auto],
                explicitEnd: trackCount,
                autoFit: nil,
                offset: 0,
                placements: placements,
                hasDeclaredOrGeneratedTracks: trackCount > 0,
                lookup: lookup,
                isSubgrid: true,
                areaLineNames: subgrid.areaLineNames
            )
        }
        let auto = container["grid-auto-\(name)s"]
        let lengths = container.lengths
        let autoTokens = gridTemplateTokens(auto)
        let implicit: [GridTrack] =
            autoTokens.isEmpty ? [.auto] : autoTokens.map { gridTrack($0, basis: basis, lengths: lengths) }
        // CSS Grid 2 §2.1: when not subgridded (e.g. non-grid parent or out-of-flow),
        // `subgrid` computes/behaves as `none`.
        let effectiveTemplate = parseSubgridTemplate(templateString) != nil ? "none" : templateString
        let template = gridTracks(
            effectiveTemplate,
            basis: basis,
            available: available,
            limits: limits,
            gap: gap,
            lengths: lengths
        )
        var tracks = template.tracks
        var lineNames = template.lineNames
        let hasDeclaredOrGeneratedTracks = !template.tracks.isEmpty || !items.isEmpty || minimum > 0
        let initialCount = tracks.count
        while tracks.count < minimum {
            tracks.append(implicit[(tracks.count - initialCount) % implicit.count])
            while lineNames.count < tracks.count + 1 { lineNames.append([]) }
        }
        let explicitTrackCount = tracks.count

        // CSS Grid 2 §8.3. Build line-name lookup from explicit line names and implicit area edges.
        // Resolve all lines against the explicit grid before growing it in either direction.
        // The cascade expands the placement shorthands; styles assigned
        // directly may still carry them, so they serve as fallbacks.
        let lookup = GridLineLookup(
            lineNames: lineNames,
            areas: axisAreas,
            explicitTrackCount: explicitTrackCount
        )
        let placements = items.map { item in
            let (start, end) = lookup.placementSides(for: item, axis: axis)
            if start.isEmpty && end.isEmpty { return GridAxisPlacement(start: nil, end: nil, span: 1) }
            var resolvedStart = lookup.line(start, axis: axis, end: false)
            var resolvedEnd = lookup.line(end, axis: axis, end: true)
            var span = 1
            if let startSpan = Engine.gridSpanSpec(start) {
                if let anchor = resolvedEnd, let spanName = startSpan.name {
                    resolvedStart = lookup.resolveNamedSpan(
                        spanName,
                        count: startSpan.count,
                        from: anchor,
                        forward: false
                    )
                    span = max(1, anchor - (resolvedStart ?? (anchor - startSpan.count)))
                } else {
                    span = startSpan.count
                }
            } else if let endSpan = Engine.gridSpanSpec(end) {
                if let anchor = resolvedStart, let spanName = endSpan.name {
                    resolvedEnd = lookup.resolveNamedSpan(
                        spanName,
                        count: endSpan.count,
                        from: anchor,
                        forward: true
                    )
                    span = max(1, (resolvedEnd ?? (anchor + endSpan.count)) - anchor)
                } else {
                    span = endSpan.count
                }
            }
            return GridAxisPlacement(start: resolvedStart, end: resolvedEnd, span: span)
        }
        let first = placements.compactMap { $0.range?.lowerBound }.min() ?? 0
        let offset = max(0, -first)
        if offset > 0 {
            // CSS Grid 2 §7.6: implicit tracks before the explicit grid cycle backward from the last item.
            let prefix = (0..<offset).map { index in
                let distance = offset - index
                let remainder = distance % implicit.count
                return implicit[remainder == 0 ? 0 : implicit.count - remainder]
            }
            tracks.insert(contentsOf: prefix, at: 0)
            lineNames.insert(contentsOf: repeatElement([], count: offset), at: 0)
        }
        let explicitEnd = tracks.count
        if tracks.isEmpty {
            tracks.append(implicit[0])
            while lineNames.count < 2 { lineNames.append([]) }
        }
        return GridTrackList(
            tracks: tracks,
            lineNames: lineNames,
            implicit: implicit,
            explicitEnd: explicitEnd,
            autoFit: template.autoFit.map { ($0.lowerBound + offset)..<($0.upperBound + offset) },
            offset: offset,
            placements: placements,
            hasDeclaredOrGeneratedTracks: hasDeclaredOrGeneratedTracks,
            lookup: lookup,
            isSubgrid: false,
            areaLineNames: []
        )
    }

    fileprivate func gridPlacements(
        _ items: [Box],
        columns: inout GridTrackList,
        rows: inout GridTrackList,
        flow: String
    ) -> [GridPlacement] {
        let dense = flow.contains("dense")
        // The column algorithm is the row algorithm with the axes exchanged.
        if flow.contains("column") {
            return placeGridRows(items, columns: &rows, rows: &columns, dense: dense).map(\.transposed)
        }
        return placeGridRows(items, columns: &columns, rows: &rows, dense: dense)
    }

    private func placeGridRows(
        _ items: [Box],
        columns: inout GridTrackList,
        rows: inout GridTrackList,
        dense: Bool
    ) -> [GridPlacement] {
        // Single-cell auto placements leave no holes. Dense and sparse flow
        // therefore have the same cursor, even when adding implicit rows.
        if columns.placements.allSatisfy({ $0.range == nil && $0.span == 1 }),
            rows.placements.allSatisfy({ $0.range == nil && $0.span == 1 })
        {
            let count = columns.tracks.count
            if let last = items.indices.last { rows.extend(to: last / count + 1) }
            return items.indices.map { index in
                let (rawRow, column) = index.quotientAndRemainder(dividingBy: count)
                let row = rows.isSubgrid ? min(rawRow, max(0, rows.tracks.count - 1)) : rawRow
                return GridPlacement(columns: column..<(column + 1), rows: row..<(row + 1))
            }
        }
        var used: GridOccupancy = [:]
        let candidates = items.indices.map { index in
            let column = columns.placements[index]
            let row = rows.placements[index]
            return (
                columns: columns.shifted(column.range),
                rows: rows.shifted(row.range),
                columnSpan: column.span,
                rowSpan: row.span
            )
        }
        var result = [GridPlacement?](repeating: nil, count: items.count)

        func occupy(_ rawPlacement: GridPlacement, at index: Int) {
            var placement = rawPlacement
            if columns.isSubgrid {
                placement.columns = Engine.clampSubgridRange(placement.columns, count: columns.tracks.count)
            }
            if rows.isSubgrid {
                placement.rows = Engine.clampSubgridRange(placement.rows, count: rows.tracks.count)
            }
            columns.extend(to: placement.columns.upperBound)
            rows.extend(to: placement.rows.upperBound)
            gridOccupy(placement, used: &used)
            result[index] = placement
        }

        // Fully definite items are positioned before the auto-placement cursor
        // starts. Their cells must therefore be unavailable regardless of their
        // order among automatic items.
        for index in candidates.indices {
            let candidate = candidates[index]
            if let rowRange = candidate.rows, let columnRange = candidate.columns {
                occupy(GridPlacement(columns: columnRange, rows: rowRange), at: index)
            }
        }

        // Place row-locked items before starting the general cursor. In
        // sparse mode each row remembers the last column filled in this phase.
        var nextColumnByRow: [Int: Int] = [:]
        for index in candidates.indices {
            let item = candidates[index]
            guard result[index] == nil, let lockedRows = item.rows else { continue }
            let start = gridFind(
                used: used,
                rows: lockedRows,
                columnSpan: item.columnSpan,
                startColumn: dense ? 0 : lockedRows.compactMap { nextColumnByRow[$0] }.max() ?? 0,
                maxColumns: columns.isSubgrid ? columns.tracks.count : nil
            )
            let placement = GridPlacement(columns: start..<(start + item.columnSpan), rows: lockedRows)
            occupy(placement, at: index)
            if !dense {
                for row in lockedRows { nextColumnByRow[row] = placement.columns.upperBound }
            }
        }

        // The implicit grid must accommodate every definite column and the
        // largest automatic span, even if that item is last in source order.
        for item in candidates {
            columns.extend(to: item.columns?.upperBound ?? item.columnSpan)
        }

        var cursor = (row: 0, column: 0)
        return candidates.indices.map { index in
            if let placed = result[index] { return placed }
            if dense { cursor = (0, 0) }
            let item = candidates[index]
            let placement: GridPlacement
            if let lockedColumns = item.columns {
                if lockedColumns.lowerBound < cursor.column { cursor.row += 1 }
                let row = gridFindRow(
                    used: used,
                    columns: lockedColumns,
                    rowSpan: item.rowSpan,
                    startRow: cursor.row,
                    maxRows: rows.isSubgrid ? rows.tracks.count : nil
                )
                placement = GridPlacement(columns: lockedColumns, rows: row..<(row + item.rowSpan))
                cursor = (row, lockedColumns.lowerBound)
            } else {
                placement = gridAutoRowPlacement(
                    used: used,
                    columnCount: columns.tracks.count,
                    columnSpan: item.columnSpan,
                    rowSpan: item.rowSpan,
                    startRow: cursor.row,
                    startColumn: cursor.column,
                    maxRows: rows.isSubgrid ? rows.tracks.count : nil
                )
                cursor = (placement.rows.lowerBound, placement.columns.upperBound)
            }
            occupy(placement, at: index)
            return result[index]!
        }
    }

    fileprivate static func gridLinePosition(_ value: String, explicitTrackCount: Int) -> Int? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = Int(value), line != 0 else { return nil }
        // Grid author-facing lines are one-based. A negative line counts back
        // from the final line of the explicit grid, before implicit tracks are
        // added by any placed item.
        if line > 0 { return min(max(explicitTrackCount, Self.gridExpansionRange), line - 1) }
        return max(-Self.gridExpansionRange, explicitTrackCount + line + 1)
    }

    fileprivate static func gridSpanSpec(_ value: String) -> (count: Int, name: String?)? {
        let pieces = splitWhitespace(value)
        guard pieces.first?.lowercased() == "span" else { return nil }
        let rest = Array(pieces.dropFirst())
        guard !rest.isEmpty, rest.count <= 2 else { return nil }
        if rest.count == 1 {
            if let count = Int(rest[0]), count > 0 {
                return (min(Self.gridExpansionRange, count), nil)
            }
            return (1, rest[0])
        }
        if let count = Int(rest[0]), count > 0 {
            return (min(Self.gridExpansionRange, count), rest[1])
        }
        if let count = Int(rest[1]), count > 0 {
            return (min(Self.gridExpansionRange, count), rest[0])
        }
        return nil
    }

    private func gridFind(
        used: GridOccupancy,
        rows: Range<Int>,
        columnSpan: Int,
        startColumn: Int,
        maxColumns: Int? = nil
    ) -> Int {
        var column = startColumn
        while gridIntersects(used, GridPlacement(columns: column..<(column + columnSpan), rows: rows)) {
            if let maxColumns, column + columnSpan >= maxColumns {
                return max(0, maxColumns - columnSpan)
            }
            column += 1
        }
        if let maxColumns, column + columnSpan > maxColumns {
            return max(0, maxColumns - columnSpan)
        }
        return column
    }

    private func gridAutoRowPlacement(
        used: GridOccupancy,
        columnCount: Int,
        columnSpan: Int,
        rowSpan: Int,
        startRow: Int,
        startColumn: Int,
        maxRows: Int? = nil
    ) -> GridPlacement {
        var row = maxRows.map { min(startRow, max(0, $0 - rowSpan)) } ?? startRow
        var column = startColumn

        while true {
            while column + columnSpan <= columnCount {
                let placement = GridPlacement(
                    columns: column..<(column + columnSpan),
                    rows: row..<(row + rowSpan)
                )
                if !gridIntersects(used, placement) { return placement }
                column += 1
            }
            if let maxRows, row + rowSpan >= maxRows {
                let clampedRow = max(0, maxRows - rowSpan)
                return GridPlacement(
                    columns: 0..<min(columnSpan, columnCount),
                    rows: clampedRow..<(clampedRow + rowSpan)
                )
            }
            row += 1
            column = 0
        }
    }

    private func gridFindRow(
        used: GridOccupancy,
        columns: Range<Int>,
        rowSpan: Int,
        startRow: Int,
        maxRows: Int? = nil
    ) -> Int {
        var row = maxRows.map { min(startRow, max(0, $0 - rowSpan)) } ?? startRow
        while gridIntersects(used, GridPlacement(columns: columns, rows: row..<(row + rowSpan))) {
            if let maxRows, row + rowSpan >= maxRows {
                return max(0, maxRows - rowSpan)
            }
            row += 1
        }
        if let maxRows, row + rowSpan > maxRows {
            return max(0, maxRows - rowSpan)
        }
        return row
    }

    // Store occupied column intervals rather than materializing every cell of a span.
    private func gridIntersects(_ used: GridOccupancy, _ placement: GridPlacement) -> Bool {
        placement.rows.contains { used[$0]?.intersects(integersIn: placement.columns) == true }
    }

    private func gridOccupy(_ placement: GridPlacement, used: inout GridOccupancy) {
        for row in placement.rows {
            used[row, default: IndexSet()].insert(integersIn: placement.columns)
        }
    }

    private func gridStarts(
        _ sizes: [Double],
        tracks: [GridTrack],
        gap: Double,
        isRTL: Bool = false
    ) -> [Double] {
        var end = 0.0
        var gutter = 0.0
        let starts = zip(sizes, tracks).map { size, track in
            guard track != .collapsed else { return end }
            let start = end + gutter
            end = start + size
            gutter = gap
            return start
        }
        guard isRTL else { return starts }
        return zip(starts, sizes).map { end - $0 - $1 }
    }

    private func rawGridSelf(_ item: Box, axis: GridAxis, container: Box) -> String {
        let own = item[axis == .column ? "justify-self" : "align-self"]
        if !own.isEmpty, own != "auto" { return own }
        guard axis == .column else { return container["align-items"] }
        let value = container["justify-items"]
        guard value.contains("legacy") else { return value }
        // Box Alignment §6.1. `legacy` only changes what descendants inherit.
        return splitWhitespace(value).first { $0 != "legacy" } ?? "normal"
    }

    /// CSS Grid §6.2. `normal` fills the area with a box that has a ratio, but does not stretch it. The
    /// box still keeps to the limits that the ratio transfers from its height. Returns the border-box
    /// width when those limits change it.
    private func gridFilledWidth(
        of item: Box,
        in width: Double,
        height: Double?,
        container: Box
    ) -> Double? {
        let alignment = rawGridSelf(item, axis: .column, container: container)
        guard alignment.isEmpty || alignment == "normal", !item.isReplaced, let ratio = item.preferredRatio,
            item.isAutomatic("width"), gridSelf(item, axis: .column, container: container) == "stretch"
        else { return nil }
        prepare(item, width: width)
        let available = max(0, width - item.margin.horizontal)
        let filled = item.clampWidth(available, through: ratio, in: width, height: height)
        return filled == item.clampWidth(available, in: width) ? nil : filled
    }

    fileprivate func gridSelf(_ item: Box, axis: GridAxis, container: Box) -> String {
        let resolved = rawGridSelf(item, axis: axis, container: container)
        guard resolved.isEmpty || resolved == "normal" else { return resolved }
        guard item.preferredRatio != nil else { return "stretch" }
        // CSS Box Alignment 3 §6.1 / CSS Grid 2 §11.1: `normal` behaves as
        // `start` for replaced items. For non-replaced items with a preferred
        // aspect ratio, it stretches on an axis unless the cross axis already
        // determines the size, preserving the ratio without collapsing empty
        // aspect-ratio boxes to zero.
        if item.isReplaced { return "start" }
        switch axis {
        case .column:
            let hasHeight = !item["height"].isEmpty && item["height"] != "auto"
            let blockStretch = rawGridSelf(item, axis: .row, container: container) == "stretch"
            return hasHeight || blockStretch ? "start" : "stretch"
        case .row:
            let hasWidth = !item["width"].isEmpty && item["width"] != "auto"
            let inlineRaw = rawGridSelf(item, axis: .column, container: container)
            let inlineStretches = inlineRaw.isEmpty || inlineRaw == "normal" || inlineRaw == "stretch"
            return hasWidth || inlineStretches ? "start" : "stretch"
        }
    }

    fileprivate func gridAlignOffset(
        _ value: String,
        available: Double,
        used: Double,
        isRTL: Bool = false,
        selfRTL: Bool? = nil
    ) -> Double {
        let alignment = BoxAlignment(value)
        let free = available - used
        if alignment.isSafe, free < 0 { return isRTL ? free : 0 }
        switch alignment.kind {
        case .center:
            return free / 2
        case .right, .bottom:
            return free
        case .left, .top:
            return 0
        case .start, .flexStart, .baseline, .firstBaseline:
            return isRTL ? free : 0
        case .end, .flexEnd, .lastBaseline:
            return isRTL ? 0 : free
        case .selfStart:
            return (selfRTL ?? isRTL) ? free : 0
        case .selfEnd:
            return (selfRTL ?? isRTL) ? 0 : free
        default:
            return isRTL ? free : 0
        }
    }

    /// CSS Grid §9.2. The static position aligns the margin box as the only item in the content
    /// box. Returns the distance from the start corner.
    func staticGridOffset(of child: Box, in box: Box, size: CGSize) -> CGPoint {
        func offset(_ axis: GridAxis, free: Double) -> Double {
            // An overflow position such as `safe` can precede the value.
            let alignment = splitWhitespace(gridSelf(child, axis: axis, container: box).lowercased()).last
            if axis == .column, box.directionKind.isRTL {
                switch alignment {
                case "left": return -free
                case "right": return 0
                default: return -gridAlignOffset(alignment ?? "", available: free, used: 0)
                }
            }
            return gridAlignOffset(alignment ?? "", available: free, used: 0)
        }
        return CGPoint(
            x: offset(.column, free: size.width - child.frame.width - child.margin.horizontal),
            y: offset(.row, free: size.height - child.frame.height - child.margin.vertical)
        )
    }

    fileprivate func gridAreas(_ template: String) -> [String: GridPlacement] {
        var cells: [String: [GridCell]] = [:]
        for (row, text) in cssStrings(in: template).enumerated() {
            for (column, name) in text.split(whereSeparator: \.isWhitespace)
                .enumerated() where name != "."
            {
                cells[String(name), default: []].append(GridCell(row: row, column: column))
            }
        }
        var result: [String: GridPlacement] = [:]
        for (name, coordinates) in cells {
            guard let lowerRow = coordinates.map(\.row).min(),
                let upperRow = coordinates.map(\.row).max(),
                let lowerColumn = coordinates.map(\.column).min(),
                let upperColumn = coordinates.map(\.column).max()
            else { continue }
            result[name] = GridPlacement(
                columns: lowerColumn..<(upperColumn + 1),
                rows: lowerRow..<(upperRow + 1)
            )
        }
        return result
    }
}
