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
        var columns = gridTracks(box["grid-template-columns"], basis: width, fallback: box["grid-auto-columns"], fontSize: box.fontSize)
        var rows = gridTracks(box["grid-template-rows"], basis: height ?? width, fallback: box["grid-auto-rows"], fontSize: box.fontSize)
        if columns.isEmpty { columns = [.auto] }
        if rows.isEmpty { rows = [.auto] }

        let items = box.flow.filter { $0.display != "contents" }
        let explicitColumnCount = columns.count
        let explicitRowCount = rows.count
        let columnOffset = gridLeadingImplicitTracks(
            items, property: "grid-column", explicitTrackCount: explicitColumnCount)
        let rowOffset = gridLeadingImplicitTracks(
            items, property: "grid-row", explicitTrackCount: explicitRowCount)
        if columnOffset > 0 {
            columns.insert(contentsOf: repeatElement(columns.last ?? .auto, count: columnOffset), at: 0)
        }
        if rowOffset > 0 {
            rows.insert(contentsOf: repeatElement(rows.last ?? .auto, count: rowOffset), at: 0)
        }
        let areas = gridOffsetAreas(
            gridAreas(box["grid-template-areas"]), columns: columnOffset, rows: rowOffset)
        let axes = GridAxes(
            columns: GridAxisContext(explicitTrackCount: explicitColumnCount, offset: columnOffset),
            rows: GridAxisContext(explicitTrackCount: explicitRowCount, offset: rowOffset))
        let placements = gridPlacements(
            items, columns: &columns, rows: &rows, areas: areas, flow: box["grid-auto-flow"], axes: axes)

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
            if placement.rows.count == 1, placement.rows.lowerBound < rowSizes.count, rows[placement.rows.lowerBound].isIntrinsic {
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
            box["justify-content"], free: max(0, width - contentWidth), count: columnSizes.count, baseGap: columnGap)
        let rowOrigin = Self.distributeContent(
            box["align-content"], free: max(0, (height ?? contentHeight) - contentHeight), count: rowSizes.count, baseGap: rowGap)

        for (index, item) in items.enumerated() {
            let placement = placements[index]
            let x = columnOrigin.start + gridBefore(placement.columns.lowerBound, sizes: columnSizes, gap: columnOrigin.gap)
            let y = rowOrigin.start + gridBefore(placement.rows.lowerBound, sizes: rowSizes, gap: rowOrigin.gap)
            let cellWidth = trackSpan(columnSizes, range: placement.columns, gap: columnOrigin.gap)
            let cellHeight = trackSpan(rowSizes, range: placement.rows, gap: rowOrigin.gap)
            let horizontal = gridSelf(item, axis: .column, container: box)
            let vertical = gridSelf(item, axis: .row, container: box)
            let stretchWidth = horizontal == "stretch" ? max(0, cellWidth - item.margin.horizontal) : nil
            let stretchHeight = vertical == "stretch" ? max(0, cellHeight - item.margin.vertical) : nil
            if stretchHeight != nil || (stretchWidth != nil && abs(Double(item.frame.width) - (stretchWidth ?? 0)) > Self.gridRelayoutTolerance) {
                layout(item, width: max(0, cellWidth - item.margin.horizontal), height: max(0, cellHeight - item.margin.vertical), forcedWidth: stretchWidth, forcedHeight: stretchHeight)
            }
            item.frame.origin.x = CGFloat(x + gridAlignOffset(horizontal, available: cellWidth - item.margin.horizontal, used: Double(item.frame.width)) + item.margin.left)
            item.frame.origin.y = CGFloat(y + gridAlignOffset(vertical, available: cellHeight - item.margin.vertical, used: Double(item.frame.height)) + item.margin.top)
        }
        return contentHeight
    }
}

private extension Engine {
    static let gridTrackLimit = 4_096
    static let gridNestingLimit = 16
    static let gridRelayoutTolerance = 0.01
    static let gridGrowthTolerance = 0.0001

    enum GridAxis { case row, column }

    struct GridCell: Hashable {
        let row: Int
        let column: Int
    }

    struct GridPlacement {
        var columns: Range<Int>
        var rows: Range<Int>
    }

    struct GridAxisPlacement {
        let start: Int?
        let end: Int?
        let span: Int

        func range() -> Range<Int>? {
            if let start {
                let upperBound = end.map { max(start + 1, $0) }
                    ?? min(Engine.gridTrackLimit, start + span)
                return start..<upperBound
            }
            if let end {
                let lowerBound = max(0, end - span)
                return lowerBound < end ? lowerBound..<end : nil
            }
            return nil
        }
    }

    struct GridAxisContext {
        let explicitTrackCount: Int
        let offset: Int
    }

    struct GridAxes {
        let columns: GridAxisContext
        let rows: GridAxisContext
    }

    indirect enum GridTrack: Equatable {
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
            case let .minmax(minimum, _): return minimum.isIntrinsic
            default: return false
            }
        }
    }

    func gridGap(_ box: Box, axis: GridAxis, basis: Double) -> Double {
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

    func gridTracks(_ template: String, basis: Double, fallback: String, fontSize: Double, depth: Int = 0) -> [GridTrack] {
        let source = template.isEmpty || template == "none" ? "" : template
        let fallbackTrack = gridTrack(fallback.isEmpty ? "auto" : fallback, basis: basis, fontSize: fontSize)
        // An empty explicit grid starts with an implicit track. Its size comes
        // from grid-auto-{rows,columns}, rather than always using `auto`.
        guard !source.isEmpty else { return [fallbackTrack] }
        guard depth < Self.gridNestingLimit else { return [fallbackTrack] }
        let tokens = gridTrackTokens(source)
        var result: [GridTrack] = []
        for token in tokens where !token.hasPrefix("[") {
            if token.hasPrefix("repeat(") && token.hasSuffix(")") {
                let inside = String(token.dropFirst(7).dropLast())
                let pieces = gridCommaParts(inside)
                guard pieces.count == 2 else { continue }
                let times: Int
                if pieces[0] == "auto-fill" || pieces[0] == "auto-fit" {
                    let child = gridTracks(pieces[1], basis: basis, fallback: "auto", fontSize: fontSize, depth: depth + 1)
                    let lower = max(1, child.reduce(0) { $0 + gridMinimum($1, basis: basis) })
                    times = min(Self.gridTrackLimit, max(1, Int(basis / lower)))
                } else {
                    times = min(Self.gridTrackLimit, max(0, Int(pieces[0]) ?? 0))
                }
                let repeated = gridTracks(pieces[1], basis: basis, fallback: "auto", fontSize: fontSize, depth: depth + 1)
                guard !repeated.isEmpty else { continue }
                for _ in 0..<times {
                    guard result.count < Self.gridTrackLimit else { break }
                    result.append(contentsOf: repeated.prefix(Self.gridTrackLimit - result.count))
                }
            } else {
                result.append(gridTrack(token, basis: basis, fontSize: fontSize))
            }
            if result.count >= Self.gridTrackLimit { break }
        }
        return result.isEmpty ? [fallbackTrack] : result
    }

    func gridTrack(_ token: String, basis: Double, fontSize: Double) -> GridTrack {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "auto" { return .auto }
        if value == "min-content" { return .minContent }
        if value == "max-content" { return .maxContent }
        if value.hasSuffix("fr"), let amount = Double(value.dropLast(2)) { return .flex(max(0, amount)) }
        if value.hasPrefix("minmax(") && value.hasSuffix(")") {
            let parts = gridCommaParts(String(value.dropFirst(7).dropLast()))
            if parts.count == 2 { return .minmax(gridTrack(parts[0], basis: basis, fontSize: fontSize), gridTrack(parts[1], basis: basis, fontSize: fontSize)) }
        }
        if value.hasPrefix("fit-content(") && value.hasSuffix(")") {
            return .fit(gridLength(String(value.dropFirst(12).dropLast()), basis: basis, fontSize: fontSize))
        }
        if value.hasSuffix("%"), let percent = Double(value.dropLast()) { return .percentage(percent / 100) }
        return .fixed(gridLength(value, basis: basis, fontSize: fontSize))
    }

    func gridLength(_ value: String, basis: Double, fontSize: Double) -> Double {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return CSSLength(fontSize: fontSize, viewport: viewport).resolve(trimmed, basis: basis) ?? 0
    }

    func gridMinimum(_ track: GridTrack, basis: Double) -> Double {
        switch track {
        case let .fixed(value): return value
        case let .percentage(value): return basis * value
        case let .fit(value): return value
        case let .minmax(minimum, _): return gridMinimum(minimum, basis: basis)
        default: return 0
        }
    }

    func gridBaseSizes(_ tracks: [GridTrack], basis: Double, gap: Double) -> [Double] {
        let usable = max(0, basis - gap * Double(max(0, tracks.count - 1)))
        return tracks.map { track in
            switch track {
            case let .percentage(percent): return usable * percent
            default: return gridMinimum(track, basis: usable)
            }
        }
    }

    func gridExpandFlexible(_ sizes: inout [Double], tracks: [GridTrack], available: Double, gap: Double) {
        guard available > 0 else { return }
        let used = trackTotal(sizes, gap: gap)
        guard used < available else { return }
        let flexible = tracks.enumerated().compactMap { index, track -> (Int, Double)? in
            switch track {
            case let .flex(value): return (index, value)
            case let .minmax(_, maximum):
                if case let .flex(value) = maximum { return (index, value) }
                return nil
            default: return nil
            }
        }
        let total = flexible.reduce(0) { $0 + $1.1 }
        guard total > 0 else { return }
        let unit = (available - used) / total
        for (index, factor) in flexible { sizes[index] = max(sizes[index], unit * factor) }
    }

    func gridUsesStretchContent(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty || normalized == "normal" || normalized == "stretch"
    }

    func gridStretchAutomatic(_ sizes: inout [Double], tracks: [GridTrack], available: Double, gap: Double) {
        guard available > 0 else { return }
        let free = available - trackTotal(sizes, gap: gap)
        guard free > 0 else { return }
        let automatic = tracks.enumerated().compactMap { index, track in track == .auto ? index : nil }
        guard !automatic.isEmpty else { return }
        let increment = free / Double(automatic.count)
        for index in automatic where index < sizes.count { sizes[index] += increment }
    }

    func gridMaximizeFinite(_ sizes: inout [Double], tracks: [GridTrack], available: Double, gap: Double) {
        guard available > 0 else { return }
        var free = max(0, available - trackTotal(sizes, gap: gap))
        var candidates = tracks.enumerated().compactMap { index, track -> (Int, Double)? in
            guard let limit = gridMaximum(track, basis: available), index < sizes.count, limit > sizes[index] else { return nil }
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

    func gridMaximum(_ track: GridTrack, basis: Double) -> Double? {
        switch track {
        case let .fixed(value), let .fit(value): return value
        case let .percentage(value): return basis * value
        case let .minmax(_, maximum): return gridMaximum(maximum, basis: basis)
        default: return nil
        }
    }

    func gridAxisValues(for item: Box, property: String) -> (start: String, end: String) {
        let startValue = item["\(property)-start"].isEmpty ? gridPart(item[property], 0) : item["\(property)-start"]
        let endValue = item["\(property)-end"].isEmpty ? gridPart(item[property], 1) : item["\(property)-end"]
        return (startValue, endValue)
    }

    func gridAxisPlacement(for item: Box, property: String, axis: GridAxisContext) -> GridAxisPlacement {
        let values = gridAxisValues(for: item, property: property)
        return GridAxisPlacement(
            start: gridLine(values.start, axis: axis, allowsTerminalLine: false),
            end: gridLine(values.end, axis: axis, allowsTerminalLine: true),
            span: min(Self.gridTrackLimit, max(1, gridSpanValue(values.start) ?? gridSpanValue(values.end) ?? 1))
        )
    }

    func gridPlacements(
        _ items: [Box], columns: inout [GridTrack], rows: inout [GridTrack], areas: [String: GridPlacement], flow: String,
        axes: GridAxes
    ) -> [GridPlacement] {
        let columnFallback = columns.last ?? .auto
        let rowFallback = rows.last ?? .auto
        var used: Set<GridCell> = []
        var cursor = (row: 0, column: 0)
        let columnFlow = flow.contains("column")
        let dense = flow.contains("dense")
        var result: [GridPlacement] = []
        for item in items.prefix(Self.gridTrackLimit) {
            let areaName = item["grid-area"]
            if let named = areas[areaName] {
                gridEnsure(named, columns: &columns, rows: &rows, columnFallback: columnFallback, rowFallback: rowFallback)
                gridOccupy(named, used: &used)
                result.append(named)
                continue
            }
            let columnAxis = gridAxisPlacement(for: item, property: "grid-column", axis: axes.columns)
            let rowAxis = gridAxisPlacement(for: item, property: "grid-row", axis: axes.rows)
            let columnSpan = columnAxis.span
            let rowSpan = rowAxis.span
            let columnRange = columnAxis.range()
            let rowRange = rowAxis.range()
            var placement: GridPlacement
            if let rowRange, let columnRange {
                placement = GridPlacement(columns: columnRange, rows: rowRange)
            } else if let rowRange {
                let start = gridFind(
                    used: used, rows: rowRange, columnSpan: columnSpan, startColumn: dense ? 0 : cursor.column)
                placement = GridPlacement(columns: start..<(start + columnSpan), rows: rowRange)
            } else if let columnRange {
                let start = gridFindRow(
                    used: used, columns: columnRange, rowSpan: rowSpan, startRow: dense ? 0 : cursor.row)
                placement = GridPlacement(columns: columnRange, rows: start..<(start + rowSpan))
            } else if columnFlow {
                let start = gridFindRow(used: used, columns: 0..<columnSpan, rowSpan: rowSpan, startRow: dense ? 0 : cursor.row)
                placement = GridPlacement(columns: 0..<columnSpan, rows: start..<(start + rowSpan))
            } else {
                let start = gridFind(used: used, rows: 0..<rowSpan, columnSpan: columnSpan, startColumn: dense ? 0 : cursor.column)
                placement = GridPlacement(columns: start..<(start + columnSpan), rows: 0..<rowSpan)
                if start + columnSpan > columns.count || gridIntersects(used, placement) {
                    let nextRow = max(0, cursor.row + 1)
                    let nextColumn = gridFind(used: used, rows: nextRow..<(nextRow + rowSpan), columnSpan: columnSpan, startColumn: 0)
                    placement = GridPlacement(columns: nextColumn..<(nextColumn + columnSpan), rows: nextRow..<(nextRow + rowSpan))
                }
            }
            gridEnsure(placement, columns: &columns, rows: &rows, columnFallback: columnFallback, rowFallback: rowFallback)
            // A cursor search above can land on a cell made occupied by earlier
            // source-order items. Advance rows until a free rectangular area exists.
            var collisionAttempts = 0
            while gridIntersects(used, placement), collisionAttempts < Self.gridTrackLimit {
                collisionAttempts += 1
                placement.rows = min(Self.gridTrackLimit - rowSpan, placement.rows.lowerBound + 1)..<min(Self.gridTrackLimit, placement.rows.upperBound + 1)
                if !columnFlow {
                    placement.columns = 0..<columnSpan
                }
                gridEnsure(placement, columns: &columns, rows: &rows, columnFallback: columnFallback, rowFallback: rowFallback)
            }
            gridOccupy(placement, used: &used)
            cursor = (placement.rows.lowerBound, placement.columns.upperBound)
            result.append(placement)
        }
        return result
    }

    func gridLeadingImplicitTracks(_ items: [Box], property: String, explicitTrackCount: Int) -> Int {
        var earliest = 0
        for item in items {
            let values = gridAxisValues(for: item, property: property)
            for value in [values.start, values.end] {
                if let position = gridLinePosition(value, explicitTrackCount: explicitTrackCount) {
                    earliest = min(earliest, position)
                }
            }
        }
        return min(Self.gridTrackLimit - explicitTrackCount, max(0, -earliest))
    }

    func gridOffsetAreas(_ areas: [String: GridPlacement], columns: Int, rows: Int) -> [String: GridPlacement] {
        guard columns > 0 || rows > 0 else { return areas }
        return areas.mapValues { placement in
            let columnStart = min(Self.gridTrackLimit - 1, placement.columns.lowerBound + columns)
            let rowStart = min(Self.gridTrackLimit - 1, placement.rows.lowerBound + rows)
            return GridPlacement(
                columns: columnStart..<min(Self.gridTrackLimit, placement.columns.upperBound + columns),
                rows: rowStart..<min(Self.gridTrackLimit, placement.rows.upperBound + rows))
        }
    }

    func gridLinePosition(_ value: String, explicitTrackCount: Int) -> Int? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = Int(value), line != 0 else { return nil }
        // Grid author-facing lines are one-based. A negative line counts back
        // from the final line of the explicit grid, before implicit tracks are
        // added by any placed item.
        if line > 0 { return min(Self.gridTrackLimit, line - 1) }
        return max(-Self.gridTrackLimit, explicitTrackCount + line + 1)
    }

    func gridLine(_ value: String, axis: GridAxisContext, allowsTerminalLine: Bool) -> Int? {
        guard let position = gridLinePosition(value, explicitTrackCount: axis.explicitTrackCount) else { return nil }
        let maximum = allowsTerminalLine ? Self.gridTrackLimit : Self.gridTrackLimit - 1
        return min(maximum, max(0, position + axis.offset))
    }

    func gridSpanValue(_ value: String) -> Int? {
        let pieces = value.split(whereSeparator: \.isWhitespace)
        guard pieces.first == "span" else { return nil }
        return pieces.dropFirst().first.flatMap { Int($0) }.map { min(Self.gridTrackLimit, max(1, $0)) }
    }

    func gridPart(_ value: String, _ index: Int) -> String {
        let parts = value.split(separator: "/", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        return parts.indices.contains(index) ? parts[index] : ""
    }

    func gridFind(used: Set<GridCell>, rows: Range<Int>, columnSpan: Int, startColumn: Int) -> Int {
        let span = min(Self.gridTrackLimit, max(1, columnSpan))
        var column = min(Self.gridTrackLimit - span, max(0, startColumn))
        while column + span <= Self.gridTrackLimit,
              (0..<span).contains(where: { used.contains(GridCell(row: rows.lowerBound, column: column + $0)) }) { column += 1 }
        return min(Self.gridTrackLimit - span, column)
    }

    func gridFindRow(used: Set<GridCell>, columns: Range<Int>, rowSpan: Int, startRow: Int) -> Int {
        let span = min(Self.gridTrackLimit, max(1, rowSpan))
        var row = min(Self.gridTrackLimit - span, max(0, startRow))
        while row + span <= Self.gridTrackLimit,
              (0..<span).contains(where: { offset in columns.contains { used.contains(GridCell(row: row + offset, column: $0)) } }) { row += 1 }
        return min(Self.gridTrackLimit - span, row)
    }

    func gridEnsure(_ placement: GridPlacement, columns: inout [GridTrack], rows: inout [GridTrack], columnFallback: GridTrack, rowFallback: GridTrack) {
        while columns.count < min(Self.gridTrackLimit, placement.columns.upperBound) { columns.append(columnFallback) }
        while rows.count < min(Self.gridTrackLimit, placement.rows.upperBound) { rows.append(rowFallback) }
    }

    func gridIntersects(_ used: Set<GridCell>, _ placement: GridPlacement) -> Bool {
        for row in placement.rows {
            for column in placement.columns where used.contains(GridCell(row: row, column: column)) { return true }
        }
        return false
    }

    func gridOccupy(_ placement: GridPlacement, used: inout Set<GridCell>) {
        for row in placement.rows {
            for column in placement.columns { used.insert(GridCell(row: row, column: column)) }
        }
    }

    func gridBefore(_ index: Int, sizes: [Double], gap: Double) -> Double {
        guard index > 0 else { return 0 }
        return sizes.prefix(index).reduce(0, +) + gap * Double(index)
    }

    func gridSelf(_ item: Box, axis: GridAxis, container: Box) -> String {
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

    func gridAlignment(_ value: String, axis: GridAxis) -> String {
        let parts = gridTrackTokens(value)
        guard let first = parts.first else { return "" }
        // place-{items,self} is `align / justify`, so a single value applies to
        // both axes and two values map to row then column.
        if axis == .row { return first }
        return parts.dropFirst().first ?? first
    }

    func gridAlignOffset(_ value: String, available: Double, used: Double) -> Double {
        switch value {
        case "center": return max(0, (available - used) / 2)
        case "end", "self-end", "flex-end", "right", "bottom": return max(0, available - used)
        default: return 0
        }
    }

    func gridAreas(_ template: String) -> [String: GridPlacement] {
        let rows = template.split(separator: "\"").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var cells: [String: [GridCell]] = [:]
        for (row, text) in rows.prefix(Self.gridTrackLimit).enumerated() {
            for (column, name) in text.split(whereSeparator: \.isWhitespace).prefix(Self.gridTrackLimit).enumerated() where name != "." {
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
            result[name] = GridPlacement(columns: lowerColumn..<(upperColumn + 1), rows: lowerRow..<(upperRow + 1))
        }
        return result
    }

    func gridTrackTokens(_ value: String) -> [String] {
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
                if !current.isEmpty { tokens.append(current); current = "" }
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

    func gridCommaParts(_ value: String) -> [String] {
        var result: [String] = []
        var current = ""
        var depth = 0
        for character in value {
            if character == "(" { depth += 1 }
            if character == ")" { depth = max(0, depth - 1) }
            if character == "," && depth == 0 { result.append(current.trimmingCharacters(in: .whitespaces)); current = "" } else { current.append(character) }
        }
        if !current.isEmpty { result.append(current.trimmingCharacters(in: .whitespaces)) }
        return result
    }
}
