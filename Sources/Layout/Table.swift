import CSS
import CoreGraphics
import DOM
import Foundation
import Graphics

/// A cell paints the layers of its starting tracks. Keep the positioning
/// area relative to the cell without retaining the row's descendants.
struct TableBackground {
    weak var source: Box?
    let area: CGRect
}

extension Box {
    var isTable: Bool { display == "table" || display == "inline-table" }
    var hasCollapsedBorders: Bool { isTable && self["border-collapse"] == "collapse" }

    var isTableTrack: Bool {
        switch display {
        case "table-row", "table-row-group", "table-header-group", "table-footer-group",
            "table-column", "table-column-group":
            true
        default:
            false
        }
    }

    fileprivate var isTableChild: Bool { isTableTrack || display == "table-caption" }

    fileprivate var needsTableParent: Bool { display == "table-cell" || isTableChild }

    /// Holds only its table layout. The boxes inside inherit from the nearest box of an element.
    var isAnonymousBox: Bool { node.tag == "#anonymous-box" }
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
            guard child.isCollapsibleWhitespace,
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
            var style: ComputedStyle = ["display": display]
            for property in ["border-spacing", "border-collapse"] {
                style[property] = parent.style[property]
            }
            let wrapper = Box(
                node: Node(tag: "#anonymous-box"),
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
        let columns = tableColumns(
            for: grid,
            table: box,
            available: width,
            basis: width,
            spacing: spacing.horizontal,
            definiteWidth: parseWidthHint(box, basis: width) != nil
        )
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
        TableGrid.place(grid.rows) { index in
            CGRect(
                x: spacing.horizontal,
                y: spacing.vertical + rowOrigins[index],
                width: gridWidth,
                height: rowHeights[index]
            )
        }
        TableGrid.place(grid.columns) { index in
            CGRect(
                x: spacing.horizontal + columnOrigins[index],
                y: spacing.vertical,
                width: columns[index],
                height: totalHeight
            )
        }
        for (index, slot) in grid.slots.enumerated() {
            let rowEnd = min(rowHeights.count, slot.row + slot.rowSpan)
            let height = trackSpan(rowHeights, range: slot.row..<rowEnd, gap: spacing.vertical)
            let measuredHeight = slot.cell.frame.height
            slot.cell.frame.origin = CGPoint(x: columnOrigins[slot.column], y: 0)
            slot.cell.frame.size.height = height
            let origin = CGPoint(
                x: spacing.horizontal + columnOrigins[slot.column],
                y: spacing.vertical + rowOrigins[slot.row]
            )
            slot.cell.tableBackgrounds.removeAll(keepingCapacity: true)
            if slot.column < grid.columns.count {
                grid.columns[slot.column].addBackgrounds(to: slot.cell, at: origin)
            }
            grid.rows[slot.row].addBackgrounds(to: slot.cell, at: origin)
            let offset = cellBaselines[index].map { rowBaselines[slot.row] - $0 }
            alignCellContents(slot.cell, measuredHeight: measuredHeight, baselineOffset: offset)
        }
        return totalHeight + 2 * spacing.vertical
    }

    /// The caller already checked for a definite width. Resolving a cyclic
    /// percentage here would make the table contribute its container's width.
    func tableWidth(_ box: Box, width: Double, constraint: WidthConstraint) -> Double {
        let grid = TableGrid(box: box)
        guard !grid.rows.isEmpty else { return 0 }
        let spacing = tableSpacing(box, basis: width)
        let columns = tableColumns(
            for: grid,
            table: box,
            available: constraint == .available ? width : constraint == .minContent ? 0 : .infinity,
            basis: width,
            spacing: spacing.horizontal,
            definiteWidth: false
        )
        return trackTotal(columns, gap: spacing.horizontal) + 2 * spacing.horizontal
    }
}

private struct TableGrid {
    struct Track {
        let box: Box
        let group: Box?

        func addBackgrounds(to cell: Box, at origin: CGPoint) {
            func add(_ source: Box, frame: CGRect) {
                guard source.hasBackground, !source.isHidden else { return }
                let area = frame.offsetBy(dx: -origin.x, dy: -origin.y)
                cell.tableBackgrounds.append(TableBackground(source: source, area: area))
            }
            if let group { add(group, frame: group.frame) }
            let offset = group?.frame.origin ?? .zero
            add(box, frame: box.frame.offsetBy(dx: offset.x, dy: offset.y))
        }
    }

    /// Each group covers its tracks and the gaps between them. A spanning
    /// column appears once for every grid track that it covers.
    static func place(_ tracks: [Track], frame: (Int) -> CGRect) {
        var previous: Track?
        for (index, track) in tracks.enumerated() {
            var rect = frame(index)
            if let group = track.group {
                group.frame = previous?.group === group ? group.frame.union(rect) : rect
                rect = rect.offsetBy(dx: -group.frame.minX, dy: -group.frame.minY)
            }
            track.box.frame = previous?.box === track.box ? track.box.frame.union(rect) : rect
            previous = track
        }
    }

    struct Slot {
        let row: Int
        let column: Int
        let rowSpan: Int
        let columnSpan: Int
        let cell: Box
    }

    let rows: [Track]
    let columns: [Track]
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
            for cell in row.box.children where cell.display == "table-cell" {
                while occupied[column] != nil { column += 1 }
                let columnSpan = TableGrid.span(cell.node["colspan"])
                let rowSpan = TableGrid.span(cell.node["rowspan"], maximum: 65_534)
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
        let columns = TableGrid.declaredColumns(in: box, count: largest)
        self.columns = columns
        self.columnHints =
            columns.map { Self.numericWidth($0.box) }
            + Array(repeating: nil, count: largest - columns.count)
    }

    private static func orderedRows(in box: Box) -> [Track] {
        var headers: [Track] = []
        var bodies: [Track] = []
        var footers: [Track] = []
        func appendRows(_ candidate: Box, into target: inout [Track]) {
            if candidate.display == "table-row" {
                target.append(Track(box: candidate, group: nil))
                return
            }
            for row in candidate.children where row.display == "table-row" {
                target.append(Track(box: row, group: candidate))
            }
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

    private static func declaredColumns(in box: Box, count: Int) -> [Track] {
        var result: [Track] = []
        func add(_ column: Box, group: Box? = nil) {
            guard result.count < count else { return }
            let length = min(span(column.node["span"]), count - result.count)
            result += repeatElement(Track(box: column, group: group), count: length)
        }
        for child in box.children {
            if child.display == "table-column" { add(child) }
            if child.display == "table-column-group" {
                let columns = child.children.filter { $0.display == "table-column" }
                if columns.isEmpty { add(child) } else { columns.forEach { add($0, group: child) } }
            }
        }
        return result
    }

    private static func numericWidth(_ box: Box) -> Double? {
        let value = box["width"].isEmpty ? box.node["width"] ?? "" : box["width"]
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.hasSuffix("%") else { return nil }
        return Double(cleaned.replacingOccurrences(of: "px", with: ""))
    }

    // HTML §4.9.12. Column spans and row spans have distinct ranges.
    private static func span(_ value: String?, maximum: Int = 1_000) -> Int {
        guard let value, let span = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return 1
        }
        return min(maximum, max(1, span))
    }
}

extension Engine {
    fileprivate struct TableSpacing {
        let horizontal: Double
        let vertical: Double
    }

    fileprivate func tableSpacing(_ table: Box, basis: Double) -> TableSpacing {
        if table.hasCollapsedBorders { return TableSpacing(horizontal: 0, vertical: 0) }
        // HTML presentational hints follow the element, independent of its CSS display.
        let node = table.node
        let hint = node.namespace == .html && node.tag == "table" ? node["cellspacing"] : nil
        let legacy = max(0, Double(hint ?? "") ?? 0)
        let value = table["border-spacing"].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return TableSpacing(horizontal: legacy, vertical: legacy) }
        let values = value.split(whereSeparator: \.isWhitespace)
        let horizontal = table.length(String(values.first ?? "0"), basis) ?? legacy
        let vertical =
            table.length(String(values.dropFirst().first ?? values.first ?? "0"), basis) ?? horizontal
        return TableSpacing(horizontal: max(0, horizontal), vertical: max(0, vertical))
    }

    fileprivate func tableColumns(
        for grid: TableGrid,
        table: Box,
        available: Double,
        basis: Double,
        spacing: Double,
        definiteWidth: Bool
    ) -> [Double] {
        guard grid.columnCount > 0 else { return [] }
        // The caller resolved the table's width and removed padding and borders.
        // CSS Tables §3.9 distributes the remainder after all N + 1 gutters.
        let budget = max(0, available - Double(grid.columnCount + 1) * spacing)
        var minimum = grid.columnHints.map { $0 ?? 0 }
        var maximum = minimum

        // Fully specified columns constrain spanning cells. Excess content overflows.
        if definiteWidth, grid.columnHints.allSatisfy({ $0 != nil }) {
            if minimum.reduce(0, +) >= budget { return minimum }
        }

        let fixed = table["table-layout"] == "fixed" && definiteWidth
        let candidates = fixed ? grid.slots.filter { $0.row == 0 } : grid.slots
        var percentageTargets = [Double?](repeating: nil, count: minimum.count)
        // CSS 2.1 §17.5.2.1: in fixed layout, widths on columns or first-row cells
        // mark those columns as specified so remaining space goes to auto columns first.
        var fixedSpecified = grid.columnHints.map { $0 != nil }
        for slot in candidates {
            let widthHint = parseWidthHint(slot.cell, basis: basis)
            if fixed, widthHint != nil {
                let end = min(minimum.count, slot.column + slot.columnSpan)
                for index in slot.column..<end {
                    fixedSpecified[index] = true
                }
            }
            if case .percentage(let percentage) = widthHint, definiteWidth {
                let target = (budget * percentage / 100 / Double(slot.columnSpan)).layoutUnit(scale: scale)
                for index in slot.column..<min(minimum.count, slot.column + slot.columnSpan) {
                    percentageTargets[index] = max(percentageTargets[index] ?? 0, target)
                }
            }
            let lower: Double
            let upper: Double
            switch widthHint {
            case .length(let length):
                lower = length
                upper = length
            case .percentage where !fixed, nil where !fixed:
                // Round each cell's intrinsic measures up to a layout unit before
                // sharing them across columns. Glyph advances can lie between units.
                lower = minimumIntrinsicWidth(of: slot.cell, width: basis)
                    .layoutUnit(.up, scale: scale)
                upper = intrinsic(
                    slot.cell,
                    width: basis,
                    percentagesAreAuto: true,
                    maxContent: available == .infinity
                )
                .layoutUnit(.up, scale: scale)
            case .percentage, nil:
                continue
            }
            grow(
                &minimum,
                toFit: lower,
                at: slot.column,
                span: slot.columnSpan,
                spacing: spacing,
                columnScale: scale
            )
            grow(
                &maximum,
                toFit: max(lower, upper),
                at: slot.column,
                span: slot.columnSpan,
                spacing: spacing,
                columnScale: scale
            )
        }

        let minimumTotal = minimum.reduce(0, +)
        let maximumTotal = maximum.reduce(0, +)
        var columns = maximum
        if !fixed && budget < maximumTotal {
            guard budget > minimumTotal else { return minimum }
            columns = minimum
            let weights = zip(maximum, minimum).map(-)
            distribute(
                budget - minimumTotal,
                over: columns.indices,
                into: &columns,
                weights: weights,
                scale: scale
            )
            return columns
        }

        var extra = definiteWidth ? max(0, budget - maximumTotal) : 0
        if extra > 0 {
            let needs = columns.indices.map { max(0, (percentageTargets[$0] ?? columns[$0]) - columns[$0]) }
            let totalNeed = needs.reduce(0, +)
            if totalNeed > 0 {
                let granted = min(extra, totalNeed)
                let recipients = needs.indices.filter { needs[$0] > 0 }
                distribute(granted, over: recipients, into: &columns, weights: needs, scale: scale)
                extra -= granted
            }
        }
        if extra > 0 {
            if fixed {
                let autoColumns = columns.indices.filter { !fixedSpecified[$0] }
                if !autoColumns.isEmpty {
                    distribute(extra, over: autoColumns, into: &columns, scale: scale)
                } else {
                    distribute(extra, over: columns.indices, into: &columns, weights: columns, scale: scale)
                }
            } else {
                let recipients = columns.indices.filter {
                    grid.columnHints[$0] == nil && percentageTargets[$0] == nil
                }
                let indices = recipients.isEmpty ? Array(columns.indices) : recipients
                distribute(extra, over: indices, into: &columns, weights: columns, scale: scale)
            }
        }
        return columns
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

    fileprivate func tableVerticalAlignment(of cell: Box) -> String {
        var value = cell["vertical-align"]
        if value.isEmpty {
            let node = cell.node
            guard node.namespace == .html, node.tag == "td" || node.tag == "th" else { return "baseline" }
            value = node["valign"] ?? "baseline"
        }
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
        for child in cell.children {
            child.frame.origin.y += offset
            child.staticPosition.point.y += offset
        }
        if let baselines = cell.unshiftedBaselines {
            cell.unshiftedBaselines = (baselines.first + offset, baselines.last + offset)
        }
        let shift = CGPoint(x: 0, y: offset)
        cell.lines = cell.lines.map { $0.offset(shift) }
        cell.textStrokes = cell.textStrokes.map { $0.offset(shift) }
        if let lines = cell.ellipsized?.lines { cell.ellipsized?.lines = lines.map { $0.offset(shift) } }
        for index in cell.textSources.indices { cell.textSources[index].offset(shift) }
        cell.interactionFragments = cell.interactionFragments.map { ($0.0.offsetBy(dx: 0, dy: offset), $0.1) }
    }

}

/// Resolve each share to whole layout units. The last eligible column
/// absorbs the remainder so the tracks still fill their assigned width.
private func distribute(
    _ amount: Double,
    over indices: some BidirectionalCollection<Int>,
    into columns: inout [Double],
    weights: [Double]? = nil,
    scale: Double
) {
    guard let last = indices.last else { return }
    let total = weights.map { values in indices.reduce(0.0) { $0 + values[$1] } } ?? 0
    var remaining = amount
    for index in indices.dropLast() {
        let share: Double
        if let weights, total > 0 {
            share = amount * weights[index] / total
        } else {
            share = amount / Double(indices.count)
        }
        let allocated = share.layoutUnit(scale: scale)
        columns[index] += allocated
        remaining -= allocated
    }
    columns[last] += remaining
}

private func grow(
    _ tracks: inout [Double],
    toFit width: Double,
    at start: Int,
    span: Int,
    spacing: Double,
    columnScale: Double? = nil
) {
    guard start < tracks.count else { return }
    let end = min(tracks.count, start + span)
    let used = trackSpan(tracks, range: start..<end, gap: spacing)
    let shortage = max(0, width - used)
    guard shortage > 0 else { return }
    if let columnScale, end - start > 1 {
        distribute(shortage, over: start..<end, into: &tracks, scale: columnScale)
        return
    }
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
