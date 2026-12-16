import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

extension Box {
    var isTable: Bool { display == "table" || display == "inline-table" }

    fileprivate var isTableChild: Bool {
        switch display {
        case "table-row", "table-row-group", "table-header-group", "table-footer-group",
            "table-column", "table-column-group", "table-caption":
            true
        default:
            false
        }
    }

    fileprivate var needsTableParent: Bool { display == "table-cell" || isTableChild }
}

extension Engine {
    /// CSS 2.2 §17.2.1. Only the formatting tree gets anonymous wrappers.
    func fixupTableChildren(of box: Box) {
        guard !box.children.isEmpty else { return }
        switch box.display {
        case "table-column":
            box.children.removeAll()
            return
        case "table-column-group":
            box.children.removeAll { $0.display != "table-column" }
            return
        case "table", "inline-table":
            discardTableWhitespace(in: box, atEdges: true)
            wrapChildren(of: box, in: "table-row") { !$0.isTableChild }
        case "table-row-group", "table-header-group", "table-footer-group":
            discardTableWhitespace(in: box, atEdges: true)
            wrapChildren(of: box, in: "table-row") { $0.display != "table-row" }
        case "table-row":
            discardTableWhitespace(in: box, atEdges: true)
            wrapChildren(of: box, in: "table-cell") { $0.display != "table-cell" }
        default:
            guard box.children.contains(where: \.needsTableParent) else { return }
            discardTableWhitespace(in: box, atEdges: false)
            wrapChildren(of: box, in: "table-row") { $0.display == "table-cell" }
            let display = box.display == "inline" ? "inline-table" : "table"
            wrapChildren(of: box, in: display, where: \.isTableChild)
        }
    }

    private func discardTableWhitespace(in box: Box, atEdges: Bool) {
        let children = box.children
        guard children.contains(where: { $0.node.tag == "#text" }) else { return }
        box.children = children.indices.compactMap { index in
            let child = children[index]
            guard child.node.tag == "#text",
                child.node.data.utf8.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 || $0 == 12 }),
                index == 0 ? atEdges : children[index - 1].needsTableParent,
                index + 1 == children.count ? atEdges : children[index + 1].needsTableParent
            else { return child }
            return nil
        }
    }

    private func wrapChildren(of parent: Box, in display: String, where matches: (Box) -> Bool) {
        let children = parent.children
        guard var start = children.firstIndex(where: matches) else { return }
        var result = Array(children[..<start])
        while start < children.count {
            guard matches(children[start]) else {
                result.append(children[start])
                start += 1
                continue
            }
            var end = start + 1
            while end < children.count && matches(children[end]) { end += 1 }
            var style = ["display": display]
            for property in ["border-spacing", "border-collapse"] {
                style[property] = parent.style[property]
            }
            let wrapper = Box(
                node: Node(tag: "#anonymous-table-box"),
                style: style,
                parent: parent,
                engine: self
            )
            wrapper.children = Array(children[start..<end])
            if display == "table-row" {
                wrapChildren(of: wrapper, in: "table-cell") { $0.display != "table-cell" }
            }
            result.append(wrapper)
            start = end
        }
        parent.children = result
    }
}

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
            let cellWidth = trackSpan(
                columns,
                range: slot.column..<(slot.column + slot.columnSpan),
                gap: spacing.horizontal
            )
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
            grow(
                &rowHeights,
                toFit: slot.cell.frame.height,
                at: slot.row,
                span: slot.rowSpan,
                spacing: spacing.vertical
            )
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
            for cell in row.children where cell.display == "table-cell" {
                while occupied[column] != nil { column += 1 }
                let columnSpan = TableGrid.span(cell.node["colspan"])
                let rowSpan = TableGrid.span(cell.node["rowspan"])
                slots.append(
                    Slot(row: rowIndex, column: column, rowSpan: rowSpan, columnSpan: columnSpan, cell: cell)
                )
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

    private static func orderedRows(in box: Box) -> [Box] {
        var headers: [Box] = []
        var bodies: [Box] = []
        var footers: [Box] = []
        func appendRows(_ candidate: Box, into target: inout [Box]) {
            if candidate.display == "table-row" {
                target.append(candidate)
                return
            }
            target.append(contentsOf: candidate.children.filter { $0.display == "table-row" })
        }
        for child in box.children {
            if child.display == "table-header-group" {
                appendRows(child, into: &headers)
            } else if child.display == "table-footer-group" {
                appendRows(child, into: &footers)
            } else if ["table-column", "table-column-group", "table-caption"].contains(child.display) {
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
            guard result.count < count else { return }
            let length = min(span(column.node["span"]), count - result.count)
            result += repeatElement(numericWidth(column), count: length)
        }
        for child in box.children {
            if child.display == "table-column" { add(child) }
            if child.display == "table-column-group" {
                let columns = child.children.filter { $0.display == "table-column" }
                if columns.isEmpty { add(child) } else { columns.forEach(add) }
            }
        }
        if result.count < count { result += repeatElement(nil, count: count - result.count) }
        return result
    }

    private static func numericWidth(_ box: Box) -> Double? {
        let value = box["width"].isEmpty ? box.node["width"] ?? "" : box["width"]
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.hasSuffix("%") else { return nil }
        return Double(cleaned.replacingOccurrences(of: "px", with: ""))
    }

    private static let maximumCellSpan = 1_000

    private static func span(_ value: String?) -> Int {
        guard let value, let span = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return 1
        }
        return min(maximumCellSpan, max(1, span))
    }
}

extension Engine {
    fileprivate struct TableSpacing {
        let horizontal: Double
        let vertical: Double
    }

    fileprivate func tableSpacing(_ table: Box, basis: Double) -> TableSpacing {
        let legacy = Double(table.node["cellspacing"] ?? "") ?? 0
        let value = table["border-spacing"].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return TableSpacing(horizontal: legacy, vertical: legacy) }
        let values = value.split(whereSeparator: \.isWhitespace)
        let horizontal = table.length(String(values.first ?? "0"), basis) ?? legacy
        let vertical =
            table.length(String(values.dropFirst().first ?? values.first ?? "0"), basis) ?? horizontal
        return TableSpacing(horizontal: max(0, horizontal), vertical: max(0, vertical))
    }

    fileprivate func tableColumns(for grid: TableGrid, table: Box, available: Double, spacing: Double)
        -> [Double]
    {
        guard grid.columnCount > 0 else { return [] }
        var minimum = grid.columnHints.map { $0 ?? 0 }
        var maximum = minimum
        let requested = tableWidthHint(table, basis: available)

        // Fully specified columns constrain spanning cells. Excess content overflows.
        if let requested, grid.columnHints.allSatisfy({ $0 != nil }) {
            let declared = trackTotal(minimum, gap: spacing)
            if declared >= requested { return minimum }
        }

        let fixed = table["table-layout"] == "fixed" && requested != nil
        let candidates = fixed ? grid.slots.filter { $0.row == 0 } : grid.slots
        var percentageTargets = [Double?](repeating: nil, count: minimum.count)
        for slot in candidates {
            let widthHint = parseWidthHint(slot.cell, basis: available)
            if case .percentage(let percentage) = widthHint, let requested {
                let target = requested * percentage / 100 / Double(slot.columnSpan)
                for index in slot.column..<min(minimum.count, slot.column + slot.columnSpan) {
                    percentageTargets[index] = max(percentageTargets[index] ?? 0, target)
                }
            }
            switch widthHint {
            case .length(let length):
                grow(&minimum, toFit: length, at: slot.column, span: slot.columnSpan, spacing: spacing)
                grow(&maximum, toFit: length, at: slot.column, span: slot.columnSpan, spacing: spacing)
            case .percentage where !fixed, nil where !fixed:
                let minimumContribution = tableMinimumContribution(of: slot.cell, width: available)
                let maximumContribution = tableMaximumContribution(of: slot.cell, width: available)
                grow(
                    &minimum,
                    toFit: minimumContribution,
                    at: slot.column,
                    span: slot.columnSpan,
                    spacing: spacing
                )
                grow(
                    &maximum,
                    toFit: max(minimumContribution, maximumContribution),
                    at: slot.column,
                    span: slot.columnSpan,
                    spacing: spacing
                )
            case .percentage, nil:
                break
            }
        }

        let spacingWidth = Double(max(0, minimum.count - 1)) * spacing
        let budget = max(0, (requested ?? available) - spacingWidth)
        let minimumTotal = minimum.reduce(0, +)
        let maximumTotal = maximum.reduce(0, +)
        var columns = maximum
        if !fixed && budget < maximumTotal {
            if budget <= minimumTotal {
                columns = minimum
            } else {
                let progress = (budget - minimumTotal) / (maximumTotal - minimumTotal)
                columns = zip(minimum, maximum).map { lower, upper in
                    lower + (upper - lower) * progress
                }
            }
        }

        let natural = trackTotal(columns, gap: spacing)
        var extra = max(0, (requested ?? natural) - natural)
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
            let recipients = columns.indices.filter {
                grid.columnHints[$0] == nil && percentageTargets[$0] == nil
            }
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

    /// The smallest outer width at which a cell can lay out without wrapping
    /// an unbreakable inline segment.
    fileprivate func tableMinimumContribution(of box: Box, width: Double) -> Double {
        prepare(box, width: width)
        if let size = box.dimension("width", width, percentagesAreAuto: true) { return size }
        if box.node.tag == "#text" {
            return tableWhitespaceOnly(box) ? 0 : minimumTextWidth(box)
        }
        if box.isReplaced { return intrinsic(box, width: width, percentagesAreAuto: true) }

        let available = max(0, width - box.extras.width)
        var preferred = 0.0
        for child in box.children where !child.outOfFlow && !tableWhitespaceOnly(child) {
            let childWidth = tableMinimumContribution(of: child, width: available) + child.margin.horizontal
            preferred = max(preferred, childWidth)
        }
        let constrained = max(preferred + box.extras.width, box.dimension("min-width", width) ?? 0)
        if let maximum = box.dimension("max-width", width) { return min(constrained, maximum) }
        return constrained
    }

    fileprivate func tableMaximumContribution(of box: Box, width: Double) -> Double {
        prepare(box, width: width)
        if let size = box.dimension("width", width, percentagesAreAuto: true) { return size }
        if box.node.tag == "#text" {
            return tableWhitespaceOnly(box) ? 0 : textWidth(box.node.data, box: box)
        }
        if box.isReplaced || box.select != nil {
            return intrinsic(box, width: width, percentagesAreAuto: true)
        }
        if box.isTable { return tableWidth(box, width: width) }

        let available = max(0, width - box.extras.width)
        var preferred = 0.0
        var row = 0.0
        for child in box.children where !child.outOfFlow && !tableWhitespaceOnly(child) {
            let childWidth = tableMaximumContribution(of: child, width: available) + child.margin.horizontal
            if child.node.tag == "br" || (!child.display.hasPrefix("inline") && !box.display.contains("flex"))
            {
                preferred = max(preferred, row, childWidth)
                row = 0
            } else {
                row += childWidth
            }
        }
        preferred = max(preferred, row)
        let constrained = max(preferred + box.extras.width, box.dimension("min-width", width) ?? 0)
        if let maximum = box.dimension("max-width", width) { return min(constrained, maximum) }
        return constrained
    }

    fileprivate func tableWhitespaceOnly(_ box: Box) -> Bool {
        let collapse = box["white-space-collapse"].lowercased()
        return box.node.tag == "#text" && box.node.data.allSatisfy(\.isWhitespace)
            && (collapse.isEmpty || collapse == "collapse" || collapse == "preserve-breaks")
    }

    fileprivate func parseWidthHint(_ box: Box, basis: Double) -> DimensionHint? {
        let css = box["width"].trimmingCharacters(in: .whitespacesAndNewlines)
        if !css.isEmpty {
            if css.hasSuffix("%"), let percentage = Double(css.dropLast()) {
                return .percentage(max(0, percentage))
            }
            if let length = box.length(css, basis) { return .length(length) }
        }
        return box.node["width"].flatMap(DimensionHint.init(html:))
    }

    fileprivate func tableWidthHint(_ box: Box, basis: Double) -> Double? {
        parseWidthHint(box, basis: basis)?.resolved(against: basis)
    }

    fileprivate func tableVerticalAlignment(of cell: Box) -> String {
        let value =
            cell["vertical-align"].isEmpty ? cell.node["valign"] ?? "baseline" : cell["vertical-align"]
        return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    fileprivate func alignCellContents(_ cell: Box, measuredHeight: Double, baselineOffset: Double?) {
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
