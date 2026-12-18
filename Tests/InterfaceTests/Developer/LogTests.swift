import AppKit
import Testing

@testable import Interface

@Suite("Log styles resolve every state")
struct LogStyleTests {
    @Test(arguments: StyleTests.themes)
    func rowsTintAndColourByKind(theme: Theme) {
        let palette = theme.palette
        func look(_ kind: LogEntry.Kind) -> LogRowAppearance { LogListStyle.resolve(kind, theme) }
        // An error or a warning tints the whole row and colours its text and its mark.
        #expect(look(.error).fill == palette.errorRow)
        #expect(look(.error).ink == palette.error && look(.error).iconInk == palette.error)
        #expect(look(.error).icon == .errorMark)
        #expect(look(.warning).fill == palette.warningRow)
        #expect(look(.warning).ink == palette.warning && look(.warning).iconInk == palette.warning)
        #expect(look(.warning).icon == .warningMark)
        // Everything else is untinted primary text; only what the user typed has the accent mark.
        for kind in [LogEntry.Kind.plain, .info, .input, .result] {
            #expect(look(kind).fill == .clear)
            #expect(look(kind).ink == palette.text)
        }
        #expect(look(.plain).icon == nil)
        #expect(look(.info).icon == .infoMark && look(.info).iconInk == palette.text3)
        #expect(look(.input).icon == .chevronRight && look(.input).iconInk == palette.accent)
        #expect(look(.result).icon == .chevronLeft && look(.result).iconInk == palette.text3)
        for kind in LogEntry.Kind.allCases {
            #expect(look(kind).chipInk == palette.text2 && look(kind).chipOutline == palette.border)
            #expect(look(kind).badgeFill == palette.hover && look(kind).badgeInk == palette.text2)
            #expect(look(kind).trailing == palette.text3 && look(kind).rule == palette.rule)
        }
    }

    @Test(arguments: StyleTests.themes)
    func aRunTakesItsToneOrTheRowsColour(theme: Theme) {
        let palette = theme.palette
        let row = palette.warning
        let expected: [LogRun.Tone: RGBA] = [
            .primary: palette.text, .secondary: palette.text2, .tertiary: palette.text3,
            .string: palette.string, .number: palette.number, .keyword: palette.keyword,
            .error: palette.error,
        ]
        #expect(LogListStyle.ink(of: nil, in: row, theme) == row)
        for tone in LogRun.Tone.allCases {
            #expect(LogListStyle.ink(of: tone, in: row, theme) == expected[tone])
        }
    }

    @Test func theCodeFaceIsMonospacedTwelveOnAnEighteenPointLine() {
        #expect(CodeText.font.pointSize == 12)
        #expect(CodeText.font.isFixedPitch)
        #expect(CodeText.lineHeight == 18)
        #expect(LogListStyle.rowHeight == 25)
        let style = CodeText.attributes(ink: .white)[.paragraphStyle] as? NSParagraphStyle
        #expect(style?.minimumLineHeight == 18 && style?.maximumLineHeight == 18)
    }

    @Test(arguments: StyleTests.themes)
    func pillStates(theme: Theme) {
        let palette = theme.palette
        func look(
            selected: Bool = false,
            tone: CountTone = .neutral,
            _ interaction: InteractionOverride = []
        ) -> PillOptionAppearance {
            PillBarStyle.resolve(
                PillOptionState(isSelected: selected, countTone: tone, interaction: interaction),
                theme
            )
        }
        #expect(
            look(selected: true)
                == PillOptionAppearance(
                    fill: palette.surface,
                    ink: palette.text,
                    count: palette.text3,
                    outline: palette.border,
                    glow: nil,
                    opacity: 1
                )
        )
        #expect(
            look()
                == PillOptionAppearance(
                    fill: .clear,
                    ink: palette.text2,
                    count: palette.text3,
                    outline: nil,
                    glow: nil,
                    opacity: 1
                )
        )
        #expect(look(.hovered).fill == palette.hover && look(.hovered).ink == palette.text)
        #expect(look(selected: true, .hovered).fill == palette.surface)
        #expect(look(.focused).glow == palette.glow)
        // A choice that cannot be made is dimmed whole and answers to nothing.
        for interaction in interactions where interaction.contains(.disabled) {
            #expect(look(interaction).opacity == 0.45)
            #expect(look(interaction).fill == .clear && look(interaction).glow == nil)
        }
        #expect(look(tone: .error).count == palette.error)
        #expect(look(selected: true, tone: .warning).count == palette.warning)
    }

    @Test(arguments: StyleTests.themes)
    func promptStates(theme: Theme) {
        let palette = theme.palette
        func look(focused: Bool = false, enabled: Bool = true, embedded: Bool = false)
            -> PromptFieldAppearance
        {
            PromptFieldStyle.resolve(
                PromptFieldState(isFocused: focused, isEnabled: enabled, isEmbedded: embedded),
                theme
            )
        }
        let selection = palette.accent.withAlpha(Double(theme.scheme == .dark ? 0x2E : 0x1F) / 255)
        #expect(look().fill == palette.page && look().outline == palette.border && look().glow == nil)
        #expect(look().mark == palette.accent && look().placeholder == palette.text3)
        #expect(look(focused: true).outline == palette.accent && look(focused: true).glow == selection)
        // The bar at the foot of a panel has a ring only while it has the keyboard, and no glow.
        #expect(look(embedded: true).outline == nil)
        #expect(look(focused: true, embedded: true).outline == palette.accent)
        #expect(look(focused: true, embedded: true).glow == nil)
        // A disabled prompt never looks focused.
        #expect(look(focused: true, enabled: false).outline == palette.border)
        #expect(look(enabled: false).mark == palette.disabled && look(enabled: false).ink == palette.disabled)
    }

    @Test func promptHistoryStepsBackAndReturnsToTheDraft() {
        var history = PromptHistory()
        #expect(history.previous(from: "draft") == nil)
        #expect(history.next() == nil)
        for entry in ["one", "two", "two", "  ", "three"] { history.record(entry) }
        #expect(history.entries == ["one", "two", "three"])
        #expect(history.previous(from: "draft") == "three")
        #expect(history.isBrowsing)
        #expect(history.previous(from: "three") == "two")
        #expect(history.previous(from: "two") == "one")
        // The oldest entry is the end.
        #expect(history.previous(from: "one") == nil)
        #expect(history.next() == "two")
        #expect(history.next() == "three")
        #expect(history.next() == "draft")
        #expect(!history.isBrowsing)
        #expect(history.next() == nil)
        // Recording ends the stepping, and the next step back starts from the newest again.
        _ = history.previous(from: "")
        history.record("four")
        #expect(!history.isBrowsing)
        #expect(history.previous(from: "") == "four")
    }

    @Test func promptHistoryKeepsAllEntriesUnlessGivenALimit() {
        var complete = PromptHistory()
        let entries = (1...120).map(String.init)
        for entry in entries { complete.record(entry) }
        #expect(complete.entries == entries)

        var history = PromptHistory(limit: 2)
        for entry in ["a", "b", "c"] { history.record(entry) }
        #expect(history.entries == ["b", "c"])
    }
}

@MainActor
@Suite("Log components", .serialized)
struct LogComponentTests {
    private func entries(_ ids: ClosedRange<Int>) -> [LogEntry] {
        ids.map { LogEntry(id: $0, identifier: "row.\($0)", chip: "JS", runs: [LogRun("message \($0)")]) }
    }

    private func list(_ entries: [LogEntry], height: CGFloat = 100) -> LogList {
        let list = LogList(entries, label: "Messages")
        list.frame = NSRect(x: 0, y: 0, width: 300, height: height)
        list.layoutSubtreeIfNeeded()
        return list
    }

    @Test func theListKeepsToItsEndUntilTheUserScrollsUp() throws {
        let row = LogListStyle.rowHeight
        let list = list(entries(1...3))
        #expect(list.contentHeight == 3 * row)
        #expect(!list.isScrollable && list.scrollOffset == 0)

        list.entries = entries(1...10)
        #expect(list.isScrollable)
        #expect(list.scrollOffset == 10 * row - 100)
        #expect(try #require(list.frame(ofEntry: 10)).maxY == 100)
        list.entries = entries(1...12)
        #expect(list.isPinnedToTail)
        #expect(try #require(list.frame(ofEntry: 12)).maxY == 100)
        // A taller or shorter list still shows its end.
        list.setFrameSize(NSSize(width: 300, height: 60))
        #expect(try #require(list.frame(ofEntry: 12)).maxY == 60)
        list.setFrameSize(NSSize(width: 300, height: 100))

        // Scrolled up, it stays where it was left while messages arrive.
        list.scrollOffset = 60
        #expect(!list.isPinnedToTail)
        let before = try #require(list.frame(ofEntry: 3))
        #expect(before.minY == 2 * row - 60)
        list.entries = entries(1...14)
        #expect(list.scrollOffset == 60)
        #expect(list.frame(ofEntry: 3) == before)
        // Rows dropped from the start do not move the row the user is reading.
        list.entries = entries(3...15)
        #expect(list.frame(ofEntry: 3) == before)
        #expect(list.scrollOffset == 60 - 2 * row)

        // Back at the end it follows again.
        list.scrollOffset = 10_000
        #expect(list.isPinnedToTail)
        list.entries = entries(3...16)
        #expect(try #require(list.frame(ofEntry: 16)).maxY == 100)
        list.scrollOffset = 0
        list.scrollToTail()
        #expect(try #require(list.frame(ofEntry: 16)).maxY == 100)
    }

    @Test func aRowGrowsByWholeLinesForWrappedTextAndForTheLinesUnderIt() throws {
        let row = LogListStyle.rowHeight
        let long = String(repeating: "wrapping words ", count: 12)
        let stack = [LogLine([LogRun("at first")]), LogLine([LogRun("at second")])]
        let list = list(
            [
                LogEntry(id: 1, runs: [LogRun("short")]),
                LogEntry(
                    id: 2,
                    kind: .warning,
                    chip: "CSS",
                    runs: [LogRun(long)],
                    count: 3,
                    trailing: "a.css:1"
                ),
                LogEntry(id: 3, kind: .error, runs: [LogRun("failed")], lines: stack),
            ],
            height: 400
        )
        #expect(try #require(list.frame(ofEntry: 1)).height == row)
        let wrapped = try #require(list.frame(ofEntry: 2)).height
        #expect(wrapped > row)
        #expect((wrapped - row).truncatingRemainder(dividingBy: CodeText.lineHeight) == 0)
        // Open from the start; closing hides the lines and opening shows them again.
        #expect(list.isExpanded(3))
        #expect(try #require(list.frame(ofEntry: 3)).height == row + 2 * CodeText.lineHeight)
        list.setExpanded(false, for: 3)
        #expect(try #require(list.frame(ofEntry: 3)).height == row)
        let rows = try #require(list.accessibilityChildren() as? [NSView])
        let element = try #require(rows.last)
        let expand = #selector(NSView.isAccessibilityExpanded)
        #expect(element.isAccessibilitySelectorAllowed(expand))
        #expect(rows.first?.isAccessibilitySelectorAllowed(expand) == false)
        #expect(!element.isAccessibilityExpanded())
        #expect(element.accessibilityPerformPress())
        #expect(list.isExpanded(3) && element.isAccessibilityExpanded())
        #expect(try #require(list.frame(ofEntry: 3)).height == row + 2 * CodeText.lineHeight)
        // A row without lines has nothing to open.
        #expect((list.accessibilityChildren()?.first as? NSView)?.accessibilityPerformPress() == false)
        list.setExpanded(false, for: 1)
        #expect(list.isExpanded(1))
    }

    @Test func anOwnerDecidesTheDisclosureOfARowAndHearsPressesOnItsLines() throws {
        let row = LogListStyle.rowHeight
        let closed = LogEntry(id: 1, kind: .result, runs: [LogRun("Cart")], disclosure: .closed)
        let list = list([closed], height: 300)
        var presses: [String] = []
        list.onToggle = { entry, line in presses.append("\(entry.base) \(line.map { "\($0.base)" } ?? "-")") }
        var element = try #require(list.accessibilityChildren()?.first as? NSView)
        #expect(!element.isAccessibilityExpanded())
        #expect(element.accessibilityCustomActions() == nil)
        #expect(element.accessibilityPerformPress())
        #expect(presses == ["1 -"])
        // The list does not open such a row by itself.
        list.setExpanded(true, for: 1)
        #expect(try #require(list.frame(ofEntry: 1)).height == row)

        var open = closed
        open.disclosure = .open
        open.lines = [
            LogLine([LogRun("total: 148.5")]),
            LogLine([LogRun("▸ items: Array(2)")], id: "items", name: "items"),
            LogLine([LogRun("0: 1")], depth: 1),
        ]
        list.entries = [open]
        element = try #require(list.accessibilityChildren()?.first as? NSView)
        #expect(element.isAccessibilityExpanded())
        #expect(try #require(list.frame(ofEntry: 1)).height == row + 3 * CodeText.lineHeight)
        #expect(element.accessibilityValue() as? String == "Cart\ntotal: 148.5\n▸ items: Array(2)\n0: 1")
        // Only a line with an id can be pressed, by the action named after it.
        let actions = try #require(element.accessibilityCustomActions())
        #expect(actions.map(\.name) == ["Toggle items"])
        #expect(actions[0].handler?() == true)
        #expect(element.accessibilityPerformPress())
        #expect(presses == ["1 -", "1 items", "1 -"])
    }

    @Test func logTextAndStackLinesAllowCopyWithoutEditingOrClosingTheRow() throws {
        _ = NSApplication.shared
        let entry = LogEntry(
            id: 1,
            runs: [LogRun("read "), LogRun("failed", .error)],
            lines: [LogLine([LogRun("at load")])]
        )
        let list = list([entry])
        let window = NSWindow(
            contentRect: list.bounds,
            styleMask: .borderless,
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = list
        window.contentView?.layoutSubtreeIfNeeded()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for (line, word) in ["failed", "load"].enumerated() {
            let point = NSPoint(x: 80, y: LogListStyle.vertical + (CGFloat(line) + 0.5) * CodeText.lineHeight)
            let field = try #require(list.hitTest(list.convert(point, to: nil)) as? NSTextField)
            #expect(field.isSelectable && !field.isEditable)
            field.selectText(nil)
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.setSelectedRange((editor.string as NSString).range(of: word))
            board.declareTypes(editor.writablePasteboardTypes, owner: nil)
            #expect(editor.writeSelection(to: board, types: editor.writablePasteboardTypes))
            #expect(board.string(forType: .string) == word)
            #expect(list.isExpanded(entry.id))
            let disclosure = NSPoint(x: LogListStyle.leading + LogListStyle.icon + LogListStyle.gap + 2, y: 8)
            #expect(list.hitTest(list.convert(disclosure, to: nil)) === list)
        }
    }

    @Test func theListIsAListOfTextRowsThatReadKindSourceAndText() throws {
        let list = list(
            [
                LogEntry(id: 1, identifier: "row.1", chip: "JS", runs: [LogRun("ready")], trailing: "a.js:4"),
                LogEntry(
                    id: 2,
                    identifier: "row.2",
                    kind: .error,
                    chip: "Network",
                    runs: [LogRun("GET "), LogRun("example.org/items", .primary), LogRun(" failed")],
                    count: 4,
                    lines: [LogLine([LogRun("at load "), LogRun("(a.js:9:2)", .tertiary)])]
                ),
                LogEntry(id: 3, identifier: "row.3", kind: .plain, kindName: "Debug", runs: [LogRun("x")]),
            ]
        )
        list.automationIdentifier = "log"
        #expect(list.isAccessibilityElement())
        #expect(list.accessibilityRole() == .list)
        #expect(list.accessibilityLabel() == "Messages")
        #expect(list.accessibilityIdentifier() == "log")
        #expect(list.accessibilityHelp() == nil)
        let rows = try #require(list.accessibilityChildren() as? [NSView])
        #expect(rows.map { $0.accessibilityRole() } == [.staticText, .staticText, .staticText])
        #expect(rows.map { $0.accessibilityIdentifier() } == ["row.1", "row.2", "row.3"])
        #expect(
            rows.map { $0.accessibilityLabel() } == [
                "Log, JS, ready, a.js:4", "Error, Network, GET example.org/items failed, 4 times", "Debug, x",
            ]
        )
        #expect(rows[1].accessibilityValue() as? String == "GET example.org/items failed\nat load (a.js:9:2)")
        // A row is one element: its chip, text and badge are not met again below it.
        #expect(rows.allSatisfy { $0.accessibilityChildren()?.isEmpty == true })

        list.emptyTitle = "No messages"
        list.emptyMessage = "Output shows up here"
        list.entries = []
        #expect(list.accessibilityChildren()?.isEmpty == true)
        #expect(list.accessibilityHelp() == "No messages. Output shows up here")
    }

    @Test func aPillBarSelectsEnabledPillsAndDescribesEachOne() throws {
        let bar = PillBar(
            [
                PillOption("Console"), PillOption("Network", count: "3", countTone: .error),
                PillOption("Elements", isEnabled: false, help: "Elements comes later"),
            ],
            label: "Tools"
        )
        bar.automationIdentifier = "tools"
        var chosen: [Int] = []
        bar.onChange = { chosen.append($0) }
        bar.select(1)
        bar.select(1)
        bar.select(2)
        bar.select(7)
        #expect(chosen == [1])
        #expect(bar.selectedIndex == 1)
        #expect(bar.pills[2].accessibilityPerformPress() == false)
        #expect(bar.pills[0].accessibilityPerformPress())
        #expect(chosen == [1, 0])

        #expect(bar.accessibilityRole() == .tabGroup)
        #expect(bar.accessibilityLabel() == "Tools")
        #expect(bar.accessibilityValue() as? String == "Console")
        #expect(bar.accessibilitySelectedChildren()?.first as? PillButton === bar.pills[0])
        #expect(bar.pills.map { $0.accessibilityRole() } == [.radioButton, .radioButton, .radioButton])
        #expect(bar.pills.map { $0.accessibilityLabel() } == ["Console", "Network", "Elements"])
        #expect(bar.pills.map { $0.accessibilityIdentifier() } == ["tools.0", "tools.1", "tools.2"])
        #expect(bar.pills.map { $0.isAccessibilitySelected() } == [true, false, false])
        // A pill with a count has the count as its value; one without says whether it is selected.
        #expect(bar.pills[0].accessibilityValue() as? Int == 1)
        #expect(bar.pills[1].accessibilityValue() as? String == "3")
        #expect(!bar.pills[2].isAccessibilityEnabled())
        #expect(bar.pills[2].accessibilityHelp() == "Elements comes later")
        #expect(
            PillBar([PillOption("All")], label: "Levels", size: .filter).accessibilityRole() == .radioGroup
        )

        // A changed count keeps the pills and lays the bar out for the new width.
        let pill = bar.pills[1]
        let narrow = bar.intrinsicContentSize.width
        bar.options[1].count = "3000"
        #expect(bar.pills[1] === pill)
        #expect(bar.intrinsicContentSize.width > narrow)
        #expect(bar.intrinsicContentSize.height == 24)
    }

    /// A field in a window that is never shown, with the keyboard in it.
    private func editing(_ field: PromptField) throws -> NSTextView {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: .borderless,
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        field.frame = NSRect(x: 0, y: 0, width: 400, height: 32)
        window.contentView?.addSubview(field)
        #expect(field.focus())
        return try #require(field.editor.currentEditor() as? NSTextView)
    }

    private func type(_ text: String, into field: PromptField, _ editor: NSTextView) {
        editor.string = text
        editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        field.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: field.editor)
        )
    }

    @Test func thePromptSubmitsOnReturnAndStepsThroughItsHistory() throws {
        _ = NSApplication.shared
        let field = PromptField(placeholder: "Run", label: "Run code", hint: "↑ history")
        var submitted: [String] = []
        field.onSubmit = { submitted.append($0) }
        var shift = false
        field.shiftIsDown = { shift }
        let editor = try editing(field)
        func send(_ selector: Selector) -> Bool {
            field.control(field.editor, textView: editor, doCommandBy: selector)
        }
        let enter = #selector(NSResponder.insertNewline(_:))
        let up = #selector(NSResponder.moveUp(_:))
        let down = #selector(NSResponder.moveDown(_:))

        // Blank text is not submitted.
        type("   ", into: field, editor)
        #expect(send(enter))
        #expect(submitted.isEmpty)
        for entry in ["1 + 1", "items.length"] {
            type(entry, into: field, editor)
            #expect(send(enter))
            #expect(field.text.isEmpty)
        }
        #expect(submitted == ["1 + 1", "items.length"])
        #expect(field.history.entries == submitted)

        type("dra", into: field, editor)
        #expect(send(up))
        #expect(field.text == "items.length")
        #expect(send(up))
        #expect(field.text == "1 + 1")
        #expect(send(up))
        #expect(field.text == "1 + 1")
        #expect(send(down))
        #expect(send(down))
        #expect(field.text == "dra")

        // Shift-Return starts a new line in place of submitting, and the field grows for it.
        let low = field.height(forWidth: 400)
        #expect(low == 32)
        shift = true
        #expect(send(enter))
        #expect(submitted.count == 2)
        #expect(editor.string == "dra\n")
        type("dra\nft", into: field, editor)
        #expect(field.height(forWidth: 400) > low)
        // In text of several lines the arrows move the caret until it is on the first or last line.
        #expect(!send(up))
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        #expect(!send(down))
        #expect(send(up))
        #expect(field.text == "items.length")
        #expect(!send(#selector(NSResponder.cancelOperation(_:))))
    }

    @Test(
        arguments: [
            ("document.qu", 11, "querySelector", "document.querySelector", 22),
            ("document.", 9, "body", "document.body", 13),
            ("ite", 3, "items", "items", 5),
            ("a + $va - 1", 7, "$value", "a + $value - 1", 10),
            ("x", 40, "xs", "xs", 2),
            ("f(", 2, "arg", "f(arg", 5),
        ]
    )
    func aCompletionReplacesTheWordBeforeTheCaret(
        text: String,
        caret: Int,
        name: String,
        completed: String,
        end: Int
    ) {
        let result = PromptField.completing(text, caret: caret, with: name)
        #expect(result.text == completed)
        #expect(result.caret == end)
    }

    @Test func thePromptOffersCompletionsAboveItAndTabTakesOne() throws {
        _ = NSApplication.shared
        let field = PromptField(placeholder: "Run", label: "Run code")
        field.automationIdentifier = "prompt"
        var queries: [String] = []
        var submitted: [String] = []
        field.onCompletionQuery = { queries.append($0) }
        field.onSubmit = { submitted.append($0) }
        field.shiftIsDown = { false }
        let editor = try editing(field)
        func send(_ selector: Selector) -> Bool {
            field.control(field.editor, textView: editor, doCommandBy: selector)
        }
        let up = #selector(NSResponder.moveUp(_:))
        let down = #selector(NSResponder.moveDown(_:))
        let tab = #selector(NSResponder.insertTab(_:))
        let escape = #selector(NSResponder.cancelOperation(_:))

        // Without a list Tab and Escape are left to the window.
        #expect(!send(tab) && !send(escape))
        type("document.qu", into: field, editor)
        #expect(queries == ["document.qu"])
        field.showCompletions(
            ["querySelector", "querySelectorAll", "queryCommandEnabled"].map {
                PromptCompletion($0, kind: "method")
            }
        )
        field.layoutSubtreeIfNeeded()
        #expect(!field.ghost.isHidden && field.ghost.text == "erySelector")
        #expect(editor.string == "document.qu")
        #expect(field.completions.count == 3 && field.highlightedCompletion == 0)
        #expect(field.completionList.accessibilityLabel() == "Completions")
        #expect(field.completionList.accessibilityIdentifier() == "prompt.completions")
        // The panel around the list is named too, so nothing in the tree is without an identifier.
        #expect(
            (field.completionList.superview as? PanelSurface)?.accessibilityIdentifier()
                == "prompt.completions.panel"
        )
        let rows = try #require(field.completionList.accessibilityChildren() as? [NSView])
        #expect(
            rows.map { $0.accessibilityLabel() } == [
                "querySelector, method", "querySelectorAll, method", "queryCommandEnabled, method",
            ]
        )
        #expect(rows.map { $0.accessibilityIdentifier() }.first == "prompt.completion.0")
        // The arrows move through the list, round its ends, in place of the history.
        #expect(send(up))
        #expect(field.highlightedCompletion == 2)
        #expect(send(down) && send(down))
        #expect(field.highlightedCompletion == 1)
        field.layoutSubtreeIfNeeded()
        #expect(field.ghost.text == "erySelectorAll")
        #expect(field.text == "document.qu")
        #expect(send(tab))
        #expect(field.text == "document.querySelectorAll")
        #expect(editor.selectedRange().location == 25)
        #expect(field.ghost.isHidden)
        #expect(field.completions.isEmpty)

        field.showCompletions((1...12).map { PromptCompletion("entry\($0)") })
        #expect(send(up))
        #expect(field.highlightedCompletion == 11)
        #expect(send(escape))

        // Keep the rest of the line visible, and retire the list if the caret moves.
        editor.setSelectedRange(NSRange(location: 11, length: 0))
        field.showCompletions([PromptCompletion("querySelector")], for: "document.qu")
        field.layoutSubtreeIfNeeded()
        #expect(field.ghost.isHidden && !field.completions.isEmpty)
        editor.setSelectedRange(NSRange(location: 25, length: 0))
        #expect(field.completions.isEmpty)

        // Escape closes the list and keeps the text; typing on closes it and asks again.
        field.showCompletions([PromptCompletion("a")])
        #expect(send(escape))
        #expect(field.completions.isEmpty && field.text == "document.querySelectorAll")
        field.showCompletions([PromptCompletion("a")])
        type("document.querySelectorAll(", into: field, editor)
        #expect(field.completions.isEmpty)
        #expect(queries.last == "document.querySelectorAll(")
        // Return submits what is typed and closes the list.
        field.showCompletions([PromptCompletion("a")])
        #expect(send(#selector(NSResponder.insertNewline(_:))))
        #expect(submitted == ["document.querySelectorAll("] && field.completions.isEmpty)
        // No names, and a field that cannot run anything, show no list.
        field.showCompletions([])
        #expect(field.completions.isEmpty)
        field.disabledReason = "Not available"
        field.showCompletions([PromptCompletion("a")])
        #expect(field.completions.isEmpty)
    }

    @Test func aPromptThatCannotRunAnythingIsDisabledAndSaysWhy() throws {
        _ = NSApplication.shared
        let field = PromptField(placeholder: "Run", label: "Run code")
        field.automationIdentifier = "prompt"
        #expect(field.isEnabled && field.editor.isEnabled)
        #expect(field.editor.accessibilityLabel() == "Run code")
        #expect(field.editor.accessibilityIdentifier() == "prompt")
        #expect(field.editor.cell?.accessibilityRole() == .textField)
        field.disabledReason = "Not available yet"
        var submitted = 0
        field.onSubmit = { _ in submitted += 1 }
        #expect(!field.isEnabled && !field.editor.isEnabled)
        #expect(field.editor.accessibilityHelp() == "Not available yet")
        field.frame = NSRect(x: 0, y: 0, width: 400, height: 32)
        field.refresh()
        #expect(field.editor.placeholderAttributedString?.string == "Not available yet")
        field.editor.stringValue = "1"
        field.submit()
        #expect(submitted == 0)
        field.disabledReason = nil
        field.refresh()
        #expect(field.editor.isEnabled)
        #expect(field.editor.placeholderAttributedString?.string == "Run")
        #expect(field.editor.accessibilityHelp() == nil)
    }

    @Test func theCompactFieldReportsEditsAndEmptiesOnEscape() {
        let field = CompactField(.filter, placeholder: "Filter", label: "Filter messages")
        field.automationIdentifier = "filter"
        #expect(field.intrinsicContentSize.height == 24)
        #expect(field.editor.accessibilityLabel() == "Filter messages")
        #expect(field.editor.accessibilityIdentifier() == "filter")
        let help = "Escape clears the filter."
        field.editor.setAccessibilityHelp(help)
        field.editor.cell?.setAccessibilityHelp(help)
        field.label = "Filter requests"
        #expect(field.editor.accessibilityLabel() == field.label)
        #expect(field.editor.cell?.accessibilityLabel() == field.label)
        #expect(field.editor.accessibilityHelp() == help)
        #expect(field.editor.cell?.accessibilityHelp() == help)

        var changes: [String] = []
        field.onChange = { changes.append($0) }
        let editor = NSTextView()
        let escape = #selector(NSResponder.cancelOperation(_:))
        // Escape in an empty field is left to the owner.
        #expect(!field.control(field.editor, textView: editor, doCommandBy: escape))
        field.text = "price"
        editor.string = "price"
        field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(field.control(field.editor, textView: editor, doCommandBy: escape))
        #expect(field.text.isEmpty)
        #expect(changes == ["price", ""])
    }

    @Test(arguments: Scheme.allCases)
    func renderedFills(scheme: Scheme) throws {
        let root = ThemeRoot(frame: NSRect(x: 0, y: 0, width: 400, height: 260))
        root.appearance = scheme.appearance
        let log = LogList(
            [
                LogEntry(id: 1, chip: "JS", runs: [LogRun("plain")]),
                LogEntry(id: 2, kind: .warning, runs: [LogRun("warning")]),
                LogEntry(id: 3, kind: .error, runs: [LogRun("error")], trailing: "a.js:1"),
            ],
            label: "Messages"
        )
        log.frame = NSRect(x: 0, y: 160, width: 400, height: 100)
        let pills = PillBar([PillOption("First"), PillOption("Second")], label: "Tools")
        pills.frame = NSRect(x: 10, y: 120, width: 200, height: 24)
        let prompt = PromptField(placeholder: "Run", label: "Run code")
        prompt.isEmbedded = true
        prompt.frame = NSRect(x: 0, y: 0, width: 400, height: 32)
        for view in [log, pills, prompt] as [NSView] { root.addSubview(view) }
        let bitmap = try #require(Offscreen.bitmap(of: root))
        let palette = root.theme.palette
        func expectPixel(_ x: Int, _ y: Int, _ expected: RGBA, _ what: String) throws {
            expectClose(try #require(bitmap.rgba(x: x, y: y)), expected, what)
        }
        // Four points in from the leading edge of each row, before its mark; rows are 25 high.
        try expectPixel(4, 12, palette.page, "plain row")
        try expectPixel(4, 37, palette.warningRow.composited(over: palette.page), "warning row")
        try expectPixel(4, 62, palette.errorRow.composited(over: palette.page), "error row")
        try expectPixel(200, 90, palette.page, "list below its rows")
        // Inside the selected pill's leading padding, and the same place in the resting one.
        try expectPixel(14, 128, palette.surface, "selected pill")
        try expectPixel(200, 232, palette.page, "prompt bar")
    }
}
