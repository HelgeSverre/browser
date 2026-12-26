import CSS
import CoreGraphics
import Foundation
import Graphics

/// CSS 2.2 §17.6.2. The cells, tracks and the table share the lines of the grid. Each stretch of a
/// line between two crossings shows only the border that wins there.
final class CollapsedBorders {
    fileprivate enum Style: Int {
        // In the order in which equally wide borders win.
        case none, inset, groove, outset, ridge, dotted, dashed, solid, double, hidden

        init(_ name: String) {
            switch name {
            case "inset": self = .inset
            case "groove": self = .groove
            case "outset": self = .outset
            case "ridge": self = .ridge
            case "dotted": self = .dotted
            case "dashed": self = .dashed
            case "solid": self = .solid
            case "double": self = .double
            case "hidden": self = .hidden
            default: self = .none
            }
        }

        var pattern: BorderPattern? {
            switch self {
            case .dotted: .dotted
            case .dashed: .dashed
            default: nil
            }
        }
    }

    fileprivate struct Edge {
        var width = 0.0
        var style = Style.none
        var side = ""
        /// The box that sets the color. The table itself is nil, so that it does not keep itself alive.
        var source: Box?

        var isVisible: Bool { width > 0 }

        /// Equal borders keep the first one, so callers add cells first and the table last.
        mutating func merge(_ other: Edge) {
            guard style != .hidden else { return }
            if other.style == .hidden || other.width > width
                || other.width == width && other.style.rawValue > style.rawValue
            {
                self = other
            }
        }

        func beats(_ other: Edge) -> Bool {
            width != other.width ? width > other.width : style.rawValue > other.style.rawValue
        }

        static func stronger(_ first: Edge, _ second: Edge) -> Edge { second.beats(first) ? second : first }

        func color(table: Box) -> Color {
            let box = source ?? table
            return parseColor(box["border-\(side)-color"]) ?? box.color
        }

        func matches(_ other: Edge, table: Box) -> Bool {
            guard width == other.width, style == other.style else { return false }
            return source === other.source && side == other.side
                || color(table: table) == other.color(table: table)
        }
    }

    private struct Sides {
        var top = Edge()
        var right = Edge()
        var bottom = Edge()
        var left = Edge()

        init() {}

        init(of box: Box, isTable: Bool = false, scale: Double) {
            func edge(_ side: String) -> Edge {
                let key = "border-\(side)-style"
                guard let name = box.style[key], !name.isEmpty, name != "none" else { return Edge() }
                let style = Style(name.lowercased())
                guard style != .none else { return Edge() }
                let width = box.borderWidth(styleKey: key, widthKey: "border-\(side)-width", scale: scale)
                return Edge(width: width, style: style, side: side, source: isTable ? nil : box)
            }
            top = edge("top")
            right = edge("right")
            bottom = edge("bottom")
            left = edge("left")
        }
    }

    private let rowCount: Int
    private let columnCount: Int
    private let rowPositions: [Int]
    private let columnPositions: [Int]
    private let hasVisibleTracks: Bool
    /// The edges on the line above each row, then the one below the last row, column by column.
    private var horizontal: [Edge]
    /// The edges on the line before each column, then the one after the last column, row by row.
    private var vertical: [Edge]
    /// The table's own borders are the outer halves of its widest edges.
    private(set) var outer = Edges()
    /// How far a border can reach past the line that it is centered on.
    private var outset = 0.0
    /// Where layout placed the lines in the table's content box.
    var columnLines: [Double] = []
    var rowLines: [Double] = []

    init(grid: TableGrid, table: Box, scale: Double) {
        let collapsedRows = grid.rows.map(\.isCollapsed)
        let collapsedColumns = (0..<grid.columnCount).map {
            $0 < grid.columns.count && grid.columns[$0].isCollapsed
        }
        var rowPositions = [0]
        rowPositions.reserveCapacity(collapsedRows.count + 1)
        for collapsed in collapsedRows {
            rowPositions.append(rowPositions[rowPositions.count - 1] + (collapsed ? 0 : 1))
        }
        var columnPositions = [0]
        columnPositions.reserveCapacity(collapsedColumns.count + 1)
        for collapsed in collapsedColumns {
            columnPositions.append(columnPositions[columnPositions.count - 1] + (collapsed ? 0 : 1))
        }
        self.rowPositions = rowPositions
        self.columnPositions = columnPositions
        let visibleRowIndices = collapsedRows.indices.filter { !collapsedRows[$0] }
        let visibleColumnIndices = collapsedColumns.indices.filter { !collapsedColumns[$0] }
        let rowCount = visibleRowIndices.count
        let columnCount = visibleColumnIndices.count
        self.rowCount = rowCount
        self.columnCount = columnCount
        horizontal = Array(repeating: Edge(), count: (rowCount + 1) * columnCount)
        vertical = Array(repeating: Edge(), count: rowCount * (columnCount + 1))
        hasVisibleTracks = rowCount > 0 && columnCount > 0
        guard hasVisibleTracks else { return }

        // Project cells and tracks onto visible rows/columns so collapsed tracks neither create
        // coincident grid lines nor leak borders into conflict resolution or table outer edges.
        var owners = Array(repeating: -1, count: rowCount * columnCount)
        for (index, slot) in grid.slots.enumerated() {
            let rows = rowPositions[slot.rows.lowerBound]..<rowPositions[slot.rows.upperBound]
            let columns = columnPositions[slot.columns.lowerBound]..<columnPositions[slot.columns.upperBound]
            guard !rows.isEmpty, !columns.isEmpty else { continue }
            for row in rows {
                for column in columns { owners[row * columnCount + column] = index }
            }
        }
        let visibleRows: [TableGrid.Track?] = visibleRowIndices.map { grid.rows[$0] }
        let visibleColumns: [TableGrid.Track?] = visibleColumnIndices.map {
            $0 < grid.columns.count ? grid.columns[$0] : nil
        }
        func sides(of tracks: [TableGrid.Track?]) -> (boxes: [Sides], groups: [Sides?]) {
            var boxes: [Sides] = []
            var groups: [Sides?] = []
            for (index, track) in tracks.enumerated() {
                let previous = index > 0 ? tracks[index - 1] : nil
                guard let track else {
                    boxes.append(Sides())
                    groups.append(nil)
                    continue
                }
                boxes.append(
                    previous?.box === track.box ? boxes[index - 1] : Sides(of: track.box, scale: scale)
                )
                groups.append(
                    previous != nil && previous?.group === track.group
                        ? groups[index - 1] : track.group.map { Sides(of: $0, scale: scale) }
                )
            }
            return (boxes, groups)
        }
        let cells = grid.slots.map { Sides(of: $0.cell, scale: scale) }
        let rows = sides(of: visibleRows)
        let columns = sides(of: visibleColumns)
        let whole = Sides(of: table, isTable: true, scale: scale)

        /// Adds the borders that two neighboring tracks and their groups put on the line between them.
        func merge(
            _ sides: (boxes: [Sides], groups: [Sides?]),
            of tracks: [TableGrid.Track?],
            at line: Int,
            _ end: KeyPath<Sides, Edge>,
            _ start: KeyPath<Sides, Edge>,
            into edge: inout Edge
        ) {
            let before = line > 0 && line <= tracks.count ? line - 1 : nil
            let after = line < tracks.count ? line : nil
            // A column group without columns covers several tracks, with one border around them all.
            if let before, let after, let first = tracks[before], let second = tracks[after],
                first.box === second.box, first.box.displayKind == .tableColumnGroup
            {
                return
            }
            if let before { edge.merge(sides.boxes[before][keyPath: end]) }
            if let after { edge.merge(sides.boxes[after][keyPath: start]) }
            if let before, let after, tracks[before]?.group === tracks[after]?.group { return }
            if let before, let group = sides.groups[before] { edge.merge(group[keyPath: end]) }
            if let after, let group = sides.groups[after] { edge.merge(group[keyPath: start]) }
        }

        var widest = Edges()
        for line in 0...rowCount {
            for column in 0..<columnCount {
                let above = line > 0 ? owners[(line - 1) * columnCount + column] : -1
                let below = line < rowCount ? owners[line * columnCount + column] : -1
                if above >= 0, above == below { continue }
                var edge = Edge()
                if above >= 0 { edge.merge(cells[above].bottom) }
                if below >= 0 { edge.merge(cells[below].top) }
                merge(rows, of: visibleRows, at: line, \.bottom, \.top, into: &edge)
                if line == 0 || line == rowCount {
                    let side: KeyPath<Sides, Edge> = line == 0 ? \.top : \.bottom
                    edge.merge(columns.boxes[column][keyPath: side])
                    if let group = columns.groups[column] { edge.merge(group[keyPath: side]) }
                    edge.merge(whole[keyPath: side])
                }
                horizontal[line * columnCount + column] = edge
                if line == 0 { widest.top = max(widest.top, edge.width) }
                if line == rowCount { widest.bottom = max(widest.bottom, edge.width) }
            }
        }
        for row in 0..<rowCount {
            for line in 0...columnCount {
                let before = line > 0 ? owners[row * columnCount + line - 1] : -1
                let after = line < columnCount ? owners[row * columnCount + line] : -1
                if before >= 0, before == after { continue }
                var edge = Edge()
                if before >= 0 { edge.merge(cells[before].right) }
                if after >= 0 { edge.merge(cells[after].left) }
                let side: KeyPath<Sides, Edge> = line == 0 ? \.left : \.right
                let isOuter = line == 0 || line == columnCount
                if isOuter {
                    edge.merge(rows.boxes[row][keyPath: side])
                    if let group = rows.groups[row] { edge.merge(group[keyPath: side]) }
                }
                merge(columns, of: visibleColumns, at: line, \.right, \.left, into: &edge)
                if isOuter { edge.merge(whole[keyPath: side]) }
                vertical[row * (columnCount + 1) + line] = edge
                if line == 0 { widest.left = max(widest.left, edge.width) }
                if line == columnCount { widest.right = max(widest.right, edge.width) }
            }
        }
        outset = (horizontal + vertical).reduce(0) { max($0, $1.width) } / 2 + 1
        outer = Edges(
            top: widest.top / 2,
            right: widest.right / 2,
            bottom: widest.bottom / 2,
            left: widest.left / 2
        )
    }

    /// A cell keeps half of the widest edge along each of its sides.
    func edges(of slot: TableGrid.Slot) -> Edges {
        guard hasVisibleTracks else { return Edges() }
        let rows = rowPositions[slot.rows.lowerBound]..<rowPositions[slot.rows.upperBound]
        let columns = columnPositions[slot.columns.lowerBound]..<columnPositions[slot.columns.upperBound]
        guard !rows.isEmpty, !columns.isEmpty else { return Edges() }
        func widest(_ edges: some Sequence<Edge>) -> Double { edges.reduce(0) { max($0, $1.width) } / 2 }
        func line(_ index: Int) -> ArraySlice<Edge> {
            let start = index * columnCount
            return horizontal[(start + columns.lowerBound)..<(start + columns.upperBound)]
        }
        func column(_ index: Int) -> some Sequence<Edge> {
            rows.lazy.map { self.vertical[$0 * (self.columnCount + 1) + index] }
        }
        return Edges(
            top: widest(line(rows.lowerBound)),
            right: widest(column(columns.upperBound)),
            bottom: widest(line(rows.upperBound)),
            left: widest(column(columns.lowerBound))
        )
    }

    /// The edges that meet where two lines cross.
    private func crossing(row: Int, column: Int) -> (left: Edge, right: Edge, above: Edge, below: Edge) {
        (
            column > 0 ? horizontal[row * columnCount + column - 1] : Edge(),
            column < columnCount ? horizontal[row * columnCount + column] : Edge(),
            row > 0 ? vertical[(row - 1) * (columnCount + 1) + column] : Edge(),
            row < rowCount ? vertical[row * (columnCount + 1) + column] : Edge()
        )
    }

    /// One line of the grid, with the edges along it.
    private struct Line {
        let isHorizontal: Bool
        let center: Double
        /// Where the crossing lines are, and so where the edges start and end.
        let positions: [Double]
        let edge: (Int) -> Edge
        let crossing: (Int) -> (before: Edge, after: Edge, across: Edge)
    }

    /// Paints every visible stretch of the grid lines once, centered on its line.
    func paint(
        at origin: CGPoint,
        in space: PaintSpace,
        viewport: CGRect,
        scale: Double,
        table: Box,
        commands: inout [DrawCommand]
    ) {
        guard !table.isHidden, hasVisibleTracks, rowLines.count == rowCount + 1,
            columnLines.count == columnCount + 1
        else {
            return
        }
        func paint(_ line: Line) {
            self.paint(
                line,
                at: origin,
                in: space,
                viewport: viewport,
                scale: scale,
                table: table,
                commands: &commands
            )
        }
        for row in rowLines.indices {
            let line = Line(
                isHorizontal: true,
                center: rowLines[row],
                positions: columnLines,
                edge: { self.horizontal[row * self.columnCount + $0] },
                crossing: {
                    let edges = self.crossing(row: row, column: $0)
                    return (edges.left, edges.right, Edge.stronger(edges.above, edges.below))
                }
            )
            paint(line)
        }
        for column in columnLines.indices {
            let line = Line(
                isHorizontal: false,
                center: columnLines[column],
                positions: rowLines,
                edge: { self.vertical[$0 * (self.columnCount + 1) + column] },
                crossing: {
                    let edges = self.crossing(row: $0, column: column)
                    return (edges.above, edges.below, Edge.stronger(edges.left, edges.right))
                }
            )
            paint(line)
        }
    }

    private func paint(
        _ line: Line,
        at origin: CGPoint,
        in space: PaintSpace,
        viewport: CGRect,
        scale: Double,
        table: Box,
        commands: inout [DrawCommand]
    ) {
        let positions = line.positions
        let start = space.map(CGRect(origin: origin, size: .zero)).origin
        let visible =
            line.isHorizontal
            ? (viewport.minX - start.x)...(viewport.maxX - start.x)
            : (viewport.minY - start.y)...(viewport.maxY - start.y)

        /// How far the edges before and after a crossing reach past its center, and whether they are
        /// one stretch. The strongest border covers the whole crossing. CSS leaves that choice open.
        func reach(at index: Int) -> (before: Double, after: Double, isJoined: Bool) {
            let (before, after, across) = line.crossing(index)
            let half = across.width / 2
            let along = Edge.stronger(before, after)
            // Vertical lines cover their crossings with equally strong horizontal ones, except that
            // dots and dashes of both start in the same corner.
            let covers =
                line.isHorizontal && along.style.pattern == nil
                ? along.beats(across) : !across.beats(along)
            guard covers else {
                return (-half, -half, false)
            }
            if before.isVisible, after.isVisible, before.matches(after, table: table) {
                return (half, half, true)
            }
            return after.beats(before) ? (-half, half, false) : (half, -half, false)
        }

        var index = 0
        while index < positions.count - 1 {
            let first = line.edge(index)
            let pattern = first.style.pattern
            // A solid line can start and end anywhere outside the viewport. A pattern depends on
            // where the whole stretch does.
            let isSolid = pattern == nil
            guard first.isVisible,
                !isSolid
                    || positions[index + 1] + outset >= visible.lowerBound
                        && positions[index] - outset <= visible.upperBound
            else {
                index += 1
                continue
            }
            let from = positions[index] - reach(at: index).after
            var end = reach(at: index + 1)
            index += 1
            while end.isJoined, index < positions.count - 1,
                !isSolid || positions[index] <= visible.upperBound + outset
            {
                index += 1
                end = reach(at: index)
            }
            let to = positions[index] + end.before
            let color = first.color(table: table)
            guard to > from, color.w > 0 else { continue }
            let width = first.width
            let strip =
                line.isHorizontal
                ? CGRect(x: from, y: line.center - width / 2, width: to - from, height: width)
                : CGRect(x: line.center - width / 2, y: from, width: width, height: to - from)
            Self.appendCollapsedBorder(
                space.snapped(strip.offsetBy(dx: origin.x, dy: origin.y)),
                style: first.style,
                color: color,
                isHorizontal: line.isHorizontal,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
        }
    }

    private static func appendCollapsedBorder(
        _ strip: CGRect,
        style: Style,
        color: Color,
        isHorizontal: Bool,
        viewport: CGRect,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
        guard !strip.isEmpty, strip.minX.isFinite, strip.minY.isFinite,
            strip.width.isFinite, strip.height.isFinite, !strip.intersection(viewport).isEmpty
        else { return }
        let startEdge: CGRectEdge = isHorizontal ? .minYEdge : .minXEdge
        let endEdge: CGRectEdge = isHorizontal ? .maxYEdge : .maxXEdge
        let thickness = isHorizontal ? strip.height : strip.width
        let safeScale = scale.isFinite && scale > 0 ? scale : 1

        switch style {
        case .double where thickness * safeScale >= 3:
            let band = min(thickness / 2, max(1, floor(thickness * safeScale / 3)) / safeScale)
            let firstStrip = strip.divided(atDistance: band, from: startEdge).slice
            let secondStrip = strip.divided(atDistance: band, from: endEdge).slice
            if !firstStrip.isEmpty, !firstStrip.intersection(viewport).isEmpty {
                commands.append(.fill(firstStrip, color, radius: 0))
            }
            if !secondStrip.isEmpty, !secondStrip.intersection(viewport).isEmpty {
                commands.append(.fill(secondStrip, color, radius: 0))
            }

        case .groove, .outset, .ridge, .inset:
            // CSS 2.2 §17.6.3 / CSS Backgrounds 3 §4.2: in the collapsing border model,
            // `inset` renders as `ridge` and `outset` renders as `groove`.
            let shades = borderShades(for: color)
            let isGroove = style == .groove || style == .outset
            let startColor = isGroove ? shades.dark : shades.light
            let endColor = isGroove ? shades.light : shades.dark
            let firstWidth = min(thickness, max(0, (thickness * safeScale / 2).rounded() / safeScale))
            let split = strip.divided(atDistance: firstWidth, from: startEdge)
            if !split.slice.isEmpty, !split.slice.intersection(viewport).isEmpty {
                commands.append(.fill(split.slice, startColor, radius: 0))
            }
            if !split.remainder.isEmpty, !split.remainder.intersection(viewport).isEmpty {
                commands.append(.fill(split.remainder, endColor, radius: 0))
            }

        default:
            commands.appendBorder(
                strip,
                color: color,
                pattern: style.pattern,
                isHorizontal: isHorizontal,
                viewport: viewport,
                scale: safeScale
            )
        }
    }
}
