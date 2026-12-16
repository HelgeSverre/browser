import AppKit
import Interface

/// A filled rectangle in one colour of the palette: a rule, an edge or a bar's backdrop.
@MainActor
final class PaletteFill: NSView {
    private let color: (Palette) -> RGBA

    init(_ color: @escaping (Palette) -> RGBA) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = color(interfaceTheme.palette).cgColor }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// The Console tool of the developer panel: a filter bar, the messages of the document in front
/// and a prompt.
@MainActor
final class ConsoleToolView: NSView {
    static let barHeight: CGFloat = 34
    static let barPadding = Space.x8
    static let barGap = Space.x6
    /// The filter field never gets narrower than this; the levels move under it first.
    static let minimumFilterWidth: CGFloat = 120
    /// The most characters of one message that are drawn. A page can log text of any length.
    static let longestText = 4000

    static let emptyTitle = "No messages"
    static let emptyMessage =
        "Output from the page, uncaught errors and engine diagnostics show up here."
    static let emptyPromptHint = " Type an expression below to run it in the page."
    static let noConsoleTitle = "No console on this page"
    static let noConsoleMessage =
        "The start page and settings run no scripts. Open a web page to see its console."
    static let noConsolePrompt = "Open a web page to run JavaScript"
    static let noMatchTitle = "No messages match the filter"
    static let cannotEvaluate = "Running JavaScript here is not available yet"

    let model: ConsoleModel
    let filter = CompactField(.filter, placeholder: "Filter", label: "Filter messages")
    let levels = PillBar(
        ConsoleModel.LevelFilter.allCases.map { PillOption($0.title) },
        label: "Levels",
        size: .filter
    )
    let log = LogList(label: "Console messages")
    let prompt = PromptField(
        placeholder: "Run JavaScript in this page",
        label: "Run JavaScript in the page",
        hint: "↑ history"
    )
    private let barRule = PaletteFill { $0.rule }
    private let promptRule = PaletteFill { $0.border }

    private var generation = 0
    private(set) var level = ConsoleModel.LevelFilter.all
    /// The rows shown, after the level and the text filter.
    private(set) var shownRows: [ConsoleModel.Row] = []

    init(model: ConsoleModel) {
        self.model = model
        super.init(frame: .zero)
        filter.setAccessibilityIdentifier("console-filter")
        levels.setAccessibilityIdentifier("console-levels")
        log.setAccessibilityIdentifier("console-log")
        prompt.setAccessibilityIdentifier("console-prompt")
        prompt.isEmbedded = true
        filter.onChange = { [weak self] _ in self?.reload() }
        levels.onChange = { [weak self] index in
            self?.level = ConsoleModel.LevelFilter(rawValue: index) ?? .all
            self?.reload()
        }
        prompt.onSubmit = { [weak self] code in
            self?.log.scrollToTail()
            self?.model.submit(code)
        }
        prompt.onHeightChange = { [weak self] in self?.needsLayout = true }
        prompt.onCompletionQuery = { [weak self] text in self?.complete(text) }
        prompt.onCancelCompletion = { [weak self] in
            self?.completing?.cancel()
            self?.completing = nil
        }
        log.onToggle = { [weak self] row, line in self?.toggle(row: row, line: line) }
        for view in [filter, levels, barRule, log, promptRule, prompt] as [NSView] { addSubview(view) }
        reload()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// The elements in reading order, for the panel that holds the tool.
    var parts: [NSView] { [filter, levels, log, prompt] }

    /// Show the model's rows through the filters, with the counts beside each level.
    func reload() {
        if generation != model.generation {
            generation = model.generation
            prompt.discardDraft()
            // Row ids and their disclosure state are local to a document.
            log.entries = []
            log.scrollToTail()
        }
        let matching = ConsoleModel.matching(model.rows, text: filter.text)
        let counts = ConsoleModel.counts(of: matching)
        shownRows = matching.filter(level.includes)
        let hasRows = !model.messages.isEmpty
        levels.options = ConsoleModel.LevelFilter.allCases.map { choice in
            PillOption(
                choice.title,
                // An empty console shows the names alone.
                count: hasRows ? "\(counts[choice])" : nil,
                countTone: choice == .errors ? .error : choice == .warnings ? .warning : .neutral
            )
        }
        let expanded = model.canExpand ? model.expanded : nil
        log.entries = shownRows.map { Self.entry(for: $0, expanded: expanded) }
        needsLayout = true
    }

    func refreshPrompt(isLoading: Bool) {
        guard model.feed != nil else {
            prompt.disabledReason = Self.noConsolePrompt
            (log.emptyTitle, log.emptyMessage) = (Self.noConsoleTitle, Self.noConsoleMessage)
            return
        }
        let reason =
            isLoading ? "Waiting for navigation to finish" : model.canEvaluate ? nil : Self.cannotEvaluate
        if prompt.disabledReason != reason { prompt.disabledReason = reason }
        if !model.messages.isEmpty {
            (log.emptyTitle, log.emptyMessage) = (Self.noMatchTitle, "")
        } else {
            log.emptyTitle = Self.emptyTitle
            log.emptyMessage = Self.emptyMessage + (prompt.isEnabled ? Self.emptyPromptHint : "")
        }
    }

    /// Give the keyboard to the prompt, or to the filter while the prompt cannot run anything.
    func focus() {
        if !prompt.focus() { filter.focus() }
    }

    // MARK: Rows

    /// The identifier of a row for automation.
    static func identifier(of id: UInt64) -> String { "console-row.\(id)" }

    /// Text from the page, cut to a length that can be laid out.
    static func shown(_ text: String) -> String {
        text.count > longestText ? String(text.prefix(longestText)) + "…" : text
    }

    /// A value on one line, coloured by what it is. An accessor is shown as `(…)` and a proxy by
    /// that word: neither is ever asked for more. With `properties`, an array or an object is
    /// followed by the first few of them.
    static func runs(_ preview: ConsoleMessage.Preview, properties: Bool = true) -> [LogRun] {
        let text = shown(preview.text)
        switch preview.kind {
        case .undefined, .null: return [LogRun(text, .tertiary)]
        case .boolean: return [LogRun(text, .keyword)]
        case .number, .bigint: return [LogRun(text, .number)]
        case .string: return [LogRun("\"\(text)\"", .string)]
        case .symbol: return [LogRun(text)]
        case .error: return [LogRun(text, .error)]
        case .proxy: return [LogRun("Proxy")]
        case .accessor: return [LogRun("(…)", .tertiary)]
        case .element: return [LogRun(text, .keyword)]
        case .function:
            guard text.hasPrefix("ƒ ") else { return [LogRun(text)] }
            return [LogRun("ƒ ", .keyword), LogRun(String(text.dropFirst(2)))]
        case .array, .object:
            guard properties, !preview.properties.isEmpty else { return [LogRun(text)] }
            if preview.kind == .array {
                return [LogRun(text + " [")] + arrayItems(preview.properties) + [LogRun("]")]
            }
            var runs = [LogRun(text + " {")]
            for (index, property) in preview.properties.enumerated() {
                if index > 0 { runs.append(LogRun(", ")) }
                runs += [LogRun(shown(property.name), .secondary), LogRun(": ")]
                runs += Self.runs(property.value, properties: false)
            }
            return runs + [LogRun("}")]
        }
    }

    /// Own properties include length and named fields after the ordered indices.
    /// Represent even a very large gap with a single run.
    private static func arrayItems(_ properties: [ConsoleMessage.Property]) -> [LogRun] {
        var runs: [LogRun] = []
        var next: UInt32 = 0
        func append(_ item: [LogRun]) {
            if !runs.isEmpty { runs.append(LogRun(", ")) }
            runs += item
        }
        func gap(to index: UInt32) {
            guard index > next else { return }
            let missing = index - next
            append([LogRun(missing == 1 ? "empty" : "empty × \(missing)", .tertiary)])
        }
        for property in properties {
            if property.name == "length" {
                if let length = UInt32(property.value.text) { gap(to: length) }
                break
            }
            guard let index = UInt32(property.name), index < .max, String(index) == property.name else {
                continue
            }
            gap(to: index)
            append(Self.runs(property.value, properties: false))
            next = index + 1
        }
        return runs
    }

    /// A call of a stack as a line: `at name (place)`.
    static func line(for frame: ConsoleMessage.Frame) -> LogLine {
        var runs = [LogRun("at \(shown(frame.functionName ?? "(anonymous)"))")]
        if let position = frame.position { runs.append(LogRun(" (\(shown(position.fullText)))", .tertiary)) }
        return LogLine(runs)
    }

    /// The properties of an opened value as lines, each set in under the value that holds it. A
    /// property that has properties of its own can be pressed to open it in turn.
    static func lines(
        for properties: [ConsoleMessage.Property],
        expanded: [ConsoleMessage.Handle: [ConsoleMessage.Property]],
        depth: Int = 0
    ) -> [LogLine] {
        properties.flatMap { property -> [LogLine] in
            let handle = property.value.handle
            let children = handle.flatMap { expanded[$0] }
            var runs: [LogRun] = []
            if handle != nil {
                let mark = children == nil ? LogListStyle.closedMark : LogListStyle.openMark
                runs.append(LogRun(mark, .tertiary))
            }
            runs += [LogRun(shown(property.name), .secondary), LogRun(": ")]
            runs += Self.runs(property.value, properties: false)
            let line = LogLine(runs, depth: depth, id: handle, name: shown(property.name))
            return [line] + lines(for: children ?? [], expanded: expanded, depth: depth + 1)
        }
    }

    /// - Parameter expanded: The values the user has opened, or nil when values cannot be opened.
    static func entry(
        for row: ConsoleModel.Row,
        expanded: [ConsoleMessage.Handle: [ConsoleMessage.Property]]? = nil
    ) -> LogEntry {
        let message = row.message
        let kind: LogEntry.Kind =
            switch (message.origin, message.level) {
            case (.input, _): .input
            case (_, .error): .error
            case (.result, _): .result
            case (_, .warn): .warning
            case (_, .info): .info
            case (_, .log), (_, .debug): .plain
            }
        var entry = LogEntry(
            id: row.id,
            identifier: identifier(of: row.id),
            kind: kind,
            kindName: message.origin == .result ? "Result" : message.level == .debug ? "Debug" : nil,
            chip: message.chip,
            runs: message.preview.map { runs($0) } ?? [LogRun(shown(message.summary))],
            count: row.count,
            trailing: message.position.map { shown($0.text) },
            lines: message.frames.map(line)
        )
        // A value that can be opened shows its properties under it; a stack opens by itself.
        if let expanded, let handle = message.preview?.handle {
            let properties = expanded[handle]
            entry.disclosure = properties == nil ? .closed : .open
            entry.lines = lines(for: properties ?? [], expanded: expanded)
        }
        return entry
    }

    /// A press on a row that shows a value, or on one of its properties: open or close that value.
    private func toggle(row id: AnyHashable, line: AnyHashable?) {
        if let handle = line?.base as? ConsoleMessage.Handle {
            model.toggle(handle)
        } else if let row = shownRows.first(where: { AnyHashable($0.id) == id }),
            let handle = row.message.preview?.handle
        {
            model.toggle(handle)
        }
    }

    // MARK: Completion

    /// The question that has not been answered yet.
    private(set) var completing: Task<Void, Never>?

    /// Whether text before the caret is worth completing: it ends in a name or in the dot after one.
    static func wantsCompletion(_ text: String) -> Bool {
        guard let last = text.unicodeScalars.last else { return false }
        return last == "." || last == "_" || last == "$" || CharacterSet.alphanumerics.contains(last)
    }

    private func complete(_ text: String) {
        guard model.feed?.complete != nil, Self.wantsCompletion(text) else { return }
        completing = Task { [weak self, model] in
            guard !Task.isCancelled else { return }
            let names = await model.completions(for: text)
            guard let self, !Task.isCancelled else { return }
            prompt.showCompletions(names, for: text)
        }
    }

    // MARK: Layout

    /// Whether the levels sit on a line of their own under the filter field.
    private var wrapsBar: Bool {
        let needed =
            2 * Self.barPadding + Self.minimumFilterWidth + Self.barGap + levels.intrinsicContentSize.width
        return bounds.width < needed
    }

    override func layout() {
        super.layout()
        let padding = Self.barPadding
        let item = CompactFieldStyle.height
        let levelsWidth = levels.intrinsicContentSize.width
        let inset = ((Self.barHeight - item) / 2).rounded()
        var top: CGFloat
        if wrapsBar {
            filter.frame = NSRect(
                x: padding,
                y: inset,
                width: max(0, bounds.width - 2 * padding),
                height: item
            )
            levels.frame = NSRect(
                x: padding,
                y: filter.frame.maxY + Space.x4,
                width: levelsWidth,
                height: item
            )
            top = levels.frame.maxY + inset
        } else {
            let fieldWidth = max(0, bounds.width - 2 * padding - Self.barGap - levelsWidth)
            filter.frame = NSRect(x: padding, y: inset, width: fieldWidth, height: item)
            levels.frame = NSRect(
                x: filter.frame.maxX + Self.barGap,
                y: inset,
                width: levelsWidth,
                height: item
            )
            top = Self.barHeight
        }
        barRule.frame = NSRect(x: 0, y: top - 1, width: bounds.width, height: 1)
        // The prompt never takes more than half the tool.
        let promptHeight = min(prompt.height(forWidth: bounds.width), max(0, (bounds.height - top) / 2))
        prompt.frame = NSRect(
            x: 0,
            y: bounds.height - promptHeight,
            width: bounds.width,
            height: promptHeight
        )
        promptRule.frame = NSRect(x: 0, y: prompt.frame.minY - 1, width: bounds.width, height: 1)
        log.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, promptRule.frame.minY - top))
    }
}
