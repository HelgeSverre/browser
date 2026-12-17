import CSS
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
        // Whitespace-only text nodes do not generate anonymous grid items,
        // including when their inherited white-space mode preserves them.
        let items = box.flow.lazy
            .filter { $0.display != "contents" && !$0.isWhitespaceOnlyText }
            .prefix(Self.gridTrackLimit)
            .sorted { $0.order < $1.order }
        let areas = gridAreas(box["grid-template-areas"])
        var columnAxis = gridAxis(
            .column,
            in: box,
            items: items,
            basis: width,
            available: width,
            gap: columnGap,
            minimum: areas.values.map { $0.columns.upperBound }.max() ?? 0
        )
        var rowAxis = gridAxis(
            .row,
            in: box,
            items: items,
            basis: height ?? width,
            available: height,
            gap: rowGap,
            minimum: areas.values.map { $0.rows.upperBound }.max() ?? 0
        )
        let placements = gridPlacements(
            items,
            columns: &columnAxis,
            rows: &rowAxis,
            areas: areas,
            flow: box["grid-auto-flow"]
        )
        columnAxis.collapseEmptyTracks(placements, span: \.columns)
        rowAxis.collapseEmptyTracks(placements, span: \.rows)
        let columns = columnAxis.tracks
        let rows = rowAxis.tracks
        let columnCount = columnAxis.visibleTrackCount
        let rowCount = rowAxis.visibleTrackCount
        let columnGutters = columnGap * Double(max(0, columnCount - 1))
        let rowGutters = rowGap * Double(max(0, rowCount - 1))

        // Resolve fixed bases before querying intrinsic widths. An intrinsic pass
        // gives automatic tracks their min-content-ish base. The full spec has a
        // multi-phase spanning distribution algorithm. Equal distribution across
        // eligible tracks is a stable approximation until intrinsic contribution
        // categories are represented separately in Box.
        // Percentage minima resolve against the content box, even inside minmax().
        // Gutters only enter the calculation when we distribute remaining space.
        var columnSizes = columns.map { gridMinimum($0, basis: width) }
        var rowSizes = rows.map { gridMinimum($0, basis: height ?? 0) }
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
        gridMaximizeFinite(&columnSizes, tracks: columns, available: width, gutters: columnGutters)
        gridMaximizeFinite(&rowSizes, tracks: rows, available: height ?? 0, gutters: rowGutters)
        gridExpandFlexible(&columnSizes, tracks: columns, available: width, gutters: columnGutters)
        if gridUsesStretchContent(box["justify-content"]) {
            gridStretchAutomatic(&columnSizes, tracks: columns, available: width, gutters: columnGutters)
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
        gridExpandFlexible(&rowSizes, tracks: rows, available: height ?? 0, gutters: rowGutters)
        if let height, gridUsesStretchContent(box["align-content"]) {
            gridStretchAutomatic(&rowSizes, tracks: rows, available: height, gutters: rowGutters)
        }

        let contentWidth = columnSizes.reduce(columnGutters, +)
        let contentHeight = rowSizes.reduce(rowGutters, +)
        let columnOrigin = Self.distributeContent(
            box["justify-content"],
            free: max(0, width - contentWidth),
            count: columnCount,
            baseGap: columnGap
        )
        let rowOrigin = Self.distributeContent(
            box["align-content"],
            free: max(0, (height ?? contentHeight) - contentHeight),
            count: rowCount,
            baseGap: rowGap
        )

        let columnStarts = gridStarts(columnSizes, tracks: columns, gap: columnOrigin.gap)
        let rowStarts = gridStarts(rowSizes, tracks: rows, gap: rowOrigin.gap)
        for (index, item) in items.enumerated() {
            let placement = placements[index]
            let x = columnOrigin.start + columnStarts[placement.columns.lowerBound]
            let y = rowOrigin.start + rowStarts[placement.rows.lowerBound]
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

    fileprivate struct GridTrackList {
        var tracks: [GridTrack]
        let implicit: GridTrack
        let autoFit: Range<Int>?
        let offset: Int
        let placements: [GridAxisPlacement]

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

    fileprivate func gridTracks(
        _ template: String,
        basis: Double,
        available: Double?,
        gap: Double,
        fontSize: Double,
        depth: Int = 0
    ) -> (tracks: [GridTrack], autoFit: Range<Int>?) {
        guard !template.isEmpty, template != "none", depth < Self.gridNestingLimit else { return ([], nil) }
        var tracks: [GridTrack] = []
        var autoRepeat: (range: Range<Int>, fit: Bool)?
        for token in gridTrackTokens(template) where !token.hasPrefix("[") {
            if token.hasPrefix("repeat(") && token.hasSuffix(")") {
                let pieces = gridCommaParts(String(token.dropFirst(7).dropLast()))
                guard pieces.count == 2 else { continue }
                let group = gridTracks(
                    pieces[1],
                    basis: basis,
                    available: available,
                    gap: gap,
                    fontSize: fontSize,
                    depth: depth + 1
                ).tracks
                guard !group.isEmpty else { continue }
                let start = tracks.count
                let automatic = pieces[0] == "auto-fill" || pieces[0] == "auto-fit"
                let times = automatic ? 1 : min(Self.gridTrackLimit, max(0, Int(pieces[0]) ?? 0))
                for _ in 0..<times {
                    guard tracks.count < Self.gridTrackLimit else { break }
                    tracks.append(contentsOf: group.prefix(Self.gridTrackLimit - tracks.count))
                }
                if automatic, autoRepeat == nil {
                    autoRepeat = (start..<tracks.count, pieces[0] == "auto-fit")
                }
            } else {
                tracks.append(gridTrack(token, basis: basis, fontSize: fontSize))
            }
            if tracks.count >= Self.gridTrackLimit { break }
        }
        guard let autoRepeat else { return (tracks, nil) }

        let group = Array(tracks[autoRepeat.range])
        let maxExtra = (Self.gridTrackLimit - tracks.count) / group.count
        var surrounding = tracks
        surrounding.removeSubrange(autoRepeat.range)
        let times = gridAutoRepeatCount(
            group,
            surrounding: surrounding,
            available: available,
            gap: gap,
            limit: maxExtra + 1
        )
        let end = autoRepeat.range.upperBound
        let extra = (1..<times).flatMap { _ in group }
        tracks.insert(contentsOf: extra, at: end)
        let fit = autoRepeat.fit ? autoRepeat.range.lowerBound..<(end + extra.count) : nil
        return (tracks, fit)
    }

    private func gridAutoRepeatCount(
        _ group: [GridTrack],
        surrounding: [GridTrack],
        available: Double?,
        gap: Double,
        limit: Int
    ) -> Int {
        guard let available, available.isFinite, gap.isFinite, limit > 1 else { return 1 }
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
        return Int(min(Double(limit), count.rounded(.down)))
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

    fileprivate func gridExpandFlexible(
        _ sizes: inout [Double],
        tracks: [GridTrack],
        available: Double,
        gutters: Double
    ) {
        let used = sizes.reduce(gutters, +)
        guard used < available else { return }
        let flexible = tracks.enumerated().compactMap { index, track -> (index: Int, factor: Double)? in
            guard let factor = track.flexFactor, factor > 0, factor.isFinite else { return nil }
            return (index, factor)
        }
        guard !flexible.isEmpty else { return }

        // A flexible track's base is a floor for its share, not an additional cost.
        var space = available - used + flexible.reduce(0) { $0 + sizes[$1.index] }
        var factors = flexible.reduce(0) { $0 + $1.factor }
        // Freeze the tracks with the largest minimum per fraction first. Each
        // freeze can only reduce the unit for the remaining tracks.
        for track in flexible.sorted(by: { sizes[$0.index] / $0.factor > sizes[$1.index] / $1.factor }) {
            let hypothetical = space / max(1, factors)
            guard hypothetical * track.factor < sizes[track.index] else { break }
            space -= sizes[track.index]
            factors -= track.factor
        }
        let unit = space / max(1, factors)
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
        gutters: Double
    ) {
        guard available > 0 else { return }
        let free = available - sizes.reduce(gutters, +)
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
        gutters: Double
    ) {
        guard available > 0 else { return }
        var free = max(0, available - sizes.reduce(gutters, +))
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
        available: Double?,
        gap: Double,
        minimum: Int
    ) -> GridTrackList {
        let name = axis == .column ? "column" : "row"
        let auto = container["grid-auto-\(name)s"]
        let implicit = gridTrack(auto.isEmpty ? "auto" : auto, basis: basis, fontSize: container.fontSize)
        let template = gridTracks(
            container["grid-template-\(name)s"],
            basis: basis,
            available: available,
            gap: gap,
            fontSize: container.fontSize
        )
        var tracks = template.tracks
        while tracks.count < min(minimum, Self.gridTrackLimit) { tracks.append(implicit) }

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
        return GridTrackList(
            tracks: tracks,
            implicit: implicit,
            autoFit: template.autoFit.map { ($0.lowerBound + offset)..<($0.upperBound + offset) },
            offset: offset,
            placements: placements
        )
    }

    fileprivate func gridPlacements(
        _ items: [Box],
        columns: inout GridTrackList,
        rows: inout GridTrackList,
        areas: [String: GridPlacement],
        flow: String
    ) -> [GridPlacement] {
        let dense = flow.contains("dense")
        // The column algorithm is the row algorithm with the axes exchanged.
        if flow.contains("column") {
            return placeGridRows(
                items,
                columns: &rows,
                rows: &columns,
                areas: areas.mapValues(\.transposed),
                dense: dense
            ).map(\.transposed)
        }
        return placeGridRows(items, columns: &columns, rows: &rows, areas: areas, dense: dense)
    }

    private func placeGridRows(
        _ items: [Box],
        columns: inout GridTrackList,
        rows: inout GridTrackList,
        areas: [String: GridPlacement],
        dense: Bool
    ) -> [GridPlacement] {
        var used: Set<GridCell> = []
        let candidates = items.enumerated().map { index, item in
            let area = areas[item["grid-area"]]
            let column = columns.placements[index]
            let row = rows.placements[index]
            return (
                columns: columns.shifted(area?.columns ?? column.range),
                rows: rows.shifted(area?.rows ?? row.range),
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
                startColumn: dense ? 0 : lockedRows.compactMap { nextColumnByRow[$0] }.max() ?? 0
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
                    startRow: cursor.row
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
                    startColumn: cursor.column
                )
                cursor = (placement.rows.lowerBound, placement.columns.upperBound)
            }
            occupy(placement, at: index)
            return placement
        }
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

    private func gridStarts(_ sizes: [Double], tracks: [GridTrack], gap: Double) -> [Double] {
        var end = 0.0
        var gutter = 0.0
        return zip(sizes, tracks).map { size, track in
            guard track != .collapsed else { return end }
            let start = end + gutter
            end = start + size
            gutter = gap
            return start
        }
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
