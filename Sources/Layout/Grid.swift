import CoreGraphics
import Foundation

// CSS Grid, implemented as the layout phase described by CSS Grid 2 §12.
// The implementation deliberately keeps the parser beside the layout code: track
// lists are computed CSS values, so this is the last place where their syntax is
// needed. It accepts the subset emitted by the cascade plus useful author forms
// such as `repeat()`, `minmax()`, `fit-content()`, percentages and `fr` units.

extension Engine {
    func grid(_ box: Box, width: Double, height: Double?) -> Double {
        let columnGap = gridGap(box, axis: .column, basis: width)
        let rowGap = gridGap(box, axis: .row, basis: height ?? width)
        let items = Array(box.flow.lazy.filter { $0.display != "contents" }.prefix(Self.gridTrackLimit))
        let areas = gridAreas(box["grid-template-areas"])
        var columnAxis = gridAxis(
            .column,
            in: box,
            items: items,
            basis: width,
            minimum: areas.values.map { $0.columns.upperBound }.max() ?? 0
        )
        var rowAxis = gridAxis(
            .row,
            in: box,
            items: items,
            basis: height ?? width,
            minimum: areas.values.map { $0.rows.upperBound }.max() ?? 0
        )
        let placements = gridPlacements(
            items,
            columns: &columnAxis,
            rows: &rowAxis,
            areas: areas,
            flow: box["grid-auto-flow"]
        )
        let columns = columnAxis.tracks
        let rows = rowAxis.tracks

        // Resolve fixed bases before querying intrinsic widths. An intrinsic pass
        // gives automatic tracks their min-content-ish base. The full spec has a
        // multi-phase spanning distribution algorithm. Equal distribution across
        // eligible tracks is a stable approximation until intrinsic contribution
        // categories are represented separately in Box.
        var columnSizes = gridBaseSizes(columns, basis: width, gap: columnGap)
        var rowSizes = gridBaseSizes(rows, basis: height ?? 0, gap: rowGap)
        for (index, item) in items.enumerated() {
            let placement = placements[index]
            let span = placement.columns.count
            guard span == 1, placement.columns.lowerBound < columnSizes.count else { continue }
            let track = placement.columns.lowerBound
            if columns[track].isIntrinsic {
                let preferred = intrinsic(item, width: width)
                columnSizes[track] = max(columnSizes[track], preferred + item.margin.horizontal)
            }
        }
        // A finite max track such as `minmax(15rem, 20rem)` grows through its
        // growth limit before free space is handed to flexible `fr` tracks.
        gridMaximizeFinite(&columnSizes, tracks: columns, available: width, gap: columnGap)
        gridMaximizeFinite(&rowSizes, tracks: rows, available: height ?? 0, gap: rowGap)
        gridExpandFlexible(&columnSizes, tracks: columns, available: width, gap: columnGap)
        if gridUsesStretchContent(box["justify-content"]) {
            gridStretchAutomatic(&columnSizes, tracks: columns, available: width, gap: columnGap)
        }

        // Lay out at the final column widths before resolving auto rows. This is
        // vital for text where the height depends on line breaking.
        for (index, item) in items.enumerated() {
            let placement = placements[index]
            let cellWidth = trackSpan(columnSizes, range: placement.columns, gap: columnGap)
            let stretch = gridSelf(item, axis: .column, container: box) == "stretch"
            let forced = stretch ? max(0, cellWidth - item.margin.horizontal) : nil
            layout(item, width: max(0, cellWidth - item.margin.horizontal), forcedWidth: forced)
            if placement.rows.count == 1, placement.rows.lowerBound < rowSizes.count,
                rows[placement.rows.lowerBound].isIntrinsic
            {
                let row = placement.rows.lowerBound
                rowSizes[row] = max(rowSizes[row], Double(item.frame.height) + item.margin.vertical)
            }
        }
        gridExpandFlexible(&rowSizes, tracks: rows, available: height ?? 0, gap: rowGap)
        if let height, gridUsesStretchContent(box["align-content"]) {
            gridStretchAutomatic(&rowSizes, tracks: rows, available: height, gap: rowGap)
        }

        let contentWidth = trackTotal(columnSizes, gap: columnGap)
        let contentHeight = trackTotal(rowSizes, gap: rowGap)
        let columnOrigin = Self.distributeContent(
            box["justify-content"],
            free: max(0, width - contentWidth),
            count: columnSizes.count,
            baseGap: columnGap
        )
        let rowOrigin = Self.distributeContent(
            box["align-content"],
            free: max(0, (height ?? contentHeight) - contentHeight),
            count: rowSizes.count,
            baseGap: rowGap
        )

        for (index, item) in items.enumerated() {
            let placement = placements[index]
            let x =
                columnOrigin.start
                + gridBefore(placement.columns.lowerBound, sizes: columnSizes, gap: columnOrigin.gap)
            let y =
                rowOrigin.start + gridBefore(placement.rows.lowerBound, sizes: rowSizes, gap: rowOrigin.gap)
            let cellWidth = trackSpan(columnSizes, range: placement.columns, gap: columnOrigin.gap)
            let cellHeight = trackSpan(rowSizes, range: placement.rows, gap: rowOrigin.gap)
            let horizontal = gridSelf(item, axis: .column, container: box)
            let vertical = gridSelf(item, axis: .row, container: box)
            let stretchWidth = horizontal == "stretch" ? max(0, cellWidth - item.margin.horizontal) : nil
            let stretchHeight = vertical == "stretch" ? max(0, cellHeight - item.margin.vertical) : nil
            if stretchHeight != nil
                || (stretchWidth != nil
                    && abs(Double(item.frame.width) - (stretchWidth ?? 0)) > Self.gridRelayoutTolerance)
            {
                layout(
                    item,
                    width: max(0, cellWidth - item.margin.horizontal),
                    height: max(0, cellHeight - item.margin.vertical),
                    forcedWidth: stretchWidth,
                    forcedHeight: stretchHeight
                )
            }
            item.frame.origin.x = CGFloat(
                x
                    + gridAlignOffset(
                        horizontal,
                        available: cellWidth - item.margin.horizontal,
                        used: Double(item.frame.width)
                    ) + item.margin.left
            )
            item.frame.origin.y = CGFloat(
                y
                    + gridAlignOffset(
                        vertical,
                        available: cellHeight - item.margin.vertical,
                        used: Double(item.frame.height)
                    ) + item.margin.top
            )
        }
        return contentHeight
    }
}

extension Engine {
    fileprivate static let gridTrackLimit = 4_096
    fileprivate static let gridNestingLimit = 16
    fileprivate static let gridRelayoutTolerance = 0.01
    fileprivate static let gridGrowthTolerance = 0.0001

    fileprivate enum GridAxis { case row, column }

    fileprivate struct GridCell: Hashable {
        let row: Int
        let column: Int
    }

    fileprivate struct GridPlacement {
        var columns: Range<Int>
        var rows: Range<Int>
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

    fileprivate struct GridTrackList {
        var tracks: [GridTrack]
        let implicit: GridTrack
        let offset: Int
        let placements: [GridAxisPlacement]

        func shifted(_ range: Range<Int>) -> Range<Int> {
            let start = min(Engine.gridTrackLimit - 1, max(0, range.lowerBound + offset))
            return start..<min(Engine.gridTrackLimit, max(start + 1, range.upperBound + offset))
        }

        mutating func extend(to end: Int) {
            while tracks.count < min(end, Engine.gridTrackLimit) { tracks.append(implicit) }
        }
    }

    fileprivate indirect enum GridTrack: Equatable {
        case fixed(Double)
        case percentage(Double)
        case flex(Double)
        case minmax(GridTrack, GridTrack)
        case fit(Double)
        case auto
        case minContent
        case maxContent

        var isIntrinsic: Bool {
            switch self {
            case .auto, .minContent, .maxContent: return true
            case .minmax(let minimum, _): return minimum.isIntrinsic
            default: return false
            }
        }
    }

    fileprivate func gridGap(_ box: Box, axis: GridAxis, basis: Double) -> Double {
        let property = axis == .column ? "column-gap" : "row-gap"
        let value = box[property].isEmpty ? box["gap"] : box[property]
        guard !value.isEmpty, value != "normal" else { return 0 }
        let parts = gridTrackTokens(value)
        let token: String
        switch axis {
        case .row: token = parts.first ?? value
        case .column: token = parts.dropFirst().first ?? parts.first ?? value
        }
        return box.length(token, basis) ?? 0
    }

    fileprivate func gridTracks(_ template: String, basis: Double, fontSize: Double, depth: Int = 0)
        -> [GridTrack]
    {
        guard !template.isEmpty, template != "none", depth < Self.gridNestingLimit else { return [] }
        let tokens = gridTrackTokens(template)
        var result: [GridTrack] = []
        for token in tokens where !token.hasPrefix("[") {
            if token.hasPrefix("repeat(") && token.hasSuffix(")") {
                let inside = String(token.dropFirst(7).dropLast())
                let pieces = gridCommaParts(inside)
                guard pieces.count == 2 else { continue }
                let repeated = gridTracks(pieces[1], basis: basis, fontSize: fontSize, depth: depth + 1)
                guard !repeated.isEmpty else { continue }
                let times: Int
                if pieces[0] == "auto-fill" || pieces[0] == "auto-fit" {
                    let lower = max(1, repeated.reduce(0) { $0 + gridMinimum($1, basis: basis) })
                    times = Int(min(Double(Self.gridTrackLimit), max(1, basis / lower)))
                } else {
                    times = min(Self.gridTrackLimit, max(0, Int(pieces[0]) ?? 0))
                }
                for _ in 0..<times {
                    guard result.count < Self.gridTrackLimit else { break }
                    result.append(contentsOf: repeated.prefix(Self.gridTrackLimit - result.count))
                }
            } else {
                result.append(gridTrack(token, basis: basis, fontSize: fontSize))
            }
            if result.count >= Self.gridTrackLimit { break }
        }
        return result
    }

    fileprivate func gridTrack(_ token: String, basis: Double, fontSize: Double) -> GridTrack {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "auto" { return .auto }
        if value == "min-content" { return .minContent }
        if value == "max-content" { return .maxContent }
        if value.hasSuffix("fr"), let amount = Double(value.dropLast(2)) { return .flex(max(0, amount)) }
        if value.hasPrefix("minmax(") && value.hasSuffix(")") {
            let parts = gridCommaParts(String(value.dropFirst(7).dropLast()))
            if parts.count == 2 {
                return .minmax(
                    gridTrack(parts[0], basis: basis, fontSize: fontSize),
                    gridTrack(parts[1], basis: basis, fontSize: fontSize)
                )
            }
        }
        if value.hasPrefix("fit-content(") && value.hasSuffix(")") {
            return .fit(gridLength(String(value.dropFirst(12).dropLast()), basis: basis, fontSize: fontSize))
        }
        if value.hasSuffix("%"), let percent = Double(value.dropLast()) { return .percentage(percent / 100) }
        return .fixed(gridLength(value, basis: basis, fontSize: fontSize))
    }

    fileprivate func gridLength(_ value: String, basis: Double, fontSize: Double) -> Double {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return CSSLength(fontSize: fontSize, viewport: viewport).resolve(trimmed, basis: basis) ?? 0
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

    fileprivate func gridBaseSizes(_ tracks: [GridTrack], basis: Double, gap: Double) -> [Double] {
        let usable = max(0, basis - gap * Double(max(0, tracks.count - 1)))
        return tracks.map { track in
            switch track {
            case .percentage(let percent): return usable * percent
            default: return gridMinimum(track, basis: usable)
            }
        }
    }

    fileprivate func gridExpandFlexible(
        _ sizes: inout [Double],
        tracks: [GridTrack],
        available: Double,
        gap: Double
    ) {
        guard available > 0 else { return }
        let used = trackTotal(sizes, gap: gap)
        guard used < available else { return }
        let flexible = tracks.enumerated().compactMap { index, track -> (Int, Double)? in
            switch track {
            case .flex(let value): return (index, value)
            case .minmax(_, let maximum):
                if case .flex(let value) = maximum { return (index, value) }
                return nil
            default: return nil
            }
        }
        let total = flexible.reduce(0) { $0 + $1.1 }
        guard total > 0 else { return }
        let unit = (available - used) / total
        for (index, factor) in flexible { sizes[index] = max(sizes[index], unit * factor) }
    }

    fileprivate func gridUsesStretchContent(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty || normalized == "normal" || normalized == "stretch"
    }

    fileprivate func gridStretchAutomatic(
        _ sizes: inout [Double],
        tracks: [GridTrack],
        available: Double,
        gap: Double
    ) {
        guard available > 0 else { return }
        let free = available - trackTotal(sizes, gap: gap)
        guard free > 0 else { return }
        let automatic = tracks.enumerated().compactMap { index, track in track == .auto ? index : nil }
        guard !automatic.isEmpty else { return }
        let increment = free / Double(automatic.count)
        for index in automatic where index < sizes.count { sizes[index] += increment }
    }

    fileprivate func gridMaximizeFinite(
        _ sizes: inout [Double],
        tracks: [GridTrack],
        available: Double,
        gap: Double
    ) {
        guard available > 0 else { return }
        var free = max(0, available - trackTotal(sizes, gap: gap))
        var candidates = tracks.enumerated().compactMap { index, track -> (Int, Double)? in
            guard let limit = gridMaximum(track, basis: available), index < sizes.count, limit > sizes[index]
            else { return nil }
            return (index, limit)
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
        case .minmax(_, let maximum): return gridMaximum(maximum, basis: basis)
        default: return nil
        }
    }

    fileprivate func gridAxis(
        _ axis: GridAxis,
        in container: Box,
        items: [Box],
        basis: Double,
        minimum: Int
    ) -> GridTrackList {
        let name = axis == .column ? "column" : "row"
        let auto = container["grid-auto-\(name)s"]
        let implicit = gridTrack(auto.isEmpty ? "auto" : auto, basis: basis, fontSize: container.fontSize)
        var tracks = gridTracks(
            container["grid-template-\(name)s"],
            basis: basis,
            fontSize: container.fontSize
        )
        while tracks.count < minimum { tracks.append(implicit) }

        // Resolve all lines against the explicit grid before growing it in either direction.
        let property = "grid-\(name)"
        let placements = items.map { item in
            let parts = item[property].split(separator: "/", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            let start = item["\(property)-start"].isEmpty ? parts.first ?? "" : item["\(property)-start"]
            let end =
                item["\(property)-end"].isEmpty ? parts.dropFirst().first ?? "" : item["\(property)-end"]
            return GridAxisPlacement(
                start: gridLinePosition(start, explicitTrackCount: tracks.count),
                end: gridLinePosition(end, explicitTrackCount: tracks.count),
                span: gridSpanValue(start) ?? gridSpanValue(end) ?? 1
            )
        }
        let first = placements.compactMap { $0.range?.lowerBound }.min() ?? 0
        let offset = min(Self.gridTrackLimit - tracks.count, max(0, -first))
        if offset > 0 { tracks.insert(contentsOf: repeatElement(implicit, count: offset), at: 0) }
        if tracks.isEmpty { tracks.append(implicit) }
        return GridTrackList(tracks: tracks, implicit: implicit, offset: offset, placements: placements)
    }

    fileprivate func gridPlacements(
        _ items: [Box],
        columns: inout GridTrackList,
        rows: inout GridTrackList,
        areas: [String: GridPlacement],
        flow: String
    ) -> [GridPlacement] {
        var used: Set<GridCell> = []
        var cursor = (row: 0, column: 0)
        let columnFlow = flow.contains("column")
        let dense = flow.contains("dense")
        let candidates = items.enumerated().map { index, item in
            let area = areas[item["grid-area"]]
            let column = columns.placements[index]
            let row = rows.placements[index]
            return (
                columns: (area?.columns ?? column.range).map(columns.shifted),
                rows: (area?.rows ?? row.range).map(rows.shifted),
                columnSpan: column.span,
                rowSpan: row.span
            )
        }
        var result = [GridPlacement?](repeating: nil, count: items.count)

        func occupy(_ placement: GridPlacement, at index: Int) {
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

        // In the major flow direction, items fixed to the minor axis are placed
        // before items automatic in both axes. Sparse packing advances only
        // among items handled by this step; dense packing always starts at zero.
        if columnFlow {
            var nextRowByColumn: [Int: Int] = [:]
            for index in candidates.indices {
                let candidate = candidates[index]
                guard result[index] == nil, let columnRange = candidate.columns else { continue }
                let start = gridFindRow(
                    used: used,
                    columns: columnRange,
                    rowSpan: candidate.rowSpan,
                    startRow: dense ? 0 : nextRowByColumn[columnRange.lowerBound] ?? 0
                )
                let placement = GridPlacement(
                    columns: columnRange,
                    rows: start..<(start + candidate.rowSpan)
                )
                occupy(placement, at: index)
                if !dense {
                    for column in placement.columns {
                        nextRowByColumn[column] = max(nextRowByColumn[column] ?? 0, placement.rows.upperBound)
                    }
                }
            }
        } else {
            var nextColumnByRow: [Int: Int] = [:]
            for index in candidates.indices {
                let candidate = candidates[index]
                guard result[index] == nil, let rowRange = candidate.rows else { continue }
                let start = gridFind(
                    used: used,
                    rows: rowRange,
                    columnSpan: candidate.columnSpan,
                    startColumn: dense ? 0 : nextColumnByRow[rowRange.lowerBound] ?? 0
                )
                let placement = GridPlacement(
                    columns: start..<(start + candidate.columnSpan),
                    rows: rowRange
                )
                occupy(placement, at: index)
                if !dense {
                    for row in placement.rows {
                        nextColumnByRow[row] = max(nextColumnByRow[row] ?? 0, placement.columns.upperBound)
                    }
                }
            }
        }

        for index in candidates.indices {
            guard result[index] == nil else { continue }
            let candidate = candidates[index]
            var placement: GridPlacement
            var cursorTracksPlacement = true
            if columnFlow, let rowRange = candidate.rows {
                var column = dense ? 0 : cursor.column
                if !dense, rowRange.lowerBound < cursor.row { column += 1 }
                let start = gridFind(
                    used: used,
                    rows: rowRange,
                    columnSpan: candidate.columnSpan,
                    startColumn: column
                )
                placement = GridPlacement(
                    columns: start..<(start + candidate.columnSpan),
                    rows: rowRange
                )
                cursor = (rowRange.lowerBound, start)
                cursorTracksPlacement = false
            } else if !columnFlow, let columnRange = candidate.columns {
                var row = dense ? 0 : cursor.row
                if !dense, columnRange.lowerBound < cursor.column { row += 1 }
                let start = gridFindRow(
                    used: used,
                    columns: columnRange,
                    rowSpan: candidate.rowSpan,
                    startRow: row
                )
                placement = GridPlacement(columns: columnRange, rows: start..<(start + candidate.rowSpan))
                cursor = (start, columnRange.lowerBound)
                cursorTracksPlacement = false
            } else if columnFlow {
                placement = gridAutoColumnPlacement(
                    used: used,
                    rowCount: rows.tracks.count,
                    columnSpan: candidate.columnSpan,
                    rowSpan: candidate.rowSpan,
                    startRow: dense ? 0 : cursor.row,
                    startColumn: dense ? 0 : cursor.column
                )
            } else {
                placement = gridAutoRowPlacement(
                    used: used,
                    columnCount: columns.tracks.count,
                    columnSpan: candidate.columnSpan,
                    rowSpan: candidate.rowSpan,
                    startRow: dense ? 0 : cursor.row,
                    startColumn: dense ? 0 : cursor.column
                )
            }

            occupy(placement, at: index)
            if cursorTracksPlacement, columnFlow {
                cursor = (placement.rows.upperBound, placement.columns.lowerBound)
            } else if cursorTracksPlacement {
                cursor = (placement.rows.lowerBound, placement.columns.upperBound)
            }
        }
        return result.map { $0! }
    }

    fileprivate func gridLinePosition(_ value: String, explicitTrackCount: Int) -> Int? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = Int(value), line != 0 else { return nil }
        // Grid author-facing lines are one-based. A negative line counts back
        // from the final line of the explicit grid, before implicit tracks are
        // added by any placed item.
        if line > 0 { return min(Self.gridTrackLimit, line - 1) }
        return max(-Self.gridTrackLimit, explicitTrackCount + line + 1)
    }

    fileprivate func gridSpanValue(_ value: String) -> Int? {
        let pieces = value.split(whereSeparator: \.isWhitespace)
        guard pieces.first == "span" else { return nil }
        return pieces.dropFirst().first.flatMap { Int($0) }.map { min(Self.gridTrackLimit, max(1, $0)) }
    }

    fileprivate func gridFind(used: Set<GridCell>, rows: Range<Int>, columnSpan: Int, startColumn: Int) -> Int
    {
        let span = min(Self.gridTrackLimit, max(1, columnSpan))
        var column = min(Self.gridTrackLimit - span, max(0, startColumn))
        while column + span <= Self.gridTrackLimit {
            let placement = GridPlacement(columns: column..<(column + span), rows: rows)
            if !gridIntersects(used, placement) { return column }
            column += 1
        }
        return min(Self.gridTrackLimit - span, column)
    }

    fileprivate func gridAutoRowPlacement(
        used: Set<GridCell>,
        columnCount: Int,
        columnSpan: Int,
        rowSpan: Int,
        startRow: Int,
        startColumn: Int
    ) -> GridPlacement {
        let columns = min(Self.gridTrackLimit, max(1, max(columnCount, columnSpan)))
        let horizontalSpan = min(columns, max(1, columnSpan))
        let verticalSpan = min(Self.gridTrackLimit, max(1, rowSpan))
        let lastRow = Self.gridTrackLimit - verticalSpan
        var row = min(lastRow, max(0, startRow))
        var column = max(0, startColumn)

        while row <= lastRow {
            while column + horizontalSpan <= columns {
                let placement = GridPlacement(
                    columns: column..<(column + horizontalSpan),
                    rows: row..<(row + verticalSpan)
                )
                if !gridIntersects(used, placement) { return placement }
                column += 1
            }
            row += 1
            column = 0
        }

        return GridPlacement(
            columns: 0..<horizontalSpan,
            rows: lastRow..<(lastRow + verticalSpan)
        )
    }

    fileprivate func gridAutoColumnPlacement(
        used: Set<GridCell>,
        rowCount: Int,
        columnSpan: Int,
        rowSpan: Int,
        startRow: Int,
        startColumn: Int
    ) -> GridPlacement {
        let rows = min(Self.gridTrackLimit, max(1, max(rowCount, rowSpan)))
        let verticalSpan = min(rows, max(1, rowSpan))
        let horizontalSpan = min(Self.gridTrackLimit, max(1, columnSpan))
        let lastRow = rows - verticalSpan
        let lastColumn = Self.gridTrackLimit - horizontalSpan
        var row = min(lastRow, max(0, startRow))
        var column = min(lastColumn, max(0, startColumn))

        while column <= lastColumn {
            while row <= lastRow {
                let placement = GridPlacement(
                    columns: column..<(column + horizontalSpan),
                    rows: row..<(row + verticalSpan)
                )
                if !gridIntersects(used, placement) { return placement }
                row += 1
            }
            column += 1
            row = 0
        }

        return GridPlacement(
            columns: lastColumn..<(lastColumn + horizontalSpan),
            rows: 0..<verticalSpan
        )
    }

    fileprivate func gridFindRow(used: Set<GridCell>, columns: Range<Int>, rowSpan: Int, startRow: Int) -> Int
    {
        let span = min(Self.gridTrackLimit, max(1, rowSpan))
        var row = min(Self.gridTrackLimit - span, max(0, startRow))
        while row + span <= Self.gridTrackLimit,
            (0..<span).contains(where: { offset in
                columns.contains { used.contains(GridCell(row: row + offset, column: $0)) }
            })
        { row += 1 }
        return min(Self.gridTrackLimit - span, row)
    }

    fileprivate func gridIntersects(_ used: Set<GridCell>, _ placement: GridPlacement) -> Bool {
        for row in placement.rows {
            for column in placement.columns where used.contains(GridCell(row: row, column: column)) {
                return true
            }
        }
        return false
    }

    fileprivate func gridOccupy(_ placement: GridPlacement, used: inout Set<GridCell>) {
        for row in placement.rows {
            for column in placement.columns { used.insert(GridCell(row: row, column: column)) }
        }
    }

    fileprivate func gridBefore(_ index: Int, sizes: [Double], gap: Double) -> Double {
        guard index > 0 else { return 0 }
        return sizes.prefix(index).reduce(0, +) + gap * Double(index)
    }

    fileprivate func gridSelf(_ item: Box, axis: GridAxis, container: Box) -> String {
        let itemProperty = axis == .column ? item["justify-self"] : item["align-self"]
        let containerProperty = axis == .column ? container["justify-items"] : container["align-items"]
        let itemPlace = gridAlignment(item["place-self"], axis: axis)
        let containerPlace = gridAlignment(container["place-items"], axis: axis)
        let resolved: String
        if !itemProperty.isEmpty, itemProperty != "auto" {
            resolved = itemProperty
        } else if !itemPlace.isEmpty, itemPlace != "auto" {
            resolved = itemPlace
        } else if !containerProperty.isEmpty {
            resolved = containerProperty
        } else {
            resolved = containerPlace
        }
        return resolved.isEmpty || resolved == "normal" ? "stretch" : resolved
    }

    fileprivate func gridAlignment(_ value: String, axis: GridAxis) -> String {
        let parts = gridTrackTokens(value)
        guard let first = parts.first else { return "" }
        // place-{items,self} is `align / justify`, so a single value applies to
        // both axes and two values map to row then column.
        if axis == .row { return first }
        return parts.dropFirst().first ?? first
    }

    fileprivate func gridAlignOffset(_ value: String, available: Double, used: Double) -> Double {
        switch value {
        case "center": return max(0, (available - used) / 2)
        case "end", "self-end", "flex-end", "right", "bottom": return max(0, available - used)
        default: return 0
        }
    }

    fileprivate func gridAreas(_ template: String) -> [String: GridPlacement] {
        let rows = template.split(separator: "\"").filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var cells: [String: [GridCell]] = [:]
        for (row, text) in rows.prefix(Self.gridTrackLimit).enumerated() {
            for (column, name) in text.split(whereSeparator: \.isWhitespace).prefix(Self.gridTrackLimit)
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

    fileprivate func gridTrackTokens(_ value: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var depth = 0
        var bracketDepth = 0
        for character in value {
            if character == "(" { depth += 1 }
            if character == ")" { depth = max(0, depth - 1) }
            if character == "[" { bracketDepth += 1 }
            if character == "]" { bracketDepth = max(0, bracketDepth - 1) }
            if character.isWhitespace && depth == 0 && bracketDepth == 0 {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(character)
                // CSS whitespace is optional between an ending functional track
                // and the following function. Production minifiers emit values
                // such as `minmax(0,1fr)minmax(15rem,20rem)`, which are two
                // adjacent component values rather than one malformed minmax.
                if character == ")" && depth == 0 && bracketDepth == 0 {
                    tokens.append(current)
                    current = ""
                }
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    fileprivate func gridCommaParts(_ value: String) -> [String] {
        var result: [String] = []
        var current = ""
        var depth = 0
        for character in value {
            if character == "(" { depth += 1 }
            if character == ")" { depth = max(0, depth - 1) }
            if character == "," && depth == 0 {
                result.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { result.append(current.trimmingCharacters(in: .whitespaces)) }
        return result
    }
}
