import Foundation
import CoreGraphics
import CSS
import DOM
import Graphics

extension Engine {
    /// Lays out an HTML/CSS table using the separated-border grid model.
    /// The result is the table's content height.  The caller owns the table's
    /// padding and borders, which is consistent with the other layout paths.
    func table(_ box: Box, width: Double) -> Double {
        let grid = TableGrid(box: box)
        guard !grid.rows.isEmpty else { return 0 }

        let spacing = tableSpacing(box, basis: width)
        let columns = tableColumns(for: grid, table: box, available: width, spacing: spacing.horizontal)
        let gridWidth = trackTotal(columns, gap: spacing.horizontal)

        var rowHeights = Array(repeating: 0.0, count: grid.rows.count)
        var rowBaselines = rowHeights
        var descents = rowHeights
        var cellBaselines = [Double?](repeating: nil, count: grid.slots.count)
        for (index, slot) in grid.slots.enumerated() {
            let cellWidth = trackSpan(columns, range: slot.column..<(slot.column + slot.columnSpan), gap: spacing.horizontal)
            layout(slot.cell, width: cellWidth, forcedWidth: cellWidth)
            let height = slot.cell.frame.height
            guard slot.rowSpan == 1 else { continue }
            let row = slot.row
            rowHeights[row] = max(rowHeights[row], height)
            if tableVerticalAlignment(of: slot.cell) == "baseline", let baseline = slot.cell.firstBaseline {
                cellBaselines[index] = baseline
                rowBaselines[row] = max(rowBaselines[row], baseline)
                descents[row] = max(descents[row], height - baseline)
                rowHeights[row] = max(rowHeights[row], rowBaselines[row] + descents[row])
            }
        }

        // Resolve spans after single-row cells establish each row's minimum.
        for slot in grid.slots where slot.rowSpan > 1 {
            grow(&rowHeights, toFit: slot.cell.frame.height, at: slot.row, span: slot.rowSpan, spacing: spacing.vertical)
        }
        let (columnOrigins, _) = trackOrigins(columns, gap: spacing.horizontal)
        let (rowOrigins, totalHeight) = trackOrigins(rowHeights, gap: spacing.vertical)
        for (index, slot) in grid.slots.enumerated() {
            let rowEnd = min(rowHeights.count, slot.row + slot.rowSpan)
            let height = trackSpan(rowHeights, range: slot.row..<rowEnd, gap: spacing.vertical)
            let measuredHeight = slot.cell.frame.height
            slot.cell.frame.origin = CGPoint(x: columnOrigins[slot.column], y: 0)
            slot.cell.frame.size.height = height
            let offset = cellBaselines[index].map { rowBaselines[slot.row] - $0 }
            alignCellContents(slot.cell, measuredHeight: measuredHeight, baselineOffset: offset)
        }
        for (index, row) in grid.rows.enumerated() {
            row.frame.origin = CGPoint(x: 0, y: rowOrigins[index])
            row.frame.size = CGSize(width: gridWidth, height: rowHeights[index])
        }
        return totalHeight
    }

    /// Preferred border-box width before the enclosing block constrains it.
    func tableWidth(_ box: Box, width: Double) -> Double {
        let grid = TableGrid(box: box)
        guard !grid.rows.isEmpty else { return 0 }
        let spacing = tableSpacing(box, basis: width)
        let columns = tableColumns(for: grid, table: box, available: width, spacing: spacing.horizontal)
        return trackTotal(columns, gap: spacing.horizontal)
    }
}

private struct TableGrid {
    struct Slot {
        let row: Int
        let column: Int
        let rowSpan: Int
        let columnSpan: Int
        let cell: Box
    }

    let rows: [Box]
    let slots: [Slot]
    let columnCount: Int
    let columnHints: [Double?]

    init(box: Box) {
        let rows = TableGrid.orderedRows(in: box)
        self.rows = rows
        var occupied: [Int: Int] = [:]
        var slots: [Slot] = []
        var largest = 0
        for (rowIndex, row) in rows.enumerated() {
            occupied = occupied.filter { $0.value > rowIndex }
            var column = 0
            for cell in row.children where TableGrid.isCell(cell) {
                while occupied[column] != nil { column += 1 }
                let columnSpan = TableGrid.span(cell.node["colspan"])
                let rowSpan = TableGrid.span(cell.node["rowspan"])
                slots.append(Slot(row: rowIndex, column: column, rowSpan: rowSpan, columnSpan: columnSpan, cell: cell))
                if rowSpan > 1 {
                    for offset in 0..<columnSpan { occupied[column + offset] = rowIndex + rowSpan }
                }
                column += columnSpan
                largest = max(largest, column)
            }
        }
        self.slots = slots
        self.columnCount = largest
        self.columnHints = TableGrid.declaredColumns(in: box, count: largest)
    }

    private static func isCell(_ box: Box) -> Bool {
        box.display == "table-cell" || box.node.tag == "td" || box.node.tag == "th"
    }

    private static func isRow(_ box: Box) -> Bool {
        box.display == "table-row" || box.node.tag == "tr"
    }

    private static func orderedRows(in box: Box) -> [Box] {
        var headers: [Box] = []
        var bodies: [Box] = []
        var footers: [Box] = []
        func appendRows(_ candidate: Box, into target: inout [Box]) {
            if isRow(candidate) { target.append(candidate); return }
            for child in candidate.children { if isRow(child) { target.append(child) } }
        }
        for child in box.children {
            // The element-name fallback lets the grid be formed by internal
            // callers before a user-agent style sheet has been supplied.
            if child.display == "table-header-group" || child.node.tag == "thead" {
                appendRows(child, into: &headers)
            } else if child.display == "table-footer-group" || child.node.tag == "tfoot" {
                appendRows(child, into: &footers)
            } else if ["table-column", "table-column-group", "table-caption"].contains(child.display)
                        || ["col", "colgroup", "caption"].contains(child.node.tag) {
                continue
            } else {
                appendRows(child, into: &bodies)
            }
        }
        return headers + bodies + footers
    }

    private static func declaredColumns(in box: Box, count: Int) -> [Double?] {
        var result: [Double?] = []
        func add(_ column: Box) {
            let span = max(1, Int(column.node["span"] ?? "") ?? 1)
            let hint = numericWidth(column)
            for _ in 0..<span { result.append(hint) }
        }
        for child in box.children {
            if child.display == "table-column" || child.node.tag == "col" { add(child) }
            if child.display == "table-column-group" || child.node.tag == "colgroup" {
                let columns = child.children.filter { $0.display == "table-column" || $0.node.tag == "col" }
                if columns.isEmpty {
                    let span = max(1, Int(child.node["span"] ?? "") ?? 1)
                    for _ in 0..<span { result.append(numericWidth(child)) }
                } else { columns.forEach(add) }
            }
        }
        if result.count < count { result += repeatElement(nil, count: count - result.count) }
        return Array(result.prefix(count))
    }

    private static func numericWidth(_ box: Box) -> Double? {
        let value = box["width"].isEmpty ? box.node["width"] ?? "" : box["width"]
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.hasSuffix("%") else { return nil }
        return Double(cleaned.replacingOccurrences(of: "px", with: ""))
    }

    private static let maximumCellSpan = 1_000

    private static func span(_ value: String?) -> Int {
        guard let value, let span = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return 1 }
        return min(maximumCellSpan, max(1, span))
    }
}

private extension Engine {
    struct TableSpacing { let horizontal: Double; let vertical: Double }

    func tableSpacing(_ table: Box, basis: Double) -> TableSpacing {
        let legacy = Double(table.node["cellspacing"] ?? "") ?? 0
        let value = table["border-spacing"].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return TableSpacing(horizontal: legacy, vertical: legacy) }
        let values = value.split(whereSeparator: \.isWhitespace)
        let horizontal = table.length(String(values.first ?? "0"), basis) ?? legacy
        let vertical = table.length(String(values.dropFirst().first ?? values.first ?? "0"), basis) ?? horizontal
        return TableSpacing(horizontal: max(0, horizontal), vertical: max(0, vertical))
    }

    func tableColumns(for grid: TableGrid, table: Box, available: Double, spacing: Double) -> [Double] {
        guard grid.columnCount > 0 else { return [] }
        var columns = grid.columnHints.map { $0 ?? 0 }
        let requested = tableWidthHint(table, basis: available)

        // Legacy pages commonly pair a table width with a complete `<col>`
        // map.  Those tracks are the page's intended geometry.  Measuring a
        // percentage-sized descendant as intrinsic content would otherwise
        // feed the table's own resolved width back into a spanning cell and
        // spuriously widen the table.  Keep fully declared tracks at their
        // requested width. Overflow is handled by the cell's normal layout.
        if let requested, grid.columnHints.allSatisfy({ $0 != nil }) {
            let declared = trackTotal(columns, gap: spacing)
            if declared >= requested { return columns }
        }

        let fixed = table["table-layout"] == "fixed" && requested != nil
        let candidates = fixed ? grid.slots.filter { $0.row == 0 } : grid.slots
        var percentageTargets = Array<Double?>(repeating: nil, count: columns.count)
        for slot in candidates {
            let widthHint = parseWidthHint(slot.cell, basis: available)
            if case .percentage(let percentage) = widthHint, let requested {
                let target = requested * percentage / 100 / Double(slot.columnSpan)
                for index in slot.column..<min(columns.count, slot.column + slot.columnSpan) {
                    percentageTargets[index] = max(percentageTargets[index] ?? 0, target)
                }
            }
            // A percentage is a preferred share of available table space.
            // It cannot be measured as an unconstrained intrinsic width, or a
            // `width=100%` spacer recursively becomes the full table width.
            let hint: Double?
            switch widthHint {
            case .length(let length): hint = length
            case .percentage: hint = nil
            case nil: hint = fixed ? nil : intrinsic(slot.cell, width: available)
            }
            guard let hint else { continue }
            grow(&columns, toFit: hint, at: slot.column, span: slot.columnSpan, spacing: spacing)
        }
        let spacingWidth = Double(max(0, columns.count - 1)) * spacing
        let budget = max(0, (requested ?? available) - spacingWidth)
        let sum = columns.reduce(0, +)
        if sum > budget {
            var rigid = Set(columns.indices.filter { grid.columnHints[$0] != nil })
            for slot in candidates where slot.columnSpan == 1 {
                if case .length = parseWidthHint(slot.cell, basis: available) {
                    rigid.insert(slot.column)
                }
            }
            let fixedWidth = rigid.reduce(0.0) { $0 + columns[$1] }
            if fixedWidth < budget && sum > fixedWidth {
                let ratio = (budget - fixedWidth) / (sum - fixedWidth)
                for index in columns.indices where !rigid.contains(index) { columns[index] *= ratio }
            }
        }
        let natural = trackTotal(columns, gap: spacing)
        let target: Double
        if let requested { target = max(requested, natural) }
        else { target = max(natural, fixed ? available : 0) }
        var extra = max(0, target - natural)
        if extra > 0 {
            let needs = columns.indices.map { max(0, (percentageTargets[$0] ?? columns[$0]) - columns[$0]) }
            let totalNeed = needs.reduce(0, +)
            if totalNeed > 0 {
                let granted = min(extra, totalNeed)
                for index in columns.indices { columns[index] += granted * needs[index] / totalNeed }
                extra -= granted
            }
        }
        if extra > 0 {
            let recipients = columns.indices.filter { grid.columnHints[$0] == nil && percentageTargets[$0] == nil }
            let indices = recipients.isEmpty ? Array(columns.indices) : recipients
            let weight = indices.reduce(0.0) { $0 + columns[$1] }
            if weight > 0 {
                for index in indices { columns[index] += extra * columns[index] / weight }
            } else {
                let share = extra / Double(indices.count)
                for index in indices { columns[index] += share }
            }
        }
        return columns
    }

    enum WidthHint {
        case length(Double)
        case percentage(Double)
    }

    func parseWidthHint(_ box: Box, basis: Double) -> WidthHint? {
        let css = box["width"].trimmingCharacters(in: .whitespacesAndNewlines)
        if !css.isEmpty {
            if css.hasSuffix("%"), let percentage = Double(css.dropLast()) {
                return .percentage(max(0, percentage))
            }
            if let length = box.length(css, basis) { return .length(length) }
        }
        guard let legacy = box.node["width"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !legacy.isEmpty
        else { return nil }
        if legacy.hasSuffix("%"), let percentage = Double(legacy.dropLast()) {
            return .percentage(max(0, percentage))
        }
        return Double(legacy.replacingOccurrences(of: "px", with: "")).map(WidthHint.length)
    }

    func tableWidthHint(_ box: Box, basis: Double) -> Double? {
        switch parseWidthHint(box, basis: basis) {
        case .length(let length): return length
        case .percentage(let percentage): return basis * percentage / 100
        case nil: return nil
        }
    }

    func tableVerticalAlignment(of cell: Box) -> String {
        let value = cell["vertical-align"].isEmpty ? cell.node["valign"] ?? "baseline" : cell["vertical-align"]
        return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func alignCellContents(_ cell: Box, measuredHeight: Double, baselineOffset: Double?) {
        let alignment = tableVerticalAlignment(of: cell)
        let free = max(0, Double(cell.frame.height) - measuredHeight)
        let offset: Double
        switch alignment {
        case "baseline": offset = baselineOffset ?? 0
        case "middle", "center": offset = free / 2
        case "bottom": offset = free
        default: return
        }
        guard offset > 0 else { return }
        for child in cell.children { child.frame.origin.y += offset }
        cell.lines = cell.lines.map { $0.offset(CGPoint(x: 0, y: offset)) }
        cell.interactionFragments = cell.interactionFragments.map { ($0.0.offsetBy(dx: 0, dy: offset), $0.1) }
    }

}

private func grow(_ tracks: inout [Double], toFit width: Double, at start: Int, span: Int, spacing: Double) {
    guard start < tracks.count else { return }
    let end = min(tracks.count, start + span)
    let used = trackSpan(tracks, range: start..<end, gap: spacing)
    let shortage = max(0, width - used)
    guard shortage > 0 else { return }
    let share = shortage / Double(end - start)
    for index in start..<end { tracks[index] += share }
}

func trackTotal(_ sizes: [Double], gap: Double) -> Double {
    sizes.reduce(0, +) + Double(max(0, sizes.count - 1)) * gap
}

func trackSpan(_ sizes: [Double], range: Range<Int>, gap: Double) -> Double {
    guard range.lowerBound < sizes.count else { return 0 }
    let clamped = range.clamped(to: sizes.indices)
    guard !clamped.isEmpty else { return 0 }
    return sizes[clamped].reduce(0, +) + Double(max(0, range.count - 1)) * gap
}

func trackOrigins(_ sizes: [Double], gap: Double) -> (origins: [Double], total: Double) {
    var origins: [Double] = []
    origins.reserveCapacity(sizes.count)
    var cursor = 0.0
    for size in sizes {
        origins.append(cursor)
        cursor += size + gap
    }
    let total = sizes.isEmpty ? 0 : cursor - gap
    return (origins, total)
}
