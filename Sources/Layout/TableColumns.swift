import CSS
import DOM
import Foundation

struct TableSpacing {
    let horizontal: Double
    let vertical: Double
}

/// The content widths of a table's columns, before the table has a width.
struct TableMeasure {
    let basis: Double
    let spacing: TableSpacing
    let columns: [TableColumn]
    /// The spacing around and between the columns.
    let gutters: Double
    /// The narrowest content box that holds every column and caption.
    let minimum: Double
    fileprivate let contentMaximum: Double
    /// The width at which the percentages of the columns also hold their content.
    fileprivate let percentageMaximum: Double

    /// A cell, flex or grid container sizes itself around the table, so a percentage says nothing
    /// about the space that the table needs there.
    func maximum(allowsPercentages: Bool) -> Double {
        allowsPercentages ? percentageMaximum : contentMaximum
    }
}

/// CSS Tables 3 §3.8. The limits that the cells and `col` elements put on one column.
struct TableColumn {
    var minimum = 0.0
    var maximum = 0.0
    var percentage: Double?
    /// The padding and borders that the percentage of a cell leaves out in fixed layout.
    var percentageInset = 0.0
    /// Whether a length sets the width, so that other columns take free space first.
    var isConstrained = false

    /// CSS Tables 3 §3.9.3. Percentages grow from the minimum first, then lengths, then content.
    /// Space beyond all of them goes to columns without a size of their own in proportion to
    /// their content, then to columns with a length, then to percentages.
    static func widths(filling target: Double, columns: some Collection<TableColumn>, scale: Double)
        -> [Double]
    {
        let columns = Array(columns)
        var sizes = columns.map(\.minimum)
        var remaining = target - sizes.reduce(0, +)
        guard remaining > 0 else { return sizes }

        let percentages = columns.indices.filter { columns[$0].percentage != nil }
        let constrained = columns.indices.filter {
            columns[$0].percentage == nil && columns[$0].isConstrained
        }
        let automatic = columns.indices.filter { columns[$0].percentage == nil && !columns[$0].isConstrained }
        let goals = columns.map { column -> Double in
            guard let percentage = column.percentage else { return column.maximum }
            let size = (target * percentage / 100).layoutUnit(scale: scale)
            return max(column.minimum, size + column.percentageInset)
        }
        for group in [percentages, constrained, automatic] where !group.isEmpty {
            let growth = columns.indices.map { goals[$0] - columns[$0].minimum }
            let total = group.reduce(0) { $0 + growth[$1] }
            // Sums of fractional widths can miss each other by a rounding error.
            guard remaining > total - 0.001 else {
                distribute(remaining, over: group, into: &sizes, weights: growth, scale: scale)
                return sizes
            }
            for index in group { sizes[index] = goals[index] }
            remaining = max(0, remaining - total)
        }

        guard remaining > 0 else { return sizes }
        let filled = automatic.filter { goals[$0] > 0 }
        let fixed = constrained.filter { goals[$0] > 0 }
        if !filled.isEmpty {
            distribute(remaining, over: filled, into: &sizes, weights: goals, scale: scale)
        } else if !automatic.isEmpty {
            distribute(remaining, over: automatic, into: &sizes, scale: scale)
        } else if !fixed.isEmpty {
            distribute(remaining, over: fixed, into: &sizes, weights: goals, scale: scale)
        } else if !percentages.isEmpty {
            let weights = columns.map { target * ($0.percentage ?? 0) / 100 + $0.percentageInset }
            distribute(remaining, over: percentages, into: &sizes, weights: weights, scale: scale)
        } else {
            distribute(remaining, over: columns.indices, into: &sizes, scale: scale)
        }
        return sizes
    }
}

extension Box {
    /// CSS Sizing 3 §5.2.1. Padding that depends on the width of the table adds nothing to it.
    fileprivate var hasPercentagePadding: Bool {
        self["padding-left"].contains("%") || self["padding-right"].contains("%")
    }

    var isPercentageColumnBarrier: Bool { isTableCell || isFlex || isGrid }

    /// CSS 2.2 §17.5.2. Fixed layout needs a table width that does not come from its content.
    var usesFixedTableLayout: Bool {
        guard self["table-layout"].lowercased() == "fixed" else { return false }
        let width = self["width"].lowercased()
        return width.isEmpty
            ? tableSize("width", basis: 0) != nil
            : width != "auto" && IntrinsicSizeKeyword(width) != .maxContent
    }

    /// The length or percentage that sizes a part of a table. Without a declaration, the HTML
    /// attribute applies unless it is zero. A calculation with a percentage behaves as auto.
    func tableSize(_ axis: String, basis: Double) -> DimensionHint? {
        let value = self[axis]
        if value.isEmpty {
            guard node.namespace == .html, let attribute = node[axis], !attribute.hasSuffix("*"),
                let hint = DimensionHint(html: attribute)
            else { return nil }
            switch hint {
            case .length(let size), .percentage(let size): return size > 0 ? hint : nil
            }
        }
        guard value.contains("%") else { return length(value, basis).map { .length(max(0, $0)) } }
        guard let percentage = Double(value.dropLast()), percentage > 0 else { return nil }
        return .percentage(percentage)
    }
}

extension TableGrid.Track {
    /// A column without a width takes the one of its group.
    fileprivate func size(basis: Double) -> DimensionHint? {
        box.tableSize("width", basis: basis) ?? group?.tableSize("width", basis: basis)
    }

    var hasWidth: Bool {
        switch size(basis: 0) {
        case .length(let size), .percentage(let size): size > 0
        case nil: false
        }
    }
}

extension Engine {
    /// The width that an automatic table takes for itself, whatever its container measured.
    func fittedTableWidth(of box: Box, available: Double) -> Double {
        let extra = box.extras.width
        let measure = measureTable(box, basis: max(0, available - extra))
        return max(measure.minimum + extra, min(measure.maximum(allowsPercentages: true) + extra, available))
    }

    /// CSS Tables 3 §3.9.1. No width makes a table narrower than its content.
    func minimumTableWidth(of box: Box, width: Double) -> Double {
        let extra = box.extras.width
        return measureTable(box, basis: max(0, width - extra)).minimum + extra
    }

    func measureTable(_ box: Box, basis: Double) -> TableMeasure {
        let state = tableState(of: box)
        if let measure = state.measure, measure.basis == basis { return measure }
        let grid = state.grid
        let spacing = tableSpacing(box, basis: basis)
        let isFixed = box.usesFixedTableLayout
        var columns = tableColumns(
            for: grid,
            isFixed: isFixed,
            basis: basis,
            spacing: spacing.horizontal
        )
        // Percentages over 100% in total have no effect (CSS Tables 3 §3.8.2). CSS says nothing
        // about them in fixed layout, where other engines scale all of them down.
        var remaining = 100.0
        let total = columns.reduce(0) { $0 + ($1.percentage ?? 0) }
        for index in columns.indices {
            guard var percentage = columns[index].percentage else { continue }
            if isFixed, total > 100 { percentage *= 100 / total }
            let share = min(percentage, remaining)
            columns[index].percentage = share > 0 ? share : nil
            remaining -= share
        }

        let gutters = columns.isEmpty ? 0 : Double(columns.count + 1) * spacing.horizontal
        var minimum = columns.reduce(0) { $0 + $1.minimum } + gutters
        for caption in box.children where caption.isTableCaption && !caption.outOfFlow {
            let width = minimumIntrinsicWidth(of: caption, width: basis) + caption.margin.horizontal
            minimum = max(minimum, width.layoutUnit(.up, scale: scale) - box.extras.width)
        }
        let content = columns.reduce(0) { $0 + $1.maximum }
        var required = content
        var unsized = 0.0
        for column in columns {
            guard let percentage = column.percentage else {
                unsized += column.maximum
                continue
            }
            required = max(required, column.maximum * 100 / percentage)
        }
        if remaining < 100, unsized > 0 {
            required = remaining > 0 ? max(required, unsized * 100 / remaining) : .infinity
        }
        let measure = TableMeasure(
            basis: basis,
            spacing: spacing,
            columns: columns,
            gutters: gutters,
            minimum: minimum,
            contentMaximum: max(minimum, content + gutters),
            percentageMaximum: max(minimum, required.layoutUnit(.up, scale: scale) + gutters)
        )
        state.measure = measure
        return measure
    }

    private func tableColumns(
        for grid: TableGrid,
        isFixed: Bool,
        basis: Double,
        spacing: Double
    ) -> [TableColumn] {
        var columns = Array(repeating: TableColumn(), count: grid.columnCount)
        for (index, track) in grid.columns.enumerated() {
            columns[index].minimum = track.box.value("min-width", basis) ?? 0
            switch track.size(basis: basis) {
            case .length(let length): columns[index].constrain(to: length, isMinimum: isFixed)
            case .percentage(let percentage): columns[index].percentage = percentage
            case nil: break
            }
        }
        if isFixed {
            // CSS 2.2 §17.5.2.1. The first row sizes the columns that no `col` element sizes.
            let open = columns.map { !$0.isConstrained && $0.percentage == nil }
            for slot in grid.slots where slot.row == 0 {
                let count = Double(slot.columnSpan)
                switch cellWidth(of: slot.cell, basis: basis) {
                case .length(let length):
                    let share = max(0, length - (count - 1) * spacing) / count
                    for index in slot.columns where open[index] {
                        columns[index].constrain(to: share.layoutUnit(scale: scale), isMinimum: true)
                    }
                case .percentage(let percentage):
                    for index in slot.columns where open[index] {
                        columns[index].percentage = percentage / count
                        // Other engines leave the insets out for a spanning cell.
                        if slot.columnSpan == 1, slot.cell["box-sizing"] != "border-box" {
                            columns[index].percentageInset = slot.cell.extras.width
                        }
                    }
                case nil: break
                }
            }
            return columns
        }

        // In a column with a length, the content of its other cells sets only the minimum.
        var contentMaximums = Array(repeating: 0.0, count: columns.count)
        for slot in grid.slots where slot.columnSpan == 1 {
            let cell = measureCell(slot.cell, basis: basis)
            let index = slot.column
            columns[index].minimum = max(columns[index].minimum, cell.minimum)
            if cell.isConstrained {
                columns[index].constrain(to: cell.maximum, isMinimum: false)
            } else {
                contentMaximums[index] = max(contentMaximums[index], cell.maximum)
            }
            if let percentage = cell.percentage {
                columns[index].percentage = max(columns[index].percentage ?? 0, percentage)
            }
        }
        for index in columns.indices {
            let content = columns[index].isConstrained ? 0 : contentMaximums[index]
            columns[index].maximum = max(columns[index].maximum, columns[index].minimum, content)
        }

        // CSS Tables 3 §3.8.3. Spread what a spanning cell needs beyond its columns.
        let spanning = grid.slots.filter { $0.columnSpan > 1 }
        for slot in spanning.sorted(by: { ($0.columnSpan, $0.column) < ($1.columnSpan, $1.column) }) {
            let cell = measureCell(slot.cell, basis: basis)
            let range = slot.columns
            if let percentage = cell.percentage {
                let open = range.filter { columns[$0].percentage == nil }
                let surplus = percentage - range.reduce(0) { $0 + (columns[$1].percentage ?? 0) }
                if surplus > 0, !open.isEmpty {
                    let content = open.reduce(0) { $0 + columns[$1].maximum }
                    for index in open {
                        let share = content > 0 ? columns[index].maximum / content : 1 / Double(open.count)
                        columns[index].percentage = surplus * share
                    }
                }
            }
            let gaps = Double(slot.columnSpan - 1) * spacing
            let minimums = TableColumn.widths(
                filling: cell.minimum - gaps,
                columns: columns[range],
                scale: scale
            )
            for (index, width) in zip(range, minimums) {
                columns[index].minimum = max(columns[index].minimum, width)
                columns[index].maximum = max(columns[index].maximum, columns[index].minimum)
            }
            let maximums = TableColumn.widths(
                filling: cell.maximum - gaps,
                columns: columns[range],
                scale: scale
            )
            for (index, width) in zip(range, maximums) {
                columns[index].maximum = max(columns[index].maximum, width)
            }
        }
        return columns
    }

    /// Rounds each cell's content widths up to a layout unit before they are
    /// shared across columns. Glyph advances can lie between units.
    private func measureCell(_ cell: Box, basis: Double) -> TableColumn {
        let basis = cell.hasPercentagePadding ? 0 : basis
        let size = cellWidth(of: cell, basis: basis)
        var column = TableColumn()
        column.minimum = minimumContentWidth(of: cell, width: basis).layoutUnit(.up, scale: scale)
        switch size {
        case .length(let length):
            column.maximum = max(column.minimum, cell.clampWidth(length, in: basis))
            column.isConstrained = true
            return column
        case .percentage(let percentage): column.percentage = percentage
        case nil: break
        }
        let content = intrinsicContentWidth(
            of: cell,
            width: basis,
            percentagesAreAuto: true,
            maxContent: true
        )
        column.maximum = max(column.minimum, content.layoutUnit(.up, scale: scale))
        return column
    }

    /// The width that a cell asks for, with its padding and borders.
    private func cellWidth(of cell: Box, basis: Double) -> DimensionHint? {
        prepare(cell, width: cell.hasPercentagePadding ? 0 : basis)
        let size = cell.tableSize("width", basis: basis)
        guard case .length(let length) = size else { return size }
        return .length(cell.borderBoxLength(length, extra: cell.extras.width))
    }
}

extension TableColumn {
    fileprivate mutating func constrain(to width: Double, isMinimum: Bool) {
        maximum = max(maximum, width)
        if isMinimum { minimum = max(minimum, width) }
        isConstrained = true
    }
}
