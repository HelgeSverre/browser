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
        let gridWidth = columns.reduce(0, +) + max(0, Double(columns.count - 1)) * spacing.horizontal

        var rowHeights = Array(repeating: 0.0, count: grid.rows.count)
        var measuredHeights: [ObjectIdentifier: Double] = [:]
        for slot in grid.slots {
            let cellWidth = spanWidth(columns, start: slot.column, count: slot.columnSpan, spacing: spacing.horizontal)
            // A table grid owns the cell's used inline size. A presentational
            // width is an input to track sizing rather than a later override.
            layout(slot.cell, width: cellWidth, forcedWidth: cellWidth)
            let needed = Double(slot.cell.frame.height)
            measuredHeights[ObjectIdentifier(slot.cell)] = needed
            let end = min(rowHeights.count, slot.row + slot.rowSpan)
            let current = rowHeights[slot.row..<end].reduce(0, +) + Double(max(0, end - slot.row - 1)) * spacing.vertical
            if needed > current {
                rowHeights[slot.row] += (needed - current) / Double(max(1, end - slot.row))
            }
        }

        var rowOrigins: [Double] = []
        var y = 0.0
        for rowHeight in rowHeights {
            rowOrigins.append(y)
            y += rowHeight + spacing.vertical
        }
        if !rowHeights.isEmpty { y -= spacing.vertical }

        var columnOrigins: [Double] = []
        var x = 0.0
        for column in columns {
            columnOrigins.append(x)
            x += column + spacing.horizontal
        }
        for slot in grid.slots {
            let rowEnd = min(rowHeights.count, slot.row + slot.rowSpan)
            let height = rowHeights[slot.row..<rowEnd].reduce(0, +) + Double(max(0, rowEnd - slot.row - 1)) * spacing.vertical
            // Cell coordinates are in the row's content coordinate system.
            // The row itself carries the table-relative block coordinate.
            slot.cell.frame.origin = CGPoint(x: columnOrigins[slot.column], y: 0)
            slot.cell.frame.size = CGSize(
                width: spanWidth(columns, start: slot.column, count: slot.columnSpan, spacing: spacing.horizontal),
                height: height
            )
            alignCellContents(slot.cell, measuredHeight: measuredHeights[ObjectIdentifier(slot.cell)] ?? height)
        }
        for (index, row) in grid.rows.enumerated() {
            row.frame.origin = CGPoint(x: 0, y: rowOrigins[index])
            row.frame.size = CGSize(width: gridWidth, height: rowHeights[index])
        }
        return y
    }

    /// Preferred border-box width before the enclosing block constrains it.
    func tableWidth(_ box: Box, width: Double) -> Double {
        let grid = TableGrid(box: box)
        guard !grid.rows.isEmpty else { return 0 }
        let spacing = tableSpacing(box, basis: width)
        let columns = tableColumns(for: grid, table: box, available: width, spacing: spacing.horizontal)
        return columns.reduce(0, +) + max(0, Double(columns.count - 1)) * spacing.horizontal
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

    private static func span(_ value: String?) -> Int {
        guard let value, let span = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return 1 }
        return min(1_000, max(1, span))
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
            let declared = columns.reduce(0, +) + Double(max(0, columns.count - 1)) * spacing
            if declared >= requested { return columns }
        }

        let fixed = table["table-layout"] == "fixed" && tableWidthHint(table, basis: available) != nil
        let candidates = fixed ? grid.slots.filter { $0.row == 0 } : grid.slots
        var percentageTargets = Array<Double?>(repeating: nil, count: columns.count)
        for slot in candidates {
            if let percentage = cellPercentageWidth(slot.cell), let requested {
                let target = requested * percentage / 100 / Double(slot.columnSpan)
                for index in slot.column..<min(columns.count, slot.column + slot.columnSpan) {
                    percentageTargets[index] = max(percentageTargets[index] ?? 0, target)
                }
            }
            // A percentage is a preferred share of available table space.
            // It cannot be measured as an unconstrained intrinsic width, or a
            // `width=100%` spacer recursively becomes the full table width.
            let hint = cellWidthHint(slot.cell, basis: available)
                ?? (cellPercentageWidth(slot.cell) == nil && !fixed ? intrinsic(slot.cell, width: available) : nil)
            guard let hint else { continue }
            grow(&columns, toFit: hint, at: slot.column, span: slot.columnSpan, spacing: spacing)
        }
        let spacingWidth = Double(max(0, columns.count - 1)) * spacing
        let budget = max(0, (requested ?? available) - spacingWidth)
        let sum = columns.reduce(0,+)
        if sum > budget {
            var rigid = Set(columns.indices.filter { grid.columnHints[$0] != nil })
            for slot in candidates where slot.columnSpan == 1 && cellWidthHint(slot.cell,basis:available) != nil {
                rigid.insert(slot.column)
            }
            let fixedWidth = rigid.reduce(0.0) { $0 + columns[$1] }
            if fixedWidth < budget && sum > fixedWidth {
                let ratio = (budget - fixedWidth) / (sum - fixedWidth)
                for index in columns.indices where !rigid.contains(index) { columns[index] *= ratio }
            }
        }
        let natural = columns.reduce(0, +) + spacingWidth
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
            let share = extra / Double(indices.count)
            for index in indices { columns[index] += share }
        }
        return columns
    }

    func tableWidthHint(_ box: Box, basis: Double) -> Double? {
        let css = box["width"]
        if !css.isEmpty, let result = box.length(css, basis) { return result }
        guard let legacy = box.node["width"] else { return nil }
        if legacy.hasSuffix("%"), let percent = Double(legacy.dropLast()) { return basis * percent / 100 }
        return Double(legacy.replacingOccurrences(of: "px", with: ""))
    }

    func cellWidthHint(_ box: Box, basis: Double) -> Double? {
        let css = box["width"].trimmingCharacters(in: .whitespacesAndNewlines)
        if css.hasSuffix("%") { return nil }
        if !css.isEmpty, let result = box.length(css, basis) { return result }
        guard let legacy = box.node["width"]?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if legacy.hasSuffix("%") { return nil }
        return Double(legacy.replacingOccurrences(of: "px", with: ""))
    }

    func cellPercentageWidth(_ box: Box) -> Double? {
        let source = box["width"].isEmpty ? box.node["width"] ?? "" : box["width"]
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasSuffix("%"), let percentage = Double(value.dropLast()) else { return nil }
        return max(0, percentage)
    }

    func alignCellContents(_ cell: Box, measuredHeight: Double) {
        let alignment = (cell["vertical-align"].isEmpty ? cell.node["valign"] ?? "" : cell["vertical-align"])
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let free = max(0, Double(cell.frame.height) - measuredHeight)
        let offset: Double
        switch alignment {
        case "middle", "center": offset = free / 2
        case "bottom": offset = free
        default: return
        }
        guard offset > 0 else { return }
        for child in cell.children { child.frame.origin.y += offset }
        cell.lines = cell.lines.map { $0.translatedY(by: offset) }
        cell.linkFragments = cell.linkFragments.map { ($0.0.offsetBy(dx: 0, dy: offset), $0.1) }
    }

}

private func grow(_ columns: inout [Double], toFit width: Double, at start: Int, span: Int, spacing: Double) {
    guard start < columns.count else { return }
    let end = min(columns.count, start + span)
    let used = columns[start..<end].reduce(0, +) + Double(max(0, end - start - 1)) * spacing
    let shortage = max(0, width - used)
    guard shortage > 0 else { return }
    let share = shortage / Double(end - start)
    for index in start..<end { columns[index] += share }
}

private func spanWidth(_ columns: [Double], start: Int, count: Int, spacing: Double) -> Double {
    let end = min(columns.count, start + count)
    guard start < end else { return 0 }
    return columns[start..<end].reduce(0, +) + Double(max(0, end - start - 1)) * spacing
}

private extension DrawCommand {
    func translatedY(by offset: Double) -> DrawCommand {
        func move(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: 0, dy: offset) }
        switch self {
        case let .fill(rect, color, radius): return .fill(move(rect), color, radius: radius)
        case let .stroke(rect, color, width, radius): return .stroke(move(rect), color, width: width, radius: radius)
        case let .shadow(rect, color, radius, blur, shadowOffset): return .shadow(move(rect), color, radius: radius, blur: blur, offset: shadowOffset)
        case let .text(text, font, color, origin, spacing): return .text(text, font, color, origin: CGPoint(x: origin.x, y: origin.y + offset), spacing: spacing)
        case let .image(image, rect): return .image(image, move(rect))
        case let .clip(rect, radius): return .clip(move(rect), radius: radius)
        case .restore: return .restore
        }
    }
}
