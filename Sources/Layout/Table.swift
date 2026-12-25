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

struct TableConstraints: Equatable {
    let width: Double
    let height: Double?
    let heightLimits: ClosedRange<Double>
    let heightCoversCaptions: Bool
}

/// What one layout pass knows about a table before its columns have a width.
final class TableState {
    let generation: UInt64
    let grid: TableGrid
    let borders: CollapsedBorders?
    /// Measuring for another width resolves the padding of the cells again, so it ends the layout.
    var measure: TableMeasure? { didSet { layout = nil } }
    /// What the current positions of the cells and captions follow from, and the resulting height.
    var layout: (constraints: TableConstraints, height: Double)?
    /// The space that captions take above and below the grid box, if there are any.
    var captions: Edges?

    init(generation: UInt64, grid: TableGrid, borders: CollapsedBorders?) {
        self.generation = generation
        self.grid = grid
        self.borders = borders
    }
}

extension Box {
    var isTable: Bool { display == "table" || display == "inline-table" }
    /// CSS Display 3 §2.7 makes an absolutely positioned cell a block, which has no row.
    var isTableCell: Bool { display == "table-cell" && !outOfFlow }
    var isTableCaption: Bool { display == "table-caption" }
    fileprivate var isAtTableBottom: Bool { self["caption-side"].lowercased() == "bottom" }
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

    fileprivate var isTableChild: Bool { isTableTrack || isTableCaption }

    fileprivate var needsTableParent: Bool { isTableCell || isTableChild }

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
            wrapChildren(of: box, in: "table-cell") { !$0.isTableCell }
        default:
            guard box.children.contains(where: \.needsTableParent) else { return }
            discardTableWhitespace(in: box, atEdges: false)
            wrapChildren(of: box, in: "table-row", where: \.isTableCell)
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
                wrapChildren(of: wrapper, in: "table-cell") { !$0.isTableCell }
            }
            result.append(wrapper)
            start = end
        }
        parent.children = result
    }
}

extension Box {
    var hasCaptions: Bool { tableState?.captions != nil }

    fileprivate var isPercentageHeightScroller: Bool {
        (overflow.allowsWheelX || overflow.allowsWheelY) && self["height"].contains("%")
            && !display.hasPrefix("inline") && !isTable && !isReplaced && !usesTextControl && select == nil
            && ["", "none"].contains(self["float"].lowercased())
    }

    /// The captions belong to the table's box, but its background, borders and
    /// shadows belong to the grid box between them (CSS 2.2 §17.4).
    func tableGridFrame(in rect: CGRect) -> CGRect? {
        tableState?.captions.map { rect.inset(by: $0) }
    }

    /// Captions reach the table's border edge, past the content box that holds the other children.
    func captionOverhang(of child: Box) -> CGSize {
        guard hasCaptions, child.isTableCaption else { return .zero }
        return CGSize(width: padding.right + border.right, height: padding.bottom + border.bottom)
    }
}

extension Engine {
    /// Borders that collapse depend on the whole grid, so resolve them before any cell is measured.
    @discardableResult
    func tableState(of box: Box) -> TableState {
        if let state = box.tableState, state.generation == prepareGeneration { return state }
        let grid = TableGrid(box: box)
        let borders = box.hasCollapsedBorders ? CollapsedBorders(grid: grid, table: box, scale: scale) : nil
        let state = TableState(generation: prepareGeneration, grid: grid, borders: borders)
        box.tableState = state
        box.collapsedBorder = borders?.outer
        for slot in grid.slots where borders != nil || slot.cell.collapsedBorder != nil {
            slot.cell.collapsedBorder = borders?.edges(of: slot)
            slot.cell.preparedState = nil
        }
        return state
    }

    /// Lays out a table whose used width is known. The result is the height of
    /// its content, which includes the captions. The caller owns the table's
    /// padding and borders, which is consistent with the other layout paths.
    ///
    /// A table's height is a minimum for its rows (CSS 2.2 §17.5.3). It applies to the grid box,
    /// unless a parent stretched the whole table, captions included.
    func table(
        _ box: Box,
        width: Double,
        height: Double? = nil,
        heightLimits: ClosedRange<Double> = 0 ... .infinity,
        heightCoversCaptions: Bool = false
    ) -> Double {
        // The contents of a query container can change with its size.
        if box.isQueryContainer { box.tableState = nil }
        let state = tableState(of: box)
        let constraints = TableConstraints(
            width: width,
            height: height,
            heightLimits: heightLimits,
            heightCoversCaptions: heightCoversCaptions
        )
        // A cell with percentage heights lays out its contents twice. Without this, the time would
        // double with every nested table.
        if let layout = state.layout, layout.constraints == constraints { return layout.height }
        let result = layoutTable(box, state: state, constraints: constraints)
        state.layout = (constraints, result)
        return result
    }

    private func layoutTable(_ box: Box, state: TableState, constraints: TableConstraints) -> Double {
        let width = constraints.width
        let height = constraints.height
        let heightLimits = constraints.heightLimits
        let captions = layoutCaptions(of: box, width: width)
        state.captions = captions
        let covered = constraints.heightCoversCaptions ? captions?.vertical ?? 0 : 0
        let gridHeight = tableGrid(
            box,
            state: state,
            width: width,
            y: captions?.top ?? 0,
            minimumHeight: max(heightLimits.lowerBound, min(height ?? 0, heightLimits.upperBound)) - covered,
            percentageBasis: height.map { max(0, $0 - covered) }
        )
        guard let captions else { return gridHeight }
        let bottom = captions.top + gridHeight + box.border.vertical + box.padding.vertical
        for caption in box.children
        where caption.isTableCaption && !caption.outOfFlow && caption.isAtTableBottom {
            caption.frame.origin.y += bottom
        }
        return captions.vertical + gridHeight
    }

    /// Stacks the captions of each side from the table's border edge. Bottom captions
    /// still have to move below the grid.
    private func layoutCaptions(of box: Box, width: Double) -> Edges? {
        var result: Edges?
        let outer = width + box.extras.width
        for caption in box.children where caption.isTableCaption && !caption.outOfFlow {
            layout(caption, width: outer)
            let margin = caption.margin
            var x = margin.left
            if caption["margin-left"] == "auto" {
                let free = max(0, outer - caption.frame.width - margin.horizontal)
                x = caption["margin-right"] == "auto" ? (free / 2).layoutUnit() : free
            }
            var used = result ?? Edges()
            let y = caption.isAtTableBottom ? used.bottom : used.top
            caption.frame.origin = CGPoint(
                x: x - box.border.left - box.padding.left,
                y: y + margin.top - box.border.top - box.padding.top
            )
            let height = caption.frame.height + margin.vertical
            if caption.isAtTableBottom { used.bottom += height } else { used.top += height }
            result = used
        }
        return result
    }

    private func tableGrid(
        _ box: Box,
        state: TableState,
        width: Double,
        y top: Double,
        minimumHeight: Double,
        percentageBasis: Double?
    ) -> Double {
        let grid = state.grid
        guard !grid.rows.isEmpty else { return max(0, minimumHeight) }

        let measure = state.measure ?? measureTable(box, basis: width)
        let spacing = measure.spacing
        let columns = TableColumn.widths(
            filling: max(0, width - measure.gutters),
            columns: measure.columns,
            scale: scale
        )
        let gridWidth =
            columns.isEmpty
            ? max(0, width - 2 * spacing.horizontal) : trackTotal(columns, gap: spacing.horizontal)

        var rows = grid.rows.map { TableRow(size: $0.box.tableSize("height", basis: 0)) }
        var rowBaselines = Array(repeating: 0.0, count: rows.count)
        var descents = rowBaselines
        var cellBaselines = [Double?](repeating: nil, count: grid.slots.count)
        var cellHeights = Array(repeating: 0.0, count: grid.slots.count)
        var cellHints = [DimensionHint?](repeating: nil, count: grid.slots.count)
        // CSS Tables 3 §3.10.4. Percentage heights in a cell resolve in a second pass against its final
        // height, if the cell or the table has a definite one.
        var needsHeight = Set<Int>()
        for (index, slot) in grid.slots.enumerated() {
            let cell = slot.cell
            let cellWidth = trackSpan(columns, range: slot.columns, gap: spacing.horizontal)
            let hint = cell.tableSize("height", basis: 0)
            cellHints[index] = hint
            var isDefinite = percentageBasis != nil
            if case .length = hint { isDefinite = true }
            if isDefinite, !cell.hasNoPercentageHeightInFlowDescendants() { needsHeight.insert(index) }
            // CSS Tables 3 §3.10.4. A scroll container that fits the cell adds nothing to its height.
            let scrollers =
                needsHeight.contains(index) ? cell.children.filter(\.isPercentageHeightScroller) : []
            for scroller in scrollers { scroller.ignoresContentHeight = true }
            layout(cell, width: width, forcedWidth: cellWidth)
            for scroller in scrollers { scroller.ignoresContentHeight = false }
            // Padding can be wider than a column of fixed layout.
            cell.frame.size.width = cellWidth
            // The cell's own height is a minimum for the row, not for its content.
            let height = cell.frame.height
            cellHeights[index] = height
            if tableVerticalAlignment(of: cell) == "baseline", let baseline = cell.firstBaseline {
                cellBaselines[index] = baseline
                rowBaselines[slot.row] = max(rowBaselines[slot.row], baseline)
                if slot.rowSpan == 1 { descents[slot.row] = max(descents[slot.row], height - baseline) }
            }
            guard slot.rowSpan == 1 else { continue }
            rows[slot.row].height = max(rows[slot.row].height, height)
            switch hint {
            case .length(let length):
                rows[slot.row].require(cell.borderBoxLength(length, extra: cell.extras.height))
            case .percentage(let percentage):
                rows[slot.row].percentage = max(rows[slot.row].percentage ?? 0, percentage)
            case nil: break
            }
        }
        for row in rows.indices {
            rows[row].height = max(rows[row].height, rowBaselines[row] + descents[row])
        }

        // Resolve spans after single-row cells establish each row's minimum.
        let spanning = grid.slots.indices.filter { grid.slots[$0].rowSpan > 1 }
        for index in spanning.sorted(by: { grid.slots[$0].rowSpan < grid.slots[$1].rowSpan }) {
            let slot = grid.slots[index]
            var needed = cellHeights[index]
            if let baseline = cellBaselines[index] { needed += rowBaselines[slot.row] - baseline }
            if case .length(let length) = cellHints[index] {
                needed = max(needed, slot.cell.borderBoxLength(length, extra: slot.cell.extras.height))
            }
            TableRow.grow(&rows, in: slot.rows, to: needed, gap: spacing.vertical, isSpan: true, scale: scale)
        }
        growSections(
            &rows,
            of: grid,
            to: minimumHeight - 2 * spacing.vertical,
            gap: spacing.vertical,
            percentageBasis: percentageBasis.map {
                max(0, $0 - Double(rows.count + 1) * spacing.vertical)
            }
        )

        let rowHeights = rows.map(\.height)
        let (columnOrigins, _) = trackOrigins(columns, gap: spacing.horizontal)
        let (rowOrigins, totalHeight) = trackOrigins(rowHeights, gap: spacing.vertical)
        let gridTop = top + spacing.vertical
        state.borders?.columnLines = columnOrigins + [gridWidth]
        state.borders?.rowLines = (rowOrigins + [totalHeight]).map { $0 + gridTop }
        TableGrid.place(grid.rows) { index in
            CGRect(
                x: spacing.horizontal,
                y: gridTop + rowOrigins[index],
                width: gridWidth,
                height: rowHeights[index]
            )
        }
        TableGrid.place(grid.columns) { index in
            CGRect(
                x: spacing.horizontal + columnOrigins[index],
                y: gridTop,
                width: columns[index],
                height: totalHeight
            )
        }
        for (index, slot) in grid.slots.enumerated() {
            let cell = slot.cell
            let height = trackSpan(rowHeights, range: slot.rows, gap: spacing.vertical)
            var free = max(0, height - cellHeights[index])
            if needsHeight.contains(index) {
                let cellWidth = cell.frame.width
                layout(cell, width: width, forcedWidth: cellWidth, forcedHeight: height)
                cell.frame.size.width = cellWidth
                free = cell.flowOffsetY
            }
            cell.frame.origin = CGPoint(x: columnOrigins[slot.column], y: 0)
            cell.frame.size.height = height
            switch tableVerticalAlignment(of: cell) {
            case "top": cell.flowOffsetY = 0
            case "middle", "center": cell.flowOffsetY = free / 2
            case "bottom": cell.flowOffsetY = free
            default: cell.flowOffsetY = cellBaselines[index].map { rowBaselines[slot.row] - $0 } ?? 0
            }
            let origin = CGPoint(
                x: spacing.horizontal + columnOrigins[slot.column],
                y: gridTop + rowOrigins[slot.row]
            )
            cell.tableBackgrounds.removeAll(keepingCapacity: true)
            if slot.column < grid.columns.count {
                grid.columns[slot.column].addBackgrounds(to: cell, at: origin)
            }
            grid.rows[slot.row].addBackgrounds(to: cell, at: origin)
        }
        return totalHeight + 2 * spacing.vertical
    }

    /// Gives a section its own height, then spreads the rest of the table's height. Bodies take it
    /// before headers and footers, and sections without a height of their own before the others.
    private func growSections(
        _ rows: inout [TableRow],
        of grid: TableGrid,
        to height: Double,
        gap: Double,
        percentageBasis: Double?
    ) {
        var sections: [TableRow] = []
        var ranges: [Range<Int>] = []
        var start = 0
        while start < rows.count {
            let range = start..<grid.rowGroupEnds[start]
            var section = TableRow(size: grid.rows[start].group.flatMap { $0.tableSize("height", basis: 0) })
            if section.isConstrained {
                TableRow.grow(&rows, in: range, to: section.height, gap: gap, scale: scale)
            }
            section.height = trackTotal(rows[range].map(\.height), gap: gap)
            sections.append(section)
            ranges.append(range)
            start = range.upperBound
        }
        guard height > trackTotal(sections.map(\.height), gap: gap) else { return }
        let bodies = sections.indices.filter {
            let group = grid.rows[ranges[$0].lowerBound].group
            return group == nil || group?.display == "table-row-group"
        }
        TableRow.grow(
            &sections,
            in: sections.indices,
            to: height,
            gap: gap,
            percentageBasis: percentageBasis,
            preferring: bodies,
            scale: scale
        )
        for (section, range) in zip(sections, ranges) {
            TableRow.grow(
                &rows,
                in: range,
                to: section.height,
                gap: gap,
                percentageBasis: percentageBasis,
                scale: scale
            )
        }
    }
}

struct TableGrid {
    struct Track {
        let box: Box
        let group: Box?

        fileprivate func addBackgrounds(to cell: Box, at origin: CGPoint) {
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
    fileprivate static func place(_ tracks: [Track], frame: (Int) -> CGRect) {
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
        var column: Int
        let rowSpan: Int
        var columnSpan: Int
        let cell: Box

        var rows: Range<Int> { row..<(row + rowSpan) }
        var columns: Range<Int> { column..<(column + columnSpan) }
    }

    let rows: [Track]
    /// For each row, the index after the last row of its section.
    let rowGroupEnds: [Int]
    let columns: [Track]
    let slots: [Slot]
    let columnCount: Int

    init(box: Box) {
        let rows = TableGrid.orderedRows(in: box)
        var groupEnds = Array(1..<(rows.count + 1))
        for index in rows.indices.dropLast().reversed()
        where rows[index].group === rows[index + 1].group { groupEnds[index] = groupEnds[index + 1] }
        var occupied: [Int: Int] = [:]
        var slots: [Slot] = []
        var largest = 0
        for (rowIndex, row) in rows.enumerated() {
            occupied = occupied.filter { $0.value > rowIndex }
            var column = 0
            for cell in row.box.children where cell.isTableCell {
                while occupied[column] != nil { column += 1 }
                let columnSpan = max(1, TableGrid.span(cell.node["colspan"], maximum: 1_000))
                // HTML §4.9.12.1. A cell ends with its section, and a zero span fills it.
                let available = groupEnds[rowIndex] - rowIndex
                let requested = TableGrid.span(cell.node["rowspan"], maximum: 65_534)
                let rowSpan = requested == 0 ? available : min(requested, available)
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
        var columns = TableGrid.declaredColumns(in: box, count: largest)
        // CSS Tables 3 §3.8.1. A column where no cell starts and that has no width of its own adds
        // neither width nor spacing. Fixed layout keeps every column.
        if !box.usesFixedTableLayout {
            var isKept = Array(repeating: false, count: largest)
            for slot in slots { isKept[slot.column] = true }
            for (index, column) in columns.enumerated() where column.hasWidth {
                isKept[index] = true
            }
            if isKept.contains(false) {
                var positions = [0]
                for kept in isKept { positions.append(positions[positions.count - 1] + (kept ? 1 : 0)) }
                for index in slots.indices {
                    let span = slots[index].columns
                    slots[index].column = positions[span.lowerBound]
                    slots[index].columnSpan = positions[span.upperBound] - positions[span.lowerBound]
                }
                columns = zip(columns, isKept).filter(\.1).map(\.0)
                largest = positions[largest]
            }
        }
        self.rows = rows
        self.rowGroupEnds = groupEnds
        self.slots = slots
        self.columnCount = largest
        self.columns = columns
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
            let length = min(max(1, span(column.node["span"], maximum: 1_000)), count - result.count)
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

    // HTML §4.9.12. Column spans and row spans have distinct ranges.
    private static func span(_ value: String?, maximum: Int) -> Int {
        guard let value, let span = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)), span >= 0
        else { return 1 }
        return min(maximum, span)
    }
}

/// The height of a row or section while the table grows.
private struct TableRow {
    var height = 0.0
    var percentage: Double?
    /// Whether a length sets the height, so that other rows take free space first.
    var isConstrained = false

    init(size: DimensionHint?) {
        switch size {
        case .length(let length): require(length)
        case .percentage(let percentage): self.percentage = percentage
        case nil: break
        }
    }

    mutating func require(_ length: Double) {
        height = max(height, length)
        isConstrained = true
    }

    /// CSS 2.2 §17.5.3 leaves the distribution open. Like other engines, fill percentages first,
    /// then rows with content and no height of their own, then empty rows, then all rows with
    /// content. Rows with content share in proportion to their height.
    static func grow(
        _ rows: inout [TableRow],
        in range: Range<Int>,
        to height: Double,
        gap: Double,
        percentageBasis: Double? = nil,
        preferring preferred: [Int] = [],
        isSpan: Bool = false,
        scale: Double
    ) {
        var sizes = rows.map(\.height)
        var extra = height - trackSpan(sizes, range: range, gap: gap)
        guard extra > 0 else { return }
        defer { for index in range { rows[index].height = sizes[index] } }
        if let percentageBasis {
            var deficits = Array(repeating: 0.0, count: rows.count)
            var remaining = 100.0
            for index in range {
                guard let percentage = rows[index].percentage else { continue }
                let share = min(percentage, remaining)
                remaining -= share
                deficits[index] = max(0, (percentageBasis * share / 100).layoutUnit() - sizes[index])
            }
            let total = deficits.reduce(0, +)
            if total > 0 {
                let granted = min(extra, total)
                let growing = range.filter { deficits[$0] > 0 }
                distribute(granted, over: growing, into: &sizes, weights: deficits, scale: scale)
                extra -= granted
                guard extra > 0 else { return }
            }
        }
        let candidates = preferred.isEmpty ? Array(range) : preferred
        let filled = candidates.filter { sizes[$0] > 0 }
        let empty = candidates.filter { sizes[$0] <= 0 }
        func isFlexible(_ index: Int) -> Bool {
            !rows[index].isConstrained && (rows[index].percentage == nil || percentageBasis == nil)
        }
        let flexible = filled.filter(isFlexible)
        if !flexible.isEmpty {
            distribute(extra, over: flexible, into: &sizes, weights: sizes, scale: scale)
        } else if isSpan, filled.isEmpty {
            sizes[range.upperBound - 1] += extra
        } else if !isSpan, !empty.isEmpty {
            let open = empty.filter(isFlexible)
            distribute(extra, over: open.isEmpty ? empty : open, into: &sizes, scale: scale)
        } else {
            distribute(extra, over: filled, into: &sizes, weights: sizes, scale: scale)
        }
    }
}

extension Engine {
    func tableSpacing(_ table: Box, basis: Double) -> TableSpacing {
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

    fileprivate func tableVerticalAlignment(of cell: Box) -> String {
        var value = cell["vertical-align"]
        if value.isEmpty {
            let node = cell.node
            guard node.namespace == .html, node.tag == "td" || node.tag == "th" else { return "baseline" }
            value = node["valign"] ?? "baseline"
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Resolve each share to whole layout units. The last eligible column
/// absorbs the remainder so the tracks still fill their assigned width.
func distribute(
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
