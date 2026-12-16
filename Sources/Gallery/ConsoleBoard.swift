import AppKit
import Interface

@MainActor
extension Board {
    /// The message log and the controls around it.
    static func console(_ canvas: Canvas) {
        canvas.title("Message log, its filters and its prompt")

        canvas.section("Message rows: mark, source chip, text, repeat count, place in the source")
        let entries = [
            LogEntry(id: 1, chip: "JS", runs: [LogRun("plain output")], trailing: "app.js:12"),
            LogEntry(
                id: 2,
                kind: .info,
                chip: "JS",
                runs: [LogRun("the same, with a mark")],
                trailing: "app.js:13"
            ),
            LogEntry(id: 3, kind: .warning, chip: "CSS", runs: [LogRun("a warning")], trailing: "app.css:40"),
            LogEntry(
                id: 4,
                kind: .error,
                chip: "JS",
                runs: [LogRun("Uncaught RangeError, lines closed")],
                trailing: "app.js:57",
                lines: [LogLine([LogRun("at start "), LogRun("(app.js:57:3)", .tertiary)])]
            ),
            LogEntry(
                id: 5,
                kind: .error,
                chip: "JS",
                runs: [LogRun("Uncaught TypeError, lines open")],
                trailing: "app.js:42",
                lines: [
                    LogLine([LogRun("at formatPrice "), LogRun("(app.js:42:18)", .tertiary)]),
                    LogLine([LogRun("at render "), LogRun("(app.js:77:5)", .tertiary)]),
                ]
            ),
            LogEntry(
                id: 6,
                kind: .error,
                chip: "Network",
                runs: [LogRun("GET example.org/api/items  404 Not Found")],
                trailing: "app.js:31"
            ),
            LogEntry(
                id: 7,
                kind: .warning,
                chip: "Layout",
                runs: [
                    LogRun("subgrid", .primary),
                    LogRun(" repeated, with text long enough to wrap onto a second line"),
                ],
                count: 12,
                trailing: "app.css:88"
            ),
            LogEntry(id: 8, kind: .input, runs: [LogRun("items.length")]),
            LogEntry(id: 9, kind: .result, runs: [LogRun("2", .number)]),
            LogEntry(
                id: 10,
                kind: .result,
                runs: [
                    LogRun("▸ ", .tertiary), LogRun("{"), LogRun("total", .secondary), LogRun(": "),
                    LogRun("148.5", .number), LogRun(", "), LogRun("currency", .secondary), LogRun(": "),
                    LogRun("\"EUR\"", .string), LogRun(", "), LogRun("ready", .secondary), LogRun(": "),
                    LogRun("true", .keyword), LogRun("}"),
                ]
            ),
        ]
        let log = LogList(entries, label: "Messages")
        log.setExpanded(false, for: 4)
        log.setFrameSize(NSSize(width: canvas.contentWidth, height: 10))
        log.layoutSubtreeIfNeeded()
        log.setFrameSize(NSSize(width: canvas.contentWidth, height: log.contentHeight))
        canvas.row([log])
        for (name, id) in [("plain", 1), ("warning", 3), ("error", 6), ("input", 8)] {
            guard let frame = log.frame(ofEntry: id), let look = log.appearance(ofEntry: id) else { continue }
            // Four points in from the leading edge, before the mark.
            canvas.probe("log." + name, log, at: NSPoint(x: 4, y: frame.midY), measuresSize: false) {
                look.fill.composited(over: LogListStyle.fill($0))
            }
        }

        canvas.section("Empty, and scrolled away from the end")
        let empty = LogList(label: "Messages")
        empty.emptyTitle = "No messages"
        empty.emptyMessage = "Output and errors show up here. Type an expression below to run it."
        empty.setFrameSize(NSSize(width: 300, height: 130))
        let scrolled = LogList(
            (1...12).map { LogEntry(id: $0, chip: "JS", runs: [LogRun("message \($0)")]) },
            label: "Messages"
        )
        scrolled.setFrameSize(NSSize(width: 270, height: 130))
        scrolled.scrollOffset = 50
        canvas.row([empty, scrolled], gap: 14)

        canvas.section("Tool tabs: one selected, one at rest, one under the pointer, one not built yet")
        let tools = PillBar(
            [
                PillOption("Console"), PillOption("Network"), PillOption("Sources"),
                PillOption("Elements", isEnabled: false, help: "Elements comes later"),
            ],
            label: "Tools"
        )
        tools.pills[2].interactionOverride = .hovered
        canvas.row([tools])
        canvas.probe("pill.selected", tools.pills[0], at: NSPoint(x: 4, y: 12)) { $0.palette.surface }
        canvas.probe("pill.hovered", tools.pills[2], at: NSPoint(x: 4, y: 12)) { $0.palette.hover }

        canvas.section("Filter: text, and levels with counts")
        let filter = CompactField(.filter, placeholder: "Filter", label: "Filter messages")
        filter.setFrameSize(NSSize(width: 200, height: CompactFieldStyle.height))
        let focused = CompactField(.filter, placeholder: "Filter", label: "Filter messages")
        focused.text = "price"
        focused.showsFocus = true
        focused.setFrameSize(NSSize(width: 120, height: CompactFieldStyle.height))
        let levels = PillBar(
            [
                PillOption("All", count: "9"), PillOption("Errors", count: "2", countTone: .error),
                PillOption("Warnings", count: "2", countTone: .warning), PillOption("Logs", count: "1"),
            ],
            label: "Levels",
            size: .filter
        )
        canvas.row([filter, focused, levels], gap: 8)
        canvas.probe("filter.field", filter, at: NSPoint(x: 100, y: 5), measuresSize: false) {
            $0.palette.field
        }

        canvas.section("Count button: closed, with warnings, with both, under the pointer, open")
        let buttons = (0..<5).map { _ in CountButton(.terminal, label: "Developer panel") }
        for button in buttons.dropFirst() { button.warnings = 3 }
        for button in buttons.dropFirst(2) { button.errors = 2 }
        buttons[3].interactionOverride = .hovered
        buttons[4].isOn = true
        for button in buttons where button.interactionOverride == nil { button.interactionOverride = [] }
        canvas.row(buttons, gap: 16)
        canvas.probe("count.hovered", buttons[3], at: NSPoint(x: 4, y: 14)) { $0.palette.hover }
        canvas.probe("count.open", buttons[4], at: NSPoint(x: 4, y: 14)) { $0.palette.surface }

        canvas.section("Prompt: resting, focused with text, and one that cannot run anything")
        func prompt() -> PromptField {
            let field = PromptField(
                placeholder: "Run JavaScript in this page",
                label: "Run JavaScript in the page",
                hint: "↑ history"
            )
            field.setFrameSize(NSSize(width: canvas.contentWidth, height: PromptFieldStyle.minimumHeight))
            return field
        }
        let resting = prompt()
        let typing = prompt()
        typing.text = "document.querySelectorAll('.line').length"
        typing.hint = "⇧Return for a new line"
        typing.showsFocus = true
        let disabled = prompt()
        disabled.disabledReason = "Running JavaScript here is not available yet"
        for field in [resting, typing, disabled] { canvas.row([field], below: 12) }
        canvas.probe("prompt.fill", resting, at: NSPoint(x: 300, y: 5), measuresSize: false) {
            $0.palette.page
        }

        canvas.section("Prompt as the bar at the foot of a panel, with two lines")
        let bar = prompt()
        bar.isEmbedded = true
        bar.text = "items\n  .map((item) => item.price)"
        bar.setFrameSize(
            NSSize(width: canvas.contentWidth, height: bar.height(forWidth: canvas.contentWidth))
        )
        canvas.row([bar])
    }
}
