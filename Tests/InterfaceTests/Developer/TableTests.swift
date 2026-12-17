import AppKit
import Testing

@testable import Interface

@Suite("Table and pane styles resolve every state")
struct TableStyleTests {
    @Test(arguments: StyleTests.themes)
    func aRowIsTintedWhenSelectedAndColouredByItsMark(theme: Theme) {
        let palette = theme.palette
        let marks: [TableRow.Mark: RGBA?] = [.none: nil, .error: palette.error, .warning: palette.warning]
        for mark in TableRow.Mark.allCases {
            for selected in [false, true] {
                let look = DataTableStyle.resolve(TableRowState(isSelected: selected, mark: mark), theme)
                let marked = marks[mark] ?? nil
                let alpha = Double(theme.scheme == .dark ? 0x2E : 0x1F) / 255
                #expect(look.fill == (selected ? palette.accent.withAlpha(alpha) : .clear))
                #expect(look.ink == marked ?? palette.text)
                // Only the name and the status follow the mark; the other cells stay quiet.
                #expect(look.status == marked ?? palette.text2)
                #expect(look.secondary == palette.text2 && look.tertiary == palette.text3)
                #expect(look.load == marked ?? palette.accent)
                #expect(look.wait == (marked ?? palette.accent).withAlpha(Double(0x66) / 255))
                #expect(look.rule == palette.rule)
                #expect(look.ink(of: .primary) == look.ink && look.ink(of: .status) == look.status)
                #expect(look.ink(of: .secondary) == palette.text2)
            }
        }
    }

    @Test func columnsTakeTheirFixedWidthsAndShareTheRestByWeight() {
        let columns = [
            TableColumn("Name", width: .flexible(2.2)), TableColumn("Status", width: .fixed(56)),
            TableColumn("Kind", width: .fixed(76)), TableColumn("Started by", width: .flexible(1)),
            TableColumn("Size", width: .fixed(60), alignment: .trailing),
            TableColumn("Time", width: .fixed(56), alignment: .trailing),
            TableColumn("Timeline", width: .flexible(2.2)),
        ]
        // 1024 less the padding, six gaps and the fixed columns leaves 680 for 5.4 shares.
        let shared: CGFloat = 1024 - 24 - 72 - 248
        #expect(
            DataTableStyle.widths(of: columns, in: 1024) == [
                (shared * 2.2 / 5.4).rounded(.down), 56, 76, (shared / 5.4).rounded(.down), 60, 56,
                (shared * 2.2 / 5.4).rounded(.down),
            ]
        )
        // One flexible column takes everything inside the padding.
        #expect(DataTableStyle.widths(of: [TableColumn("Name")], in: 280) == [256])
        // With no room left the flexible columns have none, and nothing is negative.
        #expect(DataTableStyle.widths(of: columns, in: 200) == [0, 56, 76, 0, 60, 56, 0])
        #expect(DataTableStyle.widths(of: [], in: 100).isEmpty)
        #expect(DataTableStyle.rowHeight == 23 && DataTableStyle.headerHeight == 25)
    }

    @Test(
        arguments: [
            // Start, wait, load as shares of 200 points; then the bars in points.
            (0.0, 0.5, 0.25, 0.0, 100.0, 150.0), (0.25, 0.0, 0.0, 50, 50, 52),
            (0.5, 0.25, 0.0, 100, 150, 152),
            // Nothing leaves the cell, and the solid bar keeps its least width at the end.
            (1.0, 0.0, 0.0, 198, 198, 200), (0.9, 0.5, 0.5, 180, 198, 200), (-1, 0, 2, 0, 0, 200),
        ] as [(Double, Double, Double, Double, Double, Double)]
    )
    func timelineBarsFollowTheirSharesAndStayInsideTheCell(
        start: Double,
        wait: Double,
        load: Double,
        from: Double,
        middle: Double,
        end: Double
    ) {
        let bars = DataTableStyle.bars(of: TimelineSpan(start: start, wait: wait, load: load), in: 200)
        #expect(bars.wait == CGFloat(from)..<CGFloat(middle))
        #expect(bars.load == CGFloat(middle)..<CGFloat(end))
    }

    @Test(arguments: StyleTests.themes)
    func aPhaseIsColouredByWhatItStandsForAndQuietWhenItDidNotHappen(theme: Theme) {
        let palette = theme.palette
        func look(_ tone: Phase.Tone, skipped: Bool = false) -> PhaseAppearance {
            PhaseBarsStyle.resolve(
                Phase("Part", start: 0, length: 0.5, tone: tone, trailing: "", isSkipped: skipped),
                theme
            )
        }
        #expect(look(.neutral) == PhaseAppearance(ink: palette.text, track: palette.rule, bar: palette.text3))
        #expect(look(.light).bar == palette.accent.withAlpha(Double(0x66) / 255))
        #expect(look(.solid).bar == palette.accent)
        for tone in Phase.Tone.allCases {
            #expect(
                look(tone, skipped: true)
                    == PhaseAppearance(ink: palette.text3, track: palette.rule, bar: .clear)
            )
        }
    }

    @Test func aPhaseBarKeepsALeastWidthAndASkippedOneHasNone() {
        func bar(_ start: Double, _ length: Double, skipped: Bool = false) -> Range<CGFloat> {
            PhaseBarsStyle.bar(
                of: Phase("Part", start: start, length: length, trailing: "", isSkipped: skipped),
                in: 300
            )
        }
        #expect(bar(0, 0.5) == 0..<150)
        #expect(bar(0.5, 0.25) == 150..<225)
        // Two hundredths of the track at least, and never past its end.
        #expect(bar(0.5, 0) == 150..<156)
        #expect(bar(1, 0.001) == 294..<300)
        #expect(bar(0.5, 0.5, skipped: true) == 150..<150)
        // Seven rows of 18 with six gaps of 6.
        #expect(PhaseBarsStyle.height(forRows: 7) == 162)
        #expect(PhaseBarsStyle.height(forRows: 0) == 0)
    }

    @Test(arguments: StyleTests.themes)
    func compactCheckboxStates(theme: Theme) {
        let palette = theme.palette
        func look(on: Bool, _ interaction: InteractionOverride = []) -> MarkAppearance {
            CompactCheckboxStyle.resolve(ToggleState(isOn: on, interaction: interaction), theme)
        }
        #expect(
            look(on: true)
                == MarkAppearance(
                    fill: palette.accent,
                    mark: palette.page,
                    ink: palette.text2,
                    outline: nil,
                    glow: nil
                )
        )
        #expect(
            look(on: false)
                == MarkAppearance(
                    fill: .clear,
                    mark: .clear,
                    ink: palette.text2,
                    outline: palette.text3,
                    glow: nil
                )
        )
        for interaction in interactions {
            for on in [false, true] {
                let look = look(on: on, interaction)
                if interaction.contains(.disabled) {
                    #expect(look.ink == palette.disabled && look.glow == nil)
                    #expect(look.fill == (on ? palette.disabled : .clear))
                    #expect(look.outline == (on ? nil : palette.disabled))
                    continue
                }
                let active = !interaction.isDisjoint(with: [.hovered, .pressed])
                #expect(look.ink == (active ? palette.text : palette.text2))
                #expect(look.glow == (interaction.contains(.focused) ? palette.glow : nil))
                #expect((look.outline == nil) == on)
                if !on { #expect(look.outline == (active ? palette.text2 : palette.text3)) }
            }
        }
        #expect(look(on: true, .hovered).fill == palette.accent.mixed(with: palette.text, amount: 0.08))
        #expect(look(on: true, .pressed).fill == palette.accent.mixed(with: palette.text, amount: 0.16))
    }

    @Test(arguments: StyleTests.themes)
    func aValueIsPrimaryTextUnlessItIsMarked(theme: Theme) {
        let palette = theme.palette
        let look = KeyValueListStyle.resolve(theme)
        #expect(look.heading == palette.text3 && look.key == palette.text2)
        #expect(look.ink(of: .primary) == palette.text)
        #expect(look.ink(of: .error) == palette.error && look.ink(of: .warning) == palette.warning)
        #expect(CodeViewStyle.resolve(theme) == CodeViewAppearance(ink: palette.text, number: palette.text3))
    }

    @MainActor @Test func pillSizesAreTabsOrChoicesAndTheSmallestIsLower() {
        typealias Size = PillBar.Size
        #expect(Size.allCases.map(\.isTabs) == [true, false, true, false])
        #expect(Size.allCases.map(\.height) == [24, 24, 24, 19])
        #expect(Size.allCases.map(\.padding) == [10, 8, 10, 8])
        #expect(Size.allCases.map(\.gap) == [4, 2, 2, 2])
        #expect(Size.allCases.map(\.radius) == [6, 6, 6, 5])
        #expect(Size.allCases.map(\.text) == [.compact, .label, .label, .caption])
        let tabs = PillBar([PillOption("One"), PillOption("Two")], label: "Details", size: .detail)
        #expect(tabs.accessibilityRole() == .tabGroup && tabs.intrinsicContentSize.height == 24)
        let format = PillBar([PillOption("One"), PillOption("Two")], label: "Format", size: .mini)
        #expect(format.accessibilityRole() == .radioGroup && format.intrinsicContentSize.height == 19)
        #expect(format.pills[0].intrinsicContentSize.height == 19)
    }

    @Test func numbersOfCodeLinesTakeTheRoomOfTheLongest() {
        func width(_ text: String) -> CGFloat {
            ceil(NSAttributedString(string: text, attributes: [.font: CodeText.font]).size().width)
        }
        // Two digits fit the least room; more lines take the room of their last number.
        #expect(CodeViewStyle.numberWidth(forLines: 4) == 16)
        #expect(CodeViewStyle.numberWidth(forLines: 99) == 16)
        #expect(CodeViewStyle.numberWidth(forLines: 1200) == width("1200"))
        #expect(width("1200") > 16)
    }
}

@MainActor
@Suite("Table and pane components", .serialized)
struct TableComponentTests {
    private let columns = [
        TableColumn("Name", width: .flexible(2)), TableColumn("Status", width: .fixed(56)),
        TableColumn("Size", width: .fixed(60), alignment: .trailing), TableColumn("Timeline"),
    ]

    private func row(_ id: Int, mark: TableRow.Mark = .none) -> TableRow {
        TableRow(
            id: id,
            identifier: "row.\(id)",
            mark: mark,
            cells: [
                TableCell("item \(id)", suffix: " · host", tone: .primary),
                TableCell("200", tone: .status, isCode: true), TableCell("\(id) kB"),
                .timeline(TimelineSpan(start: 0.25, wait: 0.25, load: 0.25)),
            ],
            label: "item \(id), 200, \(id) kB"
        )
    }

    private func table(_ ids: ClosedRange<Int>, height: CGFloat = 200) -> DataTable {
        let table = DataTable(columns: columns, rows: ids.map { row($0) }, label: "Items")
        table.setAccessibilityIdentifier("items")
        table.frame = NSRect(x: 0, y: 0, width: 424, height: height)
        table.layoutSubtreeIfNeeded()
        return table
    }

    private func children(_ element: NSObject) -> [NSObject] {
        let all = (element as? NSAccessibilityProtocol)?.accessibilityChildren() ?? []
        return NSAccessibility.unignoredChildren(from: all).compactMap { $0 as? NSObject }
    }

    private func read(_ element: NSObject) -> [String?] {
        let item = element as? NSAccessibilityProtocol
        return [
            item?.accessibilityIdentifier(), item?.accessibilityRole()?.rawValue, item?.accessibilityLabel(),
            item?.accessibilityValue() as? String,
        ]
    }

    @Test func rowsAreStackedUnderTheColumnNamesInTheirColumns() throws {
        let table = table(1...3)
        // 424 less the padding, three gaps and the fixed columns leaves 248 for three shares.
        #expect(table.columnWidths == [165, 56, 60, 82])
        for (index, id) in (1...3).enumerated() {
            #expect(
                table.frame(ofRow: id) == NSRect(x: 0, y: 25 + CGFloat(index) * 23, width: 424, height: 23)
            )
        }
        #expect(table.frame(ofCell: 0, inRow: 1) == NSRect(x: 12, y: 28, width: 165, height: 16))
        #expect(table.frame(ofCell: 1, inRow: 1)?.minX == 189)
        #expect(table.frame(ofCell: 2, inRow: 1) == NSRect(x: 257, y: 28, width: 60, height: 16))
        // The bars sit at their shares of the last column, six points high in the middle of the row.
        let bars = try #require(table.timelineFrames(ofCell: 3, inRow: 2))
        let cell = try #require(table.frame(ofCell: 3, inRow: 2))
        #expect(cell.minX == 329 && cell.width == 82)
        #expect(bars.wait == NSRect(x: cell.minX + 21, y: cell.minY + 5, width: 20, height: 6))
        #expect(bars.load == NSRect(x: cell.minX + 41, y: cell.minY + 5, width: 21, height: 6))
        #expect(table.timelineFrames(ofCell: 0, inRow: 2) == nil)
    }

    @Test func aPressSelectsARowAndTheSelectionFollowsTheRowThroughChanges() {
        let table = table(1...4)
        var selected: [AnyHashable] = []
        table.onSelect = { selected.append($0) }
        table.select(2)
        #expect(table.selectedID == AnyHashable(2) && selected == [2])
        #expect(table.state(ofRow: 2) == TableRowState(isSelected: true))
        #expect(table.state(ofRow: 3) == TableRowState())
        // Selecting it again, or a row that is not there, tells no one.
        table.select(2)
        table.select(9)
        #expect(selected == [2])
        // The owner's own change is not reported back.
        table.selectedID = 3
        #expect(selected == [2])
        // New rows before it and a change to the row itself leave it selected.
        table.rows = [row(7), row(3, mark: .error), row(4)]
        #expect(table.state(ofRow: 3) == TableRowState(isSelected: true, mark: .error))
        #expect(table.frame(ofRow: 3)?.minY == 48)
        #expect(
            (table.accessibilitySelectedRows() as? [NSView])?.map { $0.accessibilityIdentifier() } == [
                "row.3"
            ]
        )
        table.selectNeighbour(1)
        table.selectNeighbour(1)
        #expect(table.selectedID == AnyHashable(4) && selected == [2, 4])
        table.selectNeighbour(-1)
        table.selectNeighbour(-1)
        table.selectNeighbour(-1)
        #expect(table.selectedID == AnyHashable(7) && selected == [2, 4, 3, 7])
        table.selectedID = nil
        table.selectNeighbour(1)
        #expect(table.selectedID == AnyHashable(7))
    }

    @Test func theRowsScrollUnderTheColumnNamesAndASelectedRowIsBroughtIntoView() {
        // Room for three rows of ten under the names.
        let table = table(1...10, height: 25 + 69)
        #expect(table.isScrollable)
        #expect(table.frame(ofRow: 1)?.minY == 25)
        table.scrollOffset = 1000
        // Ten rows of 23 in room for three.
        #expect(table.scrollOffset == 161)
        #expect(table.frame(ofRow: 10)?.maxY == 94)
        table.select(2)
        #expect(table.scrollOffset == 23 && table.frame(ofRow: 2)?.minY == 25)
        table.select(5)
        #expect(table.scrollOffset == 46 && table.frame(ofRow: 5)?.maxY == 94)
        #expect((table.accessibilityVisibleRows() as? [NSView])?.count == 3)
        // Fewer rows than fit do not scroll.
        table.rows = [row(1)]
        #expect(!table.isScrollable && table.scrollOffset == 0)
    }

    @Test func theTableIsATableOfRowsOfCellsUnderItsColumnNames() throws {
        let table = table(1...2)
        table.selectedID = 2
        #expect(table.accessibilityRole() == .table && table.accessibilityLabel() == "Items")
        #expect(table.accessibilityRowCount() == 2 && table.accessibilityColumnCount() == 4)
        let parts = children(table)
        #expect(
            parts.map(read) == [
                ["items.header", "AXGroup", "Columns", nil], ["row.1", "AXRow", "item 1, 200, 1 kB", nil],
                ["row.2", "AXRow", "item 2, 200, 2 kB", nil],
            ]
        )
        #expect(
            children(parts[0]).map(read) == [
                ["items.column.0", "AXStaticText", "Name", "Name"],
                ["items.column.1", "AXStaticText", "Status", "Status"],
                ["items.column.2", "AXStaticText", "Size", "Size"],
                ["items.column.3", "AXStaticText", "Timeline", "Timeline"],
            ]
        )
        // A cell is named by its column and holds its text; the bars are decoration.
        #expect(
            children(parts[1]).map(read) == [
                ["row.1.0", "AXCell", "Name", "item 1 · host"], ["row.1.1", "AXCell", "Status", "200"],
                ["row.1.2", "AXCell", "Size", "1 kB"],
            ]
        )
        let rows = parts.dropFirst().compactMap { $0 as? NSView }
        #expect(rows.map { $0.isAccessibilitySelected() } == [false, true])
        #expect(rows.map { $0.accessibilityIndex() } == [0, 1])
        var selected: [AnyHashable] = []
        table.onSelect = { selected.append($0) }
        #expect(rows[0].accessibilityPerformPress())
        #expect(selected == [1] && rows[0].isAccessibilitySelected())
        // An empty table says so in place of rows.
        #expect(table.accessibilityHelp() == nil)
        table.emptyTitle = "Nothing matches"
        table.rows = []
        #expect(table.accessibilityHelp() == "Nothing matches" && children(table).count == 1)
    }

    @Test func aValueWrapsByWholeLinesAndEachItemReadsItsKeyAndValue() throws {
        let long = String(repeating: "abcdefgh ", count: 30)
        let list = KeyValueList(
            [
                KeyValueGroup("First", [KeyValueItem("short", "value"), KeyValueItem("long", long)]),
                KeyValueGroup("Second", [KeyValueItem("state", "failed", tone: .error)]),
            ],
            label: "Details"
        )
        list.setAccessibilityIdentifier("details")
        list.frame = NSRect(x: 0, y: 0, width: 400, height: list.height(forWidth: 400))
        list.layoutSubtreeIfNeeded()
        let short = try #require(list.frame(ofValue: 0, inGroup: 0))
        let wrapped = try #require(list.frame(ofValue: 1, inGroup: 0))
        let second = try #require(list.frame(ofValue: 0, inGroup: 1))
        // Padding 14 and 10, a 132 point key, a gap of 12; a heading is 20 high and items are 2 apart.
        #expect(short == NSRect(x: 158, y: 32, width: 228, height: 18))
        #expect(wrapped.minY == 52 && wrapped.height > 18)
        #expect(wrapped.height.truncatingRemainder(dividingBy: 18) == 0)
        #expect(second.minY == wrapped.maxY + 14 + 22)
        #expect(list.height(forWidth: 400) == second.maxY + 10)
        // A narrower list needs more lines.
        #expect(list.height(forWidth: 300) > list.height(forWidth: 400))
        #expect(
            children(list).map(read) == [
                ["details.0", "AXGroup", "First", nil], ["details.1", "AXGroup", "Second", nil],
            ]
        )
        #expect(
            children(children(list)[0]).map(read) == [
                ["details.0.0", "AXStaticText", "short", "value"],
                ["details.0.1", "AXStaticText", "long", long],
            ]
        )
        list.groups = []
        #expect(children(list).isEmpty && list.height(forWidth: 400) == 20)
    }

    @Test func codeLinesAreNumberedWrapUnderThemselvesAndReadAsOneText() throws {
        let long = String(repeating: "word ", count: 40)
        let code = CodeView(
            [CodeLine("{"), CodeLine([LogRun("  \"a\"", .keyword), LogRun(": 1")]), CodeLine(long)],
            label: "Body"
        )
        code.frame = NSRect(x: 0, y: 0, width: 300, height: code.height(forWidth: 300))
        code.layoutSubtreeIfNeeded()
        let number = CodeViewStyle.numberWidth(forLines: 3)
        let first = try #require(code.frame(ofLine: 0))
        let last = try #require(code.frame(ofLine: 2))
        #expect(first == NSRect(x: 14 + number + 12, y: 8, width: 300 - 28 - number - 12, height: 18))
        #expect(code.frame(ofLine: 1)?.minY == 26)
        #expect(last.minY == 44 && last.height > 18 && last.height.truncatingRemainder(dividingBy: 18) == 0)
        #expect(code.height(forWidth: 300) == last.maxY + 8)
        #expect(code.accessibilityRole() == .staticText && code.accessibilityLabel() == "Body")
        #expect(code.accessibilityValue() as? String == "{\n  \"a\": 1\n" + long)
        #expect(children(code).isEmpty)
        code.lines = [CodeLine("one")]
        #expect(code.height(forWidth: 300) == 16 + 18 && code.frame(ofLine: 1) == nil)
    }

    @Test func phaseBarsSitOnTheirTracksBetweenTheNameAndTheText() throws {
        let bars = PhaseBars(
            [
                Phase("Waiting", start: 0, length: 0.5, tone: .light, trailing: "10 ms"),
                Phase("Connect", start: 0.5, length: 0, trailing: "reused", isSkipped: true),
                Phase("Download", start: 0.5, length: 0.5, tone: .solid, trailing: "10 ms"),
            ],
            label: "Phases"
        )
        bars.setAccessibilityIdentifier("phases")
        bars.frame = NSRect(x: 0, y: 0, width: 412, height: bars.height(forWidth: 412))
        bars.layoutSubtreeIfNeeded()
        #expect(bars.frame.height == 66)
        // The track is what the 132 point name, the 56 point text and two gaps of 12 leave.
        let first = try #require(bars.frames(ofPhase: 0))
        #expect(first.track == NSRect(x: 144, y: 4, width: 200, height: 10))
        #expect(first.bar == NSRect(x: 144, y: 4, width: 100, height: 10))
        #expect(bars.frames(ofPhase: 1)?.bar.width == 0)
        #expect(bars.frames(ofPhase: 2)?.bar == NSRect(x: 244, y: 52, width: 100, height: 10))
        #expect(bars.accessibilityRole() == .list)
        #expect(
            children(bars).map(read) == [
                ["phases.0", "AXStaticText", "Waiting", "10 ms"],
                ["phases.1", "AXStaticText", "Connect", "reused"],
                ["phases.2", "AXStaticText", "Download", "10 ms"],
            ]
        )
    }

    @Test func aCompactCheckboxTogglesTellsItsOwnerAndReadsItsValue() {
        let box = CompactCheckbox("Keep on navigation")
        var changes: [Bool] = []
        box.onChange = { changes.append($0) }
        #expect(box.accessibilityRole() == .checkBox && box.accessibilityLabel() == "Keep on navigation")
        #expect(box.accessibilityValue() as? Int == 0)
        #expect(box.accessibilityPerformPress())
        #expect(box.isChecked && changes == [true] && box.accessibilityValue() as? Int == 1)
        // The owner's own change is not reported back.
        box.isChecked = false
        #expect(changes == [true])
        box.isEnabled = false
        #expect(!box.accessibilityPerformPress() && !box.isChecked)
        #expect(box.state == ToggleState(isOn: false, interaction: .disabled))
        // A bar item high: padding, a 14 point box, a gap and the title.
        let title = Label("Keep on navigation", style: .label).textWidth
        #expect(box.intrinsicContentSize == NSSize(width: 6 + 14 + 6 + title + 6, height: 24))
        box.frame = NSRect(origin: .zero, size: box.intrinsicContentSize)
        #expect(box.boxFrame == NSRect(x: 6, y: 5, width: 14, height: 14))
    }

    @Test func aScrollPaneHoldsItsContentBetweenItsEndsAndShowsAThumbWhileItScrolls() {
        let content = PhaseBars(
            (0..<10).map { Phase("Part \($0)", start: 0, length: 1, trailing: "") },
            label: "Parts"
        )
        let pane = ScrollPane(content)
        pane.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        pane.layoutSubtreeIfNeeded()
        let height = PhaseBarsStyle.height(forRows: 10)
        #expect(pane.contentHeight == height && pane.isScrollable)
        #expect(content.frame == NSRect(x: 0, y: 0, width: 300, height: height))
        pane.scrollOffset = 40
        pane.layoutSubtreeIfNeeded()
        #expect(content.frame.minY == -40)
        pane.scrollOffset = 5000
        #expect(pane.scrollOffset == height - 100)
        pane.scrollOffset = -20
        #expect(pane.scrollOffset == 0)
        pane.reveal(top: 150, height: 18)
        #expect(pane.scrollOffset == 68)
        pane.reveal(top: 150, height: 18)
        #expect(pane.scrollOffset == 68)
        pane.reveal(top: 24, height: 18)
        #expect(pane.scrollOffset == 24)
        let thumb = pane.indicatorFrame
        #expect(thumb?.minX == 300 - 2 - 3 && thumb?.width == 3)
        // Content that fits takes the pane's height, is not scrolled and shows no thumb.
        content.phases = [Phase("Part", start: 0, length: 1, trailing: "")]
        pane.contentChanged()
        #expect(!pane.isScrollable && pane.scrollOffset == 0 && pane.indicatorFrame == nil)
        #expect(content.frame == NSRect(x: 0, y: 0, width: 300, height: 100))
        #expect(!pane.isAccessibilityElement())
    }

    @Test(arguments: Scheme.allCases)
    func renderedFills(scheme: Scheme) throws {
        let root = ThemeRoot(frame: NSRect(x: 0, y: 0, width: 424, height: 200))
        root.appearance = scheme.appearance
        let table = DataTable(
            columns: columns,
            rows: [row(1), row(2), row(3, mark: .error), row(4, mark: .warning)],
            label: "Items"
        )
        table.selectedID = 2
        // Views are placed from the bottom: the table takes the top 117 points.
        table.frame = NSRect(x: 0, y: 83, width: 424, height: 117)
        let bars = PhaseBars(
            [
                Phase("Waiting", start: 0, length: 0.5, tone: .light, trailing: "1 ms"),
                Phase("Download", start: 0.5, length: 0.5, tone: .solid, trailing: "1 ms"),
            ],
            label: "Phases"
        )
        bars.frame = NSRect(x: 0, y: 30, width: 412, height: 42)
        let box = CompactCheckbox("Keep", isChecked: true)
        box.interactionOverride = []
        box.frame = NSRect(x: 0, y: 0, width: 80, height: 24)
        for view in [table, bars, box] as [NSView] { root.addSubview(view) }
        let bitmap = try #require(Offscreen.bitmap(of: root))
        let palette = root.theme.palette
        func expectClose(_ x: CGFloat, _ y: CGFloat, _ expected: RGBA, _ what: String) throws {
            let measured = try #require(bitmap.rgba(x: Int(x), y: Int(y)))
            let delta = max(
                abs(measured.red8 - expected.red8),
                abs(measured.green8 - expected.green8),
                abs(measured.blue8 - expected.blue8)
            )
            #expect(delta <= 1, "\(what): measured \(measured), expected \(expected)")
        }
        func look(_ id: Int) throws -> TableRowAppearance {
            DataTableStyle.resolve(try #require(table.state(ofRow: id)), root.theme)
        }
        // Four points in from the leading edge of a row, inside its padding.
        try expectClose(4, 36, palette.page, "plain row")
        try expectClose(4, 59, try look(2).fill.composited(over: palette.page), "selected row")
        try expectClose(4, 12, palette.page, "column names")
        try expectClose(200, 24, palette.rule, "rule under the column names")
        // The middle of each solid bar, and of the wait before it.
        for (id, what) in [(1, "accent"), (3, "error"), (4, "warning")] {
            let frames = try #require(table.timelineFrames(ofCell: 3, inRow: id))
            try expectClose(frames.load.midX, frames.load.midY, try look(id).load, "\(what) bar")
            try expectClose(
                frames.wait.midX,
                frames.wait.midY,
                try look(id).wait.composited(over: palette.page),
                "\(what) wait"
            )
        }
        // The phase rows start 128 points down: the track, the wait on it and the download.
        try expectClose(144 + 150, 128 + 9, palette.rule, "track")
        try expectClose(
            144 + 50,
            128 + 9,
            palette.accent.withAlpha(DataTableStyle.waitAlpha).composited(over: palette.rule),
            "wait bar"
        )
        try expectClose(144 + 150, 128 + 24 + 9, palette.accent, "download bar")
        // Inside the corner of the checked box, clear of its mark.
        try expectClose(8, 176 + 7, palette.accent, "checked box")
    }
}
