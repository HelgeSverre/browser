import AppKit

/// One column of a `DataTable`.
public struct TableColumn: Hashable, Sendable {
    public enum Width: Hashable, Sendable {
        /// So many points, whatever the table's width.
        case fixed(CGFloat)
        /// A share of the room the fixed columns leave, by weight.
        case flexible(CGFloat)
    }

    public enum Alignment: Sendable, CaseIterable {
        case leading
        /// At the trailing edge, with digits of one width so that numbers line up.
        case trailing
    }

    public var title: String
    public var width: Width
    public var alignment: Alignment

    public init(_ title: String, width: Width = .flexible(1), alignment: Alignment = .leading) {
        self.title = title
        self.width = width
        self.alignment = alignment
    }
}

/// Two bars on a line that stands for a stretch of time: a lighter one for a wait and a solid one
/// after it. Each number is a share of the line, from 0 to 1.
public struct TimelineSpan: Hashable, Sendable {
    public var start, wait, load: Double

    public init(start: Double, wait: Double, load: Double) {
        self.start = start
        self.wait = wait
        self.load = load
    }
}

/// One cell of a row: a line of text, or the bars of a timeline. The text is shown exactly as
/// given and cut at the cell's end.
public struct TableCell: Hashable, Sendable {
    public enum Tone: Sendable, CaseIterable {
        /// The colour of the row, which follows its mark.
        case primary
        case secondary
        /// Secondary in a plain row, and the row's colour in a marked one.
        case status
    }

    public var text: String
    /// Quieter text right after the text, such as where a name is from.
    public var suffix: String?
    public var tone: Tone
    /// Set in the code face, a little smaller.
    public var isCode: Bool
    /// When set the cell draws these bars and no text.
    public var timeline: TimelineSpan?

    public init(_ text: String, suffix: String? = nil, tone: Tone = .secondary, isCode: Bool = false) {
        self.text = text
        self.suffix = suffix
        self.tone = tone
        self.isCode = isCode
    }

    public static func timeline(_ span: TimelineSpan) -> TableCell {
        var cell = TableCell("")
        cell.timeline = span
        return cell
    }

    /// The text with its suffix, as assistive technology reads the cell.
    public var spokenText: String { text + (suffix ?? "") }
}

/// One row of a `DataTable`.
public struct TableRow: Hashable {
    /// What a row is marked as. A marked row is drawn in that colour.
    public enum Mark: Sendable, CaseIterable {
        case none, error, warning
    }

    public var id: AnyHashable
    /// The name by which automation finds the row. A cell is `<identifier>.<column>`.
    public var identifier: String?
    public var mark: Mark
    /// One cell for each column of the table.
    public var cells: [TableCell]
    /// What assistive technology reads for the row as a whole.
    public var label: String

    public init(
        id: AnyHashable,
        identifier: String? = nil,
        mark: Mark = .none,
        cells: [TableCell],
        label: String
    ) {
        self.id = id
        self.identifier = identifier
        self.mark = mark
        self.cells = cells
        self.label = label
    }
}

public struct TableRowState: Hashable, Sendable {
    public var isSelected: Bool
    public var mark: TableRow.Mark

    public init(isSelected: Bool = false, mark: TableRow.Mark = .none) {
        self.isSelected = isSelected
        self.mark = mark
    }
}

public struct TableRowAppearance: Hashable, Sendable {
    /// The tint of the whole row, drawn over the table's fill.
    public let fill: RGBA
    public let ink, secondary, tertiary, status: RGBA
    /// The bars of a timeline: the wait and what follows it.
    public let wait, load: RGBA
    public let rule: RGBA

    public func ink(of tone: TableCell.Tone) -> RGBA {
        switch tone {
        case .primary: ink
        case .secondary: secondary
        case .status: status
        }
    }
}

public enum DataTableStyle {
    public static let padding = Space.x12
    /// Space between two columns.
    public static let gap = Space.x12
    public static let headerVertical = Space.x4
    public static let rowVertical: CGFloat = 3
    public static let lineHeight: CGFloat = 16
    public static let ruleHeight: CGFloat = 1
    public static let rowHeight = 2 * rowVertical + lineHeight + ruleHeight
    public static let headerHeight = 2 * headerVertical + lineHeight + ruleHeight
    public static let text = TextStyle.label
    public static var headerFont: NSFont { NSFont.systemFont(ofSize: 11, weight: .semibold) }
    public static var codeFont: NSFont { NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular) }
    /// The face of a column at the trailing edge: digits all take the same width.
    public static var numberFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: text.size, weight: text.weight)
    }
    public static let barHeight: CGFloat = 6
    public static let barRadius: CGFloat = 2
    /// The least a timeline's solid bar is wide, so that the shortest stretch still shows.
    public static let minimumBar: CGFloat = 2
    /// How much of the wait bar's colour shows, `66` of 255.
    public static let waitAlpha = Double(0x66) / 255

    /// How much of the accent tints a selected row.
    public static func selectionAlpha(_ scheme: Scheme) -> Double {
        Double(scheme == .dark ? 0x2E : 0x1F) / 255
    }

    /// The fill of the table behind its rows.
    public static func fill(_ theme: Theme) -> RGBA { theme.palette.page }
    public static func headerInk(_ theme: Theme) -> RGBA { theme.palette.text3 }

    public static func resolve(_ state: TableRowState, _ theme: Theme) -> TableRowAppearance {
        let palette = theme.palette
        let marked: RGBA? =
            switch state.mark {
            case .none: nil
            case .error: palette.error
            case .warning: palette.warning
            }
        let bar = marked ?? palette.accent
        return TableRowAppearance(
            fill: state.isSelected ? palette.accent.withAlpha(selectionAlpha(theme.scheme)) : .clear,
            ink: marked ?? palette.text,
            secondary: palette.text2,
            tertiary: palette.text3,
            status: marked ?? palette.text2,
            wait: bar.withAlpha(waitAlpha),
            load: bar,
            rule: palette.rule
        )
    }

    /// The width of each column in a table `width` wide: fixed columns take theirs, and the
    /// flexible ones share what is left inside the padding and between the gaps, by weight.
    public static func widths(of columns: [TableColumn], in width: CGFloat) -> [CGFloat] {
        let inner = max(0, width - 2 * padding - gap * CGFloat(max(0, columns.count - 1)))
        var fixed: CGFloat = 0
        var weights: CGFloat = 0
        for column in columns {
            switch column.width {
            case .fixed(let points): fixed += points
            case .flexible(let weight): weights += max(0, weight)
            }
        }
        let shared = max(0, inner - fixed)
        return columns.map { column in
            switch column.width {
            case .fixed(let points): points
            case .flexible(let weight): weights > 0 ? (shared * max(0, weight) / weights).rounded(.down) : 0
            }
        }
    }

    /// Where the bars of a timeline go in a cell `width` wide: the start and the width of each, in
    /// whole points. The solid bar is never narrower than `minimumBar` and never leaves the cell.
    public static func bars(of span: TimelineSpan, in width: CGFloat) -> (
        wait: Range<CGFloat>, load: Range<CGFloat>
    ) {
        func share(_ value: Double) -> CGFloat { (CGFloat(min(max(value, 0), 1)) * width).rounded() }
        let start = min(share(span.start), max(0, width - minimumBar))
        let waitEnd = min(max(start, share(span.start + span.wait)), max(start, width - minimumBar))
        let loadEnd = min(
            max(waitEnd + minimumBar, share(span.start + span.wait + span.load)),
            max(waitEnd, width)
        )
        return (start..<waitEnd, waitEnd..<loadEnd)
    }
}

/// A table of rows under a row of column names, of which one row can be selected. It scrolls like
/// a list when its rows need more height than it has.
public final class DataTable: KitView {
    public var columns: [TableColumn] {
        didSet { if columns != oldValue { rebuild() } }
    }

    public var rows: [TableRow] {
        didSet { if rows != oldValue { rebuild() } }
    }

    /// The selected row. Setting it tells no one; a press by the user does, through `onSelect`.
    public var selectedID: AnyHashable? {
        didSet {
            guard selectedID != oldValue else { return }
            markSelection()
        }
    }

    /// The name of the table, read by assistive technology.
    public var label: String

    /// Shown in the middle of the table while it has no rows.
    public var emptyTitle = "" {
        didSet {
            emptyLabel.text = emptyTitle
            needsLayout = true
        }
    }

    /// Called after the user selects another row.
    public var onSelect: ((AnyHashable) -> Void)?

    private let header = Header()
    private let headerRule = NSView()
    private let body: Body
    private let pane: ScrollPane
    private let emptyLabel = Label(style: .body)

    public init(columns: [TableColumn], rows: [TableRow] = [], label: String) {
        self.columns = columns
        self.rows = rows
        self.label = label
        let body = Body()
        self.body = body
        pane = ScrollPane(body)
        super.init(frame: .zero)
        clipsToBounds = true
        headerRule.wantsLayer = true
        emptyLabel.fontOverride = LogListStyle.emptyTitleFont
        emptyLabel.takesPointer = false
        emptyLabel.setAccessibilityElement(false)
        body.table = self
        for view in [pane, header, headerRule, emptyLabel] as [NSView] { addSubview(view) }
        rebuild()
    }

    public override var isFlipped: Bool { true }

    // MARK: Rows

    private func rebuild() {
        header.columns = columns
        var kept: [AnyHashable: Row] = [:]
        for row in body.rows { kept[row.row.id] = row }
        body.rows = rows.map { row in
            if let view = kept.removeValue(forKey: row.id) {
                view.set(row, columns: columns)
                return view
            }
            let view = Row(row, columns: columns)
            body.addSubview(view)
            return view
        }
        for view in kept.values { view.removeFromSuperview() }
        markSelection()
        emptyLabel.isHidden = !rows.isEmpty
        header.needsLayout = true
        body.needsLayout = true
        pane.contentChanged()
        needsLayout = true
        needsDisplay = true
    }

    private func markSelection() {
        for view in body.rows { view.isSelected = view.row.id == selectedID }
        needsDisplay = true
    }

    public func state(ofRow id: AnyHashable) -> TableRowState? {
        rows.first { $0.id == id }.map { TableRowState(isSelected: $0.id == selectedID, mark: $0.mark) }
    }

    /// Selects a row as the user would, telling the owner.
    public func select(_ id: AnyHashable) {
        guard id != selectedID, rows.contains(where: { $0.id == id }) else { return }
        selectedID = id
        reveal(id)
        onSelect?(id)
    }

    /// Scrolls no further than needed to show a row whole.
    public func reveal(_ id: AnyHashable) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        pane.reveal(top: CGFloat(index) * DataTableStyle.rowHeight, height: DataTableStyle.rowHeight)
    }

    /// Where a row is shown in the table's coordinates, which may lie outside its bounds.
    public func frame(ofRow id: AnyHashable) -> NSRect? {
        layoutSubtreeIfNeeded()
        return body.rows.first { $0.row.id == id }.map { convert($0.bounds, from: $0) }
    }

    /// Where a cell of a row is shown in the table's coordinates.
    public func frame(ofCell column: Int, inRow id: AnyHashable) -> NSRect? {
        layoutSubtreeIfNeeded()
        guard let row = body.rows.first(where: { $0.row.id == id }), row.cells.indices.contains(column)
        else { return nil }
        return convert(row.cells[column].bounds, from: row.cells[column])
    }

    /// Where the bars of a timeline cell are shown in the table's coordinates.
    public func timelineFrames(ofCell column: Int, inRow id: AnyHashable) -> (wait: NSRect, load: NSRect)? {
        layoutSubtreeIfNeeded()
        guard let row = body.rows.first(where: { $0.row.id == id }), row.cells.indices.contains(column),
            row.cells[column].cell.timeline != nil
        else { return nil }
        let cell = row.cells[column]
        cell.layoutSubtreeIfNeeded()
        return (convert(cell.waitBar.frame, from: cell), convert(cell.loadBar.frame, from: cell))
    }

    /// The width each column is shown at.
    public var columnWidths: [CGFloat] { DataTableStyle.widths(of: columns, in: bounds.width) }

    /// How far the rows are scrolled up, in points.
    public var scrollOffset: CGFloat {
        get { pane.scrollOffset }
        set { pane.scrollOffset = newValue }
    }

    public var isScrollable: Bool { pane.isScrollable }

    // MARK: Layout

    public override func layout() {
        super.layout()
        let style = DataTableStyle.self
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: style.headerHeight - style.ruleHeight)
        headerRule.frame = NSRect(x: 0, y: header.frame.maxY, width: bounds.width, height: style.ruleHeight)
        pane.frame = NSRect(
            x: 0,
            y: style.headerHeight,
            width: bounds.width,
            height: max(0, bounds.height - style.headerHeight)
        )
        let size = emptyLabel.fittingSize
        let width = min(size.width, max(0, bounds.width - 2 * style.padding))
        emptyLabel.frame = NSRect(
            x: ((bounds.width - width) / 2).rounded(),
            y: pane.frame.minY + ((pane.frame.height - size.height) / 2).rounded(),
            width: width,
            height: size.height
        )
    }

    // MARK: Pointer and keys

    public override var acceptsFirstResponder: Bool { true }

    public override func keyDown(with event: NSEvent) {
        let step: Int
        switch event.specialKey {
        case .downArrow: step = 1
        case .upArrow: step = -1
        default:
            super.keyDown(with: event)
            return
        }
        selectNeighbour(step)
    }

    /// Moves the selection one row down or up, or to the first row when there is none.
    public func selectNeighbour(_ step: Int) {
        guard !rows.isEmpty else { return }
        guard let current = rows.firstIndex(where: { $0.id == selectedID }) else {
            select(rows[step < 0 ? rows.count - 1 : 0].id)
            return
        }
        select(rows[min(max(current + step, 0), rows.count - 1)].id)
    }

    fileprivate func pressed(_ row: Row) {
        window?.makeFirstResponder(self)
        select(row.row.id)
    }

    // MARK: Look

    public override func refresh() {
        let theme = interfaceTheme
        layer?.backgroundColor = DataTableStyle.fill(theme).cgColor
        headerRule.layer?.backgroundColor = theme.palette.rule.cgColor
        header.ink = DataTableStyle.headerInk(theme)
        emptyLabel.ink = theme.palette.text2
        for view in body.rows {
            view.apply(
                DataTableStyle.resolve(TableRowState(isSelected: view.isSelected, mark: view.row.mark), theme)
            )
        }
    }

    // MARK: Accessibility

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .table }
    public override func accessibilityLabel() -> String? { label }

    /// What the empty table says in place of rows.
    public override func accessibilityHelp() -> String? {
        rows.isEmpty && !emptyTitle.isEmpty ? emptyTitle : nil
    }

    /// The column names, then every row from first to last, including rows scrolled out of view.
    public override func accessibilityChildren() -> [Any]? { [header] + body.rows }
    public override func accessibilityRows() -> [Any]? { body.rows }
    public override func accessibilitySelectedRows() -> [Any]? {
        body.rows.filter(\.isSelected)
    }
    public override func accessibilitySelectedChildren() -> [Any]? { body.rows.filter(\.isSelected) }

    public override func accessibilityVisibleRows() -> [Any]? {
        layoutSubtreeIfNeeded()
        let shown = pane.convert(pane.bounds, to: body)
        return body.rows.filter { $0.frame.intersects(shown) }
    }

    public override func accessibilityHeader() -> Any? { header }
    public override func accessibilityColumnHeaderUIElements() -> [Any]? { header.titles }
    public override func accessibilityRowCount() -> Int { rows.count }
    public override func accessibilityColumnCount() -> Int { columns.count }

    // MARK: Parts

    /// The names of the columns. To assistive technology it is a group of texts.
    final class Header: NSView {
        var columns: [TableColumn] = [] {
            didSet { if columns != oldValue { rebuild() } }
        }

        var ink: RGBA? {
            didSet { for title in titles { title.label.ink = ink } }
        }

        private(set) var titles: [Title] = []

        init() {
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func rebuild() {
            for title in titles { title.removeFromSuperview() }
            titles = columns.indices.map { index in
                let title = Title(columns[index], index: index)
                title.label.ink = ink
                addSubview(title)
                return title
            }
            needsLayout = true
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let style = DataTableStyle.self
            var x = style.padding
            for (title, width) in zip(titles, style.widths(of: columns, in: bounds.width)) {
                title.frame = NSRect(x: x, y: style.headerVertical, width: width, height: style.lineHeight)
                x += width + style.gap
            }
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .group }
        override func accessibilityLabel() -> String? { "Columns" }
        override func accessibilityChildren() -> [Any]? { titles }

        override func accessibilityIdentifier() -> String {
            superview?.automationIdentifier(suffix: "header") ?? ""
        }
    }

    /// The name of one column.
    final class Title: NSView {
        let label = Label(style: .caption)
        private let column: TableColumn
        private let index: Int

        init(_ column: TableColumn, index: Int) {
            self.column = column
            self.index = index
            super.init(frame: .zero)
            label.fontOverride = DataTableStyle.headerFont
            label.text = column.title
            label.takesPointer = false
            label.setAccessibilityElement(false)
            addSubview(label)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func layout() {
            super.layout()
            let width = min(label.textWidth, bounds.width)
            label.place(
                textX: column.alignment == .trailing ? bounds.width - width : 0,
                width: width,
                parentHeight: bounds.height
            )
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
        override func accessibilityLabel() -> String? { column.title }
        override func accessibilityValue() -> Any? { column.title }
        override func accessibilityChildren() -> [Any]? { [] }

        override func accessibilityIdentifier() -> String {
            superview?.superview?.automationIdentifier(suffix: "column.\(index)") ?? ""
        }
    }

    /// The rows, one under the other. It is as high as they need and takes the presses on them.
    final class Body: NSView, HeightForWidth {
        weak var table: DataTable?
        var rows: [Row] = []
        private var pressedID: AnyHashable?

        init() {
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }

        func height(forWidth width: CGFloat) -> CGFloat { CGFloat(rows.count) * DataTableStyle.rowHeight }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let height = DataTableStyle.rowHeight
            for (index, row) in rows.enumerated() {
                row.frame = NSRect(x: 0, y: CGFloat(index) * height, width: bounds.width, height: height)
            }
        }

        private func row(at point: NSPoint) -> Row? { rows.first { $0.frame.contains(point) } }

        // A press is kept here: passed on, it would reach the window's content and drag the window.
        override func mouseDown(with event: NSEvent) {
            pressedID = row(at: convert(event.locationInWindow, from: nil))?.row.id
        }

        override func mouseUp(with event: NSEvent) {
            defer { pressedID = nil }
            guard let row = row(at: convert(event.locationInWindow, from: nil)), row.row.id == pressedID
            else { return }
            table?.pressed(row)
        }
    }

    /// One row: a cell for each column, and the rule under them.
    final class Row: NSView {
        private(set) var row: TableRow
        private var columns: [TableColumn]
        private(set) var cells: [Cell] = []
        private let rule = NSView()
        private var look: TableRowAppearance?

        var isSelected = false

        init(_ row: TableRow, columns: [TableColumn]) {
            self.row = row
            self.columns = columns
            super.init(frame: .zero)
            wantsLayer = true
            rule.wantsLayer = true
            addSubview(rule)
            configure()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func set(_ row: TableRow, columns: [TableColumn]) {
            guard row != self.row || columns != self.columns else { return }
            self.row = row
            self.columns = columns
            configure()
        }

        private func configure() {
            let count = min(columns.count, row.cells.count)
            while cells.count > count { cells.removeLast().removeFromSuperview() }
            while cells.count < count {
                let cell = Cell(index: cells.count)
                addSubview(cell)
                cells.append(cell)
            }
            for (index, cell) in cells.enumerated() {
                cell.set(row.cells[index], column: columns[index])
            }
            if let look { apply(look, force: true) }
            needsLayout = true
        }

        func apply(_ appearance: TableRowAppearance, force: Bool = false) {
            layer?.backgroundColor = appearance.fill.cgColor
            rule.layer?.backgroundColor = appearance.rule.cgColor
            guard force || appearance != look else { return }
            look = appearance
            for cell in cells { cell.apply(appearance) }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let style = DataTableStyle.self
            var x = style.padding
            for (cell, width) in zip(cells, style.widths(of: columns, in: bounds.width)) {
                cell.frame = NSRect(x: x, y: style.rowVertical, width: width, height: style.lineHeight)
                x += width + style.gap
            }
            rule.frame = NSRect(
                x: 0,
                y: bounds.height - style.ruleHeight,
                width: bounds.width,
                height: style.ruleHeight
            )
        }

        private var table: DataTable? { (superview as? Body)?.table }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .row }
        override func accessibilityLabel() -> String? { row.label }
        override func accessibilityIdentifier() -> String { row.identifier ?? "" }
        override func isAccessibilitySelected() -> Bool { isSelected }
        override func isAccessibilityEnabled() -> Bool { true }
        override func accessibilityIndex() -> Int { table?.rows.firstIndex { $0.id == row.id } ?? 0 }

        /// The cells that hold text. The bars of a timeline are decoration.
        override func accessibilityChildren() -> [Any]? { cells.filter { $0.cell.timeline == nil } }

        override func accessibilityPerformPress() -> Bool {
            guard let table else { return false }
            table.select(row.id)
            return true
        }
    }

    /// One cell: a line of text, or the two bars of a timeline.
    final class Cell: NSView {
        private(set) var cell = TableCell("")
        private var column = TableColumn("")
        private let index: Int
        private let text = CellText()
        let waitBar = NSView()
        let loadBar = NSView()
        private var look: TableRowAppearance?

        init(index: Int) {
            self.index = index
            super.init(frame: .zero)
            for bar in [waitBar, loadBar] {
                bar.wantsLayer = true
                bar.layer?.cornerRadius = DataTableStyle.barRadius
                bar.setAccessibilityElement(false)
            }
            for view in [text, waitBar, loadBar] as [NSView] { addSubview(view) }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }

        func set(_ cell: TableCell, column: TableColumn) {
            guard cell != self.cell || column != self.column else { return }
            self.cell = cell
            self.column = column
            text.isHidden = cell.timeline != nil
            waitBar.isHidden = cell.timeline == nil
            loadBar.isHidden = cell.timeline == nil
            if let look { write(look) }
            needsLayout = true
        }

        func apply(_ appearance: TableRowAppearance) {
            look = appearance
            waitBar.layer?.backgroundColor = appearance.wait.cgColor
            loadBar.layer?.backgroundColor = appearance.load.cgColor
            write(appearance)
        }

        private func write(_ appearance: TableRowAppearance) {
            guard cell.timeline == nil else { return }
            let font =
                cell.isCode
                ? DataTableStyle.codeFont
                : column.alignment == .trailing ? DataTableStyle.numberFont : DataTableStyle.text.font
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.alignment = column.alignment == .trailing ? .right : .left
            func piece(_ string: String, _ ink: RGBA) -> NSAttributedString {
                NSAttributedString(
                    string: string,
                    attributes: [.font: font, .foregroundColor: ink.nsColor, .paragraphStyle: paragraph]
                )
            }
            let string = NSMutableAttributedString(
                attributedString: piece(cell.text, appearance.ink(of: cell.tone))
            )
            if let suffix = cell.suffix { string.append(piece(suffix, appearance.tertiary)) }
            text.font = font
            text.attributedStringValue = string
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let style = DataTableStyle.self
            if let span = cell.timeline {
                let bars = style.bars(of: span, in: bounds.width)
                let y = ((bounds.height - style.barHeight) / 2).rounded()
                waitBar.frame = NSRect(
                    x: bars.wait.lowerBound,
                    y: y,
                    width: bars.wait.upperBound - bars.wait.lowerBound,
                    height: style.barHeight
                )
                loadBar.frame = NSRect(
                    x: bars.load.lowerBound,
                    y: y,
                    width: bars.load.upperBound - bars.load.lowerBound,
                    height: style.barHeight
                )
            } else {
                let height = ceil(text.cell?.cellSize.height ?? style.lineHeight)
                text.frame = NSRect(
                    x: -Label.inset,
                    y: ((bounds.height - height) / 2).rounded(.down),
                    width: bounds.width + 2 * Label.inset,
                    height: height
                )
            }
        }

        override func isAccessibilityElement() -> Bool { cell.timeline == nil }
        override func accessibilityRole() -> NSAccessibility.Role? { .cell }
        override func accessibilityLabel() -> String? { column.title }
        override func accessibilityValue() -> Any? { cell.spokenText }
        override func accessibilityChildren() -> [Any]? { [] }

        override func accessibilityIdentifier() -> String {
            (superview as? Row)?.row.identifier.map { "\($0).\(index)" } ?? ""
        }
    }
}

/// One line of text in several colours that is cut at its end. It takes no pointer events and is
/// not an accessibility element; the view that owns it speaks for it.
final class CellText: NSTextField {
    init() {
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBezeled = false
        isBordered = false
        drawsBackground = false
        allowsEditingTextAttributes = false
        maximumNumberOfLines = 1
        cell?.usesSingleLineMode = true
        cell?.lineBreakMode = .byTruncatingTail
        setAccessibilityElement(false)
        cell?.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
