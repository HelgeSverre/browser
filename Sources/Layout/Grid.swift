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
        let areas = gridAreas(box["grid-template-areas"])
        let placements = gridPlacements(items, columns: &columns, rows: &rows, areas: areas, flow: box["grid-auto-flow"])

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
        // This is observable in the homepage release panel's liner column.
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
            let cellWidth = gridSpan(placement.columns, sizes: columnSizes, gap: columnGap)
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

        let contentWidth = columnSizes.reduce(0, +) + columnGap * Double(max(0, columnSizes.count - 1))
        let contentHeight = rowSizes.reduce(0, +) + rowGap * Double(max(0, rowSizes.count - 1))
        let columnOrigin = gridContentOffset(box["justify-content"], available: width, used: contentWidth, count: columnSizes.count, gap: columnGap)
        let rowOrigin = gridContentOffset(box["align-content"], available: height ?? contentHeight, used: contentHeight, count: rowSizes.count, gap: rowGap)

        for (index, item) in items.enumerated() {
            let placement = placements[index]
            let x = columnOrigin.offset + gridBefore(placement.columns.lowerBound, sizes: columnSizes, gap: columnOrigin.gap)
            let y = rowOrigin.offset + gridBefore(placement.rows.lowerBound, sizes: rowSizes, gap: rowOrigin.gap)
            let cellWidth = gridSpan(placement.columns, sizes: columnSizes, gap: columnOrigin.gap)
            let cellHeight = gridSpan(placement.rows, sizes: rowSizes, gap: rowOrigin.gap)
            let horizontal = gridSelf(item, axis: .column, container: box)
            let vertical = gridSelf(item, axis: .row, container: box)
            let stretchWidth = horizontal == "stretch" ? max(0, cellWidth - item.margin.horizontal) : nil
            let stretchHeight = vertical == "stretch" ? max(0, cellHeight - item.margin.vertical) : nil
            if stretchHeight != nil || (stretchWidth != nil && abs(Double(item.frame.width) - (stretchWidth ?? 0)) > 0.01) {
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

    enum GridAxis { case row, column }

    struct GridPlacement {
        var columns: Range<Int>
        var rows: Range<Int>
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
        let used = sizes.reduce(0, +) + gap * Double(max(0, sizes.count - 1))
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
        let free = available - sizes.reduce(0, +) - gap * Double(max(0, sizes.count - 1))
        guard free > 0 else { return }
        let automatic = tracks.enumerated().compactMap { index, track in track == .auto ? index : nil }
        guard !automatic.isEmpty else { return }
        let increment = free / Double(automatic.count)
        for index in automatic where index < sizes.count { sizes[index] += increment }
    }

    func gridMaximizeFinite(_ sizes: inout [Double], tracks: [GridTrack], available: Double, gap: Double) {
        guard available > 0 else { return }
        var free = max(0, available - sizes.reduce(0, +) - gap * Double(max(0, sizes.count - 1)))
        var candidates = tracks.enumerated().compactMap { index, track -> (Int, Double)? in
            guard let limit = gridMaximum(track, basis: available), index < sizes.count, limit > sizes[index] else { return nil }
            return (index, limit)
        }
        while free > 0.0001, !candidates.isEmpty {
            let share = free / Double(candidates.count)
            var consumed = 0.0
            var remaining: [(Int, Double)] = []
            for (index, limit) in candidates {
                let growth = min(share, max(0, limit - sizes[index]))
                sizes[index] += growth
                consumed += growth
                if sizes[index] + 0.0001 < limit { remaining.append((index, limit)) }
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

    func gridPlacements(_ items: [Box], columns: inout [GridTrack], rows: inout [GridTrack], areas: [String: GridPlacement], flow: String) -> [GridPlacement] {
        let columnFallback = columns.last ?? .auto
        let rowFallback = rows.last ?? .auto
        var used: Set<String> = []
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
            let columnStartValue = item["grid-column-start"].isEmpty ? gridPart(item["grid-column"], 0) : item["grid-column-start"]
            let columnEndValue = item["grid-column-end"].isEmpty ? gridPart(item["grid-column"], 1) : item["grid-column-end"]
            let rowStartValue = item["grid-row-start"].isEmpty ? gridPart(item["grid-row"], 0) : item["grid-row-start"]
            let rowEndValue = item["grid-row-end"].isEmpty ? gridPart(item["grid-row"], 1) : item["grid-row-end"]
            let column = gridLine(columnStartValue)
            let columnEnd = gridLine(columnEndValue)
            let row = gridLine(rowStartValue)
            let rowEnd = gridLine(rowEndValue)
            let columnSpan = min(Self.gridTrackLimit, max(1, gridSpanValue(columnEndValue) ?? 1))
            let rowSpan = min(Self.gridTrackLimit, max(1, gridSpanValue(rowEndValue) ?? 1))
            var placement: GridPlacement
            if let row, let column {
                let finalColumn = min(Self.gridTrackLimit, columnEnd.map { max(column + 1, $0) } ?? (column + columnSpan))
                let finalRow = min(Self.gridTrackLimit, rowEnd.map { max(row + 1, $0) } ?? (row + rowSpan))
                placement = GridPlacement(columns: column..<finalColumn, rows: row..<finalRow)
            } else if let row {
                let start = gridFind(used: used, rows: row..<(row + rowSpan), columnSpan: columnSpan, startColumn: dense ? 0 : cursor.column)
                placement = GridPlacement(columns: start..<(start + columnSpan), rows: row..<(row + rowSpan))
            } else if let column {
                let start = gridFindRow(used: used, columns: column..<(column + columnSpan), rowSpan: rowSpan, startRow: dense ? 0 : cursor.row)
                placement = GridPlacement(columns: column..<(column + columnSpan), rows: start..<(start + rowSpan))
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
                if columnFlow {
                    placement.rows = min(Self.gridTrackLimit - rowSpan, placement.rows.lowerBound + 1)..<min(Self.gridTrackLimit, placement.rows.upperBound + 1)
                } else {
                    placement.rows = min(Self.gridTrackLimit - rowSpan, placement.rows.lowerBound + 1)..<min(Self.gridTrackLimit, placement.rows.upperBound + 1)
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

    func gridLine(_ value: String) -> Int? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = Int(value), line != 0 else { return nil }
        // Grid author-facing lines are one-based. Negative lines depend on the
        // explicit grid and are intentionally deferred until named lines exist.
        return line > 0 ? min(Self.gridTrackLimit - 1, line - 1) : nil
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

    func gridFind(used: Set<String>, rows: Range<Int>, columnSpan: Int, startColumn: Int) -> Int {
        let span = min(Self.gridTrackLimit, max(1, columnSpan))
        var column = min(Self.gridTrackLimit - span, max(0, startColumn))
        while column + span <= Self.gridTrackLimit,
              (0..<span).contains(where: { used.contains("\(rows.lowerBound):\(column + $0)") }) { column += 1 }
        return min(Self.gridTrackLimit - span, column)
    }

    func gridFindRow(used: Set<String>, columns: Range<Int>, rowSpan: Int, startRow: Int) -> Int {
        let span = min(Self.gridTrackLimit, max(1, rowSpan))
        var row = min(Self.gridTrackLimit - span, max(0, startRow))
        while row + span <= Self.gridTrackLimit,
              (0..<span).contains(where: { offset in columns.contains { used.contains("\(row + offset):\($0)") } }) { row += 1 }
        return min(Self.gridTrackLimit - span, row)
    }

    func gridEnsure(_ placement: GridPlacement, columns: inout [GridTrack], rows: inout [GridTrack], columnFallback: GridTrack, rowFallback: GridTrack) {
        while columns.count < min(Self.gridTrackLimit, placement.columns.upperBound) { columns.append(columnFallback) }
        while rows.count < min(Self.gridTrackLimit, placement.rows.upperBound) { rows.append(rowFallback) }
    }

    func gridIntersects(_ used: Set<String>, _ placement: GridPlacement) -> Bool {
        for row in placement.rows {
            for column in placement.columns where used.contains("\(row):\(column)") { return true }
        }
        return false
    }

    func gridOccupy(_ placement: GridPlacement, used: inout Set<String>) {
        for row in placement.rows { for column in placement.columns { used.insert("\(row):\(column)") } }
    }

    func gridSpan(_ range: Range<Int>, sizes: [Double], gap: Double) -> Double {
        guard range.lowerBound < sizes.count else { return 0 }
        return sizes[range.clamped(to: sizes.indices)].reduce(0, +) + gap * Double(max(0, range.count - 1))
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

    func gridContentOffset(_ value: String, available: Double, used: Double, count: Int, gap: Double) -> (offset: Double, gap: Double) {
        let free = max(0, available - used)
        switch value {
        case "center": return (free / 2, gap)
        case "end", "flex-end", "right", "bottom": return (free, gap)
        case "space-between" where count > 1: return (0, gap + free / Double(count - 1))
        case "space-around" where count > 0: return (free / Double(count * 2), gap + free / Double(count))
        case "space-evenly" where count > 0: return (free / Double(count + 1), gap + free / Double(count + 1))
        default: return (0, gap)
        }
    }

    func gridAreas(_ template: String) -> [String: GridPlacement] {
        let rows = template.split(separator: "\"").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var cells: [String: [Int]] = [:]
        for (row, text) in rows.prefix(Self.gridTrackLimit).enumerated() {
            for (column, name) in text.split(whereSeparator: \.isWhitespace).prefix(Self.gridTrackLimit).enumerated() where name != "." {
                cells[String(name), default: []].append(row)
                cells[String(name), default: []].append(column)
            }
        }
        var result: [String: GridPlacement] = [:]
        for (name, coordinates) in cells {
            let rowValues = stride(from: 0, to: coordinates.count, by: 2).map { coordinates[$0] }
            let columnValues = stride(from: 1, to: coordinates.count, by: 2).map { coordinates[$0] }
            guard let lowerRow = rowValues.min(), let upperRow = rowValues.max(), let lowerColumn = columnValues.min(), let upperColumn = columnValues.max() else { continue }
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
