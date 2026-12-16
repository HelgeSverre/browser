import AppKit
import Interface

@MainActor
extension Board {
    /// The table of requests and the parts of the pane beside it.
    static func network(_ canvas: Canvas) {
        canvas.title("Column table, key and value list, numbered code and phase bars")

        canvas.section(
            "Table: plain, selected, marked as an error and as a warning; text cut at the cell's end"
        )
        let columns = [
            TableColumn("Name", width: .flexible(2.2)), TableColumn("Status", width: .fixed(56)),
            TableColumn("Kind", width: .fixed(76)), TableColumn("Started by"),
            TableColumn("Size", width: .fixed(60), alignment: .trailing),
            TableColumn("Time", width: .fixed(56), alignment: .trailing),
            TableColumn("Timeline", width: .flexible(2.2)),
        ]
        func row(
            _ id: Int,
            _ name: String,
            host: String? = nil,
            _ status: String,
            _ kind: String,
            _ initiator: String,
            _ size: String,
            _ time: String,
            _ span: TimelineSpan,
            mark: TableRow.Mark = .none
        ) -> TableRow {
            TableRow(
                id: id,
                mark: mark,
                cells: [
                    TableCell(name, suffix: host, tone: .primary),
                    TableCell(status, tone: .status, isCode: true),
                    TableCell(kind), TableCell(initiator), TableCell(size), TableCell(time), .timeline(span),
                ],
                label: [name, status, kind, size, time].filter { !$0.isEmpty }.joined(separator: ", ")
            )
        }
        let rows = [
            row(
                1,
                "items",
                "200",
                "Document",
                "Address field",
                "4.1 kB",
                "96 ms",
                TimelineSpan(start: 0, wait: 0.09, load: 0.02)
            ),
            row(
                2,
                "items.css",
                "200",
                "Style sheet",
                "items:8",
                "6.8 kB",
                "41 ms",
                TimelineSpan(start: 0.12, wait: 0.03, load: 0.01)
            ),
            row(
                3,
                "a-name-long-enough-to-be-cut-at-the-end-of-its-cell.woff2",
                host: " · fonts.example.net",
                "200",
                "Font",
                "items.css:4",
                "48.2 kB",
                "122 ms",
                TimelineSpan(start: 0.17, wait: 0.07, load: 0.07)
            ),
            row(
                4,
                "prices?currency=EUR",
                host: " · api",
                "404",
                "Fetch",
                "items.js:31",
                "58 B",
                "31 ms",
                TimelineSpan(start: 0.46, wait: 0.03, load: 0),
                mark: .error
            ),
            row(
                5,
                "collect",
                host: " · stats.example.net",
                "Blocked",
                "Fetch",
                "items.js:90",
                "",
                "",
                TimelineSpan(start: 0.48, wait: 0, load: 0),
                mark: .warning
            ),
            row(
                6,
                "more",
                host: " · api",
                "200",
                "Fetch",
                "items.js:104",
                "2.3 kB",
                "142 ms",
                TimelineSpan(start: 0.78, wait: 0.13, load: 0.03)
            ),
        ]
        let table = DataTable(columns: columns, rows: rows, label: "Requests")
        table.selectedID = 2
        table.setFrameSize(
            NSSize(
                width: canvas.contentWidth,
                height: DataTableStyle.headerHeight + CGFloat(rows.count) * DataTableStyle.rowHeight
            )
        )
        canvas.row([table])
        if let plain = table.frame(ofRow: 1), let selected = table.frame(ofRow: 2) {
            canvas.probe("table.plain", table, at: NSPoint(x: 4, y: plain.midY), measuresSize: false) {
                DataTableStyle.fill($0)
            }
            canvas.probe("table.selected", table, at: NSPoint(x: 4, y: selected.midY), measuresSize: false) {
                DataTableStyle.resolve(TableRowState(isSelected: true), $0).fill
                    .composited(over: DataTableStyle.fill($0))
            }
        }
        for (name, id, mark) in [
            ("accent", 3, TableRow.Mark.none), ("error", 4, .error), ("warning", 5, .warning),
        ] {
            guard let bars = table.timelineFrames(ofCell: 6, inRow: id) else { continue }
            // The middle of the solid bar, which is at least two points wide and six high.
            canvas.probe(
                "table.bar." + name,
                table,
                at: NSPoint(x: bars.load.midX, y: bars.load.midY),
                measuresSize: false
            ) { DataTableStyle.resolve(TableRowState(mark: mark), $0).load }
        }

        canvas.section("The same rows with the name alone, scrolled, and a table with nothing to show")
        let narrow = DataTable(
            columns: [TableColumn("Name")],
            rows: rows.map { TableRow(id: $0.id, mark: $0.mark, cells: [$0.cells[0]], label: $0.label) },
            label: "Requests"
        )
        narrow.selectedID = 4
        narrow.setFrameSize(NSSize(width: 280, height: 110))
        narrow.scrollOffset = 30
        let empty = DataTable(columns: Array(columns.prefix(3)), label: "Requests")
        empty.emptyTitle = "No requests match the filter"
        empty.setFrameSize(NSSize(width: 290, height: 110))
        canvas.row([narrow, empty], gap: 14)

        canvas.section(
            "Key and value list: groups under headings, a value in the error colour, a value that wraps"
        )
        let list = KeyValueList(
            [
                KeyValueGroup(
                    "Request",
                    [
                        KeyValueItem("Address", "https://example.org/api/prices?currency=EUR"),
                        KeyValueItem("Method", "GET"), KeyValueItem("Status", "404 Not Found", tone: .error),
                    ]
                ),
                KeyValueGroup(
                    "Response headers",
                    [
                        KeyValueItem("content-type", "application/json"),
                        KeyValueItem(
                            "content-security-policy",
                            "default-src 'self'; img-src 'self' https://images.example.net; object-src 'none'"
                        ),
                    ]
                ),
            ],
            label: "Headers"
        )
        let listBack = Swatch { $0.palette.page }
        let listWidth: CGFloat = 480
        list.setFrameSize(NSSize(width: listWidth, height: list.height(forWidth: listWidth)))
        listBack.setFrameSize(list.frame.size)
        canvas.place(listBack, x: Canvas.margin, y: canvas.cursor)
        canvas.row([list])

        canvas.section("Numbered code in coloured runs, and a line that wraps under itself")
        let code = CodeView(
            [
                CodeLine([LogRun("{", .tertiary)]),
                CodeLine([
                    LogRun("  \"error\"", .keyword), LogRun(": ", .tertiary),
                    LogRun("\"not_found\"", .string),
                    LogRun(",", .tertiary),
                ]),
                CodeLine([
                    LogRun("  \"count\"", .keyword), LogRun(": ", .tertiary), LogRun("12", .number),
                    LogRun(",", .tertiary),
                ]),
                CodeLine([
                    LogRun("  \"message\"", .keyword), LogRun(": ", .tertiary),
                    LogRun(
                        "\"No price list for EUR, and a text long enough to wrap onto a second line\"",
                        .string
                    ),
                ]),
                CodeLine([LogRun("}", .tertiary)]),
            ],
            label: "Response body"
        )
        let codeBack = Swatch { $0.palette.page }
        code.setFrameSize(NSSize(width: listWidth, height: code.height(forWidth: listWidth)))
        codeBack.setFrameSize(code.frame.size)
        canvas.place(codeBack, x: Canvas.margin, y: canvas.cursor)
        canvas.row([code])

        canvas.section(
            "Phase bars: a part of no meaning, three that did not happen, a wait and what it was for"
        )
        let phases = PhaseBars(
            [
                Phase("Queued", start: 0, length: 1.0 / 31, trailing: "1 ms"),
                Phase("Name lookup", start: 1.0 / 31, length: 0, trailing: "reused", isSkipped: true),
                Phase("Connect", start: 1.0 / 31, length: 0, trailing: "reused", isSkipped: true),
                Phase("Secure handshake", start: 1.0 / 31, length: 0, trailing: "reused", isSkipped: true),
                Phase("Request sent", start: 1.0 / 31, length: 1.0 / 31, trailing: "1 ms"),
                Phase(
                    "Waiting for the server",
                    start: 2.0 / 31,
                    length: 27.0 / 31,
                    tone: .light,
                    trailing: "27 ms"
                ),
                Phase("Download", start: 29.0 / 31, length: 2.0 / 31, tone: .solid, trailing: "2 ms"),
            ],
            label: "Phases"
        )
        let phasesBack = Swatch { $0.palette.page }
        phases.setFrameSize(NSSize(width: listWidth, height: phases.height(forWidth: listWidth)))
        phasesBack.setFrameSize(phases.frame.size)
        canvas.place(phasesBack, x: Canvas.margin, y: canvas.cursor)
        canvas.row([phases])
        if let wait = phases.frames(ofPhase: 5), let skipped = phases.frames(ofPhase: 2) {
            canvas.probe(
                "phase.track",
                phases,
                at: NSPoint(x: skipped.track.midX, y: skipped.track.midY),
                measuresSize: false
            ) { $0.palette.rule }
            canvas.probe(
                "phase.wait",
                phases,
                at: NSPoint(x: wait.bar.midX, y: wait.bar.midY),
                measuresSize: false
            ) { $0.palette.accent.withAlpha(DataTableStyle.waitAlpha).composited(over: $0.palette.rule) }
        }

        canvas.section("Small checkbox: off, on, under the pointer, focused, and one that cannot be changed")
        let boxes = [
            CompactCheckbox("Keep on navigation"), CompactCheckbox("Keep on navigation", isChecked: true),
            CompactCheckbox("Skip the cache"), CompactCheckbox("Skip the cache", isChecked: true),
            CompactCheckbox("Skip the cache", isChecked: true),
        ]
        boxes[2].interactionOverride = .hovered
        boxes[3].interactionOverride = .focused
        boxes[4].interactionOverride = .disabled
        for box in boxes where box.interactionOverride == nil { box.interactionOverride = [] }
        canvas.row(Array(boxes.prefix(4)), gap: 8, below: 8)
        canvas.row([boxes[4]])
        // Two points inside the box's corner, clear of the mark.
        let corner = NSPoint(x: CompactCheckboxStyle.padding + 2, y: 7)
        canvas.probe("checkbox.on", boxes[1], at: corner, measuresSize: false) { $0.palette.accent }

        canvas.section("Pane tabs, and the switch between two ways of showing one thing")
        let tabs = PillBar(
            [PillOption("Headers"), PillOption("Response"), PillOption("Timing")],
            label: "Details",
            size: .detail,
            selectedIndex: 1
        )
        let format = PillBar([PillOption("Formatted"), PillOption("Raw")], label: "Format", size: .mini)
        canvas.row([tabs, format], gap: 24)
        canvas.probe("pill.mini", format.pills[0], at: NSPoint(x: 3, y: 9)) { $0.palette.surface }
    }
}
