import Foundation

/// One entry of a document's console as the shell shows it. Its shape follows the engine's
/// `PageConsole.Entry` field for field, so the adapter only copies.
///
/// Everything that comes from the page is untrusted display text, already bounded by the engine.
/// The shell draws it as plain text and never reads it as markup, a link or formatting.
struct ConsoleMessage: Identifiable, Equatable, Sendable {
    enum Level: String, CaseIterable, Sendable {
        case log, info, debug, warn, error
    }

    enum Origin: Sendable {
        /// Output the page's script asked for.
        case console
        /// An error the page's script did not catch.
        case exception
        /// A note from the engine about the page.
        case diagnostic
        /// Code run at the prompt, and what came back for it. A thrown value is a result at level error.
        case input, result
    }

    /// The part of the page a message is about, named by the chip before its text.
    enum Category: Sendable, CaseIterable {
        case js, css, html, layout, network

        var chip: String {
            switch self {
            case .js: "JS"
            case .css: "CSS"
            case .html: "HTML"
            case .layout: "Layout"
            case .network: "Network"
            }
        }
    }

    /// A place in a source.
    struct Position: Equatable, Sendable {
        var address: String
        /// The short name of the source, as shown.
        var resource: String
        /// Counted from one.
        var line: Int
        var column: Int?

        /// The place as a row shows it at its end, such as `cart.js:18`.
        var text: String { "\(resource):\(line)" }
        /// The place as a stack line shows it, with the column when it is known.
        var fullText: String { column.map { "\(text):\($0)" } ?? text }
    }

    /// One call of a stack. Stacks list the newest call first.
    struct Frame: Equatable, Sendable {
        var functionName: String?
        var position: Position?
    }

    /// A request that failed.
    struct NetworkFailure: Equatable, Sendable {
        var method: String
        var address: String
        var status: Int?
    }

    /// Names a value the document still holds, to ask for its properties. It means nothing outside
    /// the feed it came from.
    struct Handle: Hashable, Sendable {
        private let base: any Sendable
        private let hash: Int
        private let matches: @Sendable (any Sendable) -> Bool

        init<Base: Hashable & Sendable>(_ base: Base) {
            self.base = base
            hash = base.hashValue
            matches = { ($0 as? Base) == base }
        }

        /// The engine's own handle, for the adapter to hand back.
        func base<Base>(as type: Base.Type) -> Base? { base as? Base }

        static func == (lhs: Handle, rhs: Handle) -> Bool { lhs.matches(rhs.base) }
        func hash(into hasher: inout Hasher) { hasher.combine(hash) }
    }

    /// A value as the engine describes it without running any code of the page.
    struct Preview: Equatable, Sendable {
        enum Kind: Sendable, CaseIterable {
            case undefined, null, boolean, number, bigint, string, symbol, function, array, object, element,
                error, proxy, accessor
        }

        var kind: Kind
        var text: String
        /// Set when the value has properties that can be asked for.
        var handle: Handle?
        /// The first few properties, for the value on one line.
        var properties: [Property] = []
    }

    struct Property: Equatable, Sendable {
        var name: String
        var value: Preview
    }

    let id: UInt64
    let level: Level
    let origin: Origin
    /// The whole message as text. Rows fall back to it when nothing more precise is present.
    let text: String
    var category = Category.js
    var position: Position?
    var frames: [Frame] = []
    /// The class of an error, from a fixed list, and its message.
    var errorClass: String?
    var message: String?
    /// Time since the document started. The console does not show it yet.
    var offset = Duration.zero
    var network: NetworkFailure?
    var preview: Preview?

    /// Whether the row belongs to the prompt and not to the page's own output.
    var isFromPrompt: Bool { origin == .input || origin == .result }

    /// The text of the chip that names where the message came from. Prompt rows have none.
    var chip: String? { isFromPrompt ? nil : category.chip }

    /// What the row says: a failed request, an uncaught error by class and message, or the text.
    var summary: String {
        if let network {
            return ["\(network.method) \(network.address)", network.status.map(String.init)]
                .compactMap { $0 }.joined(separator: "  ")
        }
        if let errorClass {
            let named = [errorClass, message].compactMap { $0 }.joined(separator: ": ")
            return origin == .exception ? "Uncaught \(named)" : named
        }
        return text
    }

    /// Only fold rows whose displayed details match, including the full stack.
    /// What the prompt ran is never folded together.
    func repeats(_ other: ConsoleMessage) -> Bool {
        !isFromPrompt && level == other.level && origin == other.origin && text == other.text
            && category == other.category && position == other.position && frames == other.frames
            && errorClass == other.errorClass && message == other.message && network == other.network
            && preview == other.preview
    }
}

/// The console of one document, as the shell reads it. A tab has a new feed for each document and
/// none for a page the shell draws itself.
///
/// ADAPTER POINT (#346, #349, #350): the engine's console is not on this branch. When it is, the
/// one place to connect it is an initializer beside this type that takes the page's `PageConsole`
/// and the viewport's `Content` actor, and binds:
/// - `snapshot` to `PageConsole.snapshot`, copying each `Entry` to a `ConsoleMessage`;
/// - `updates` and `clear` to `PageConsole.updates()` and `PageConsole.clear()`;
/// - `evaluate` to `Page.evaluateConsole(_:in:session:)`, whose `Page.TaskUpdate` goes to the tab
///   as any other task update does;
/// - `expand` to `Page.expandConsole(_:)`, with `Handle` wrapping `PageConsole.Handle`;
/// - `complete` to `Page.completeConsole(_:in:)`.
/// `BrowserTab` then sets `console` where it is marked, from the page its content has loaded.
struct ConsoleFeed: Sendable {
    /// The entries kept, oldest first.
    var snapshot: @Sendable () -> [ConsoleMessage]
    /// Signals at once and then after each change. A reader takes `snapshot` on each signal.
    var updates: @Sendable () -> AsyncStream<Void>
    var clear: @Sendable () -> Void
    /// Runs code in the document. What was run and what came back arrive as entries of the feed,
    /// with origin input and result. Cancelling the task that waits stops the run. Nil while the
    /// engine cannot run code.
    var evaluate: (@Sendable (String) async -> Void)?
    /// One level of a value's own properties. Nil for a value of a document that is gone.
    var expand: (@Sendable (ConsoleMessage.Handle) async -> [ConsoleMessage.Property]?)?
    /// The names that complete an expression.
    var complete: (@Sendable (String) async -> [String])?
}

/// The rows of the console for the tab in front: the document's entries in the order they came.
/// It follows one feed at a time and stops listening to it when another replaces it.
@MainActor
final class ConsoleModel {
    struct Row: Equatable, Identifiable {
        /// The id of the first entry the row stands for.
        var id: UInt64 { message.id }
        var message: ConsoleMessage
        /// How many entries in a row this one stands for.
        var count = 1
    }

    enum LevelFilter: Int, CaseIterable {
        case all, errors, warnings, logs

        var title: String {
            switch self {
            case .all: "All"
            case .errors: "Errors"
            case .warnings: "Warnings"
            case .logs: "Logs"
            }
        }

        /// Whether a row is shown under this choice. What the prompt ran shows only under All.
        func includes(_ row: Row) -> Bool {
            guard self != .all else { return true }
            guard !row.message.isFromPrompt else { return false }
            return switch row.message.level {
            case .error: self == .errors
            case .warn: self == .warnings
            case .log, .info, .debug: self == .logs
            }
        }
    }

    /// How many rows each level choice shows.
    struct Counts: Equatable {
        var all = 0
        var errors = 0
        var warnings = 0
        var logs = 0

        subscript(filter: LevelFilter) -> Int {
            switch filter {
            case .all: all
            case .errors: errors
            case .warnings: warnings
            case .logs: logs
            }
        }
    }

    private(set) var feed: ConsoleFeed?
    /// Every entry in the order it arrived, before repeats are folded together.
    private(set) var messages: [ConsoleMessage] = []
    /// The properties of each value the user has opened.
    private(set) var expanded: [ConsoleMessage.Handle: [ConsoleMessage.Property]] = [:]
    /// The task that listens to the feed. It ends when the feed is replaced.
    private(set) var subscription: Task<Void, Never>?
    /// The runs of code and the requests for properties that have not come back yet.
    private(set) var pending: [Int: Task<Void, Never>] = [:]
    /// Called after the rows changed.
    var onChange: (() -> Void)?

    private var nextTask = 0
    /// The newest run of code, which the next one waits for.
    private var lastRun: Task<Void, Never>?
    /// Counts the feeds followed, so that what comes back for an earlier one is dropped.
    private(set) var generation = 0
    private var expanding: [ConsoleMessage.Handle: Task<Void, Never>] = [:]

    var canEvaluate: Bool { feed?.evaluate != nil }
    var canExpand: Bool { feed?.expand != nil }

    /// The rows as shown: entries that repeat the one before them are folded into it.
    var rows: [Row] { Self.coalesced(messages) }

    /// Follow another feed, or none. The rows of the one before are dropped with it, and what was
    /// still running for it is stopped.
    func attach(_ feed: ConsoleFeed?) {
        generation += 1
        subscription?.cancel()
        subscription = nil
        for task in pending.values { task.cancel() }
        pending = [:]
        expanding = [:]
        lastRun = nil
        messages = []
        expanded = [:]
        self.feed = feed
        guard let feed else {
            onChange?()
            return
        }
        // The rows are right before the first signal comes, so a tab switch shows them at once.
        reload()
        let generation = generation
        subscription = Task { [weak self] in
            for await _ in feed.updates() {
                guard let self, !Task.isCancelled, self.generation == generation else { return }
                self.reload()
            }
        }
    }

    private func reload() {
        guard let feed else { return }
        messages = feed.snapshot()
        pruneExpansions()
        onChange?()
    }

    /// A row can disappear while a property request is in flight. Closing
    /// a parent also retires the requests for all its visible descendants.
    private func pruneExpansions() {
        guard !expanded.isEmpty || !expanding.isEmpty else { return }
        var shown = Set<ConsoleMessage.Handle>()
        func collect(_ preview: ConsoleMessage.Preview) {
            guard let handle = preview.handle, shown.insert(handle).inserted else { return }
            for property in expanded[handle] ?? [] { collect(property.value) }
        }
        for message in messages { message.preview.map(collect) }
        expanded = expanded.filter { shown.contains($0.key) }
        for handle in expanding.keys where !shown.contains(handle) {
            expanding.removeValue(forKey: handle)?.cancel()
        }
    }

    /// Empty the document's console.
    func clear() {
        guard let feed else { return }
        feed.clear()
        reload()
    }

    /// Start work for the feed that is followed now. Its outcome is dropped when another feed has
    /// replaced this one by the time it comes back.
    @discardableResult
    private func start(_ work: @escaping @MainActor (ConsoleModel) async -> Void) -> Task<Void, Never> {
        nextTask += 1
        let key = nextTask
        let generation = generation
        let task = Task { [weak self] in
            guard let model = self else { return }
            if !Task.isCancelled { await work(model) }
            if model.generation == generation { model.pending[key] = nil }
        }
        pending[key] = task
        return task
    }

    /// Run code from the prompt. What was run and what came back arrive through the feed.
    func submit(_ code: String) {
        guard let evaluate = feed?.evaluate else { return }
        // One run at a time, in the order entered, so each answer follows its own input.
        let earlier = lastRun
        lastRun = start { _ in
            await earlier?.value
            if !Task.isCancelled { await evaluate(code) }
        }
    }

    /// Show the properties of a value, or hide them again.
    func toggle(_ handle: ConsoleMessage.Handle) {
        if let request = expanding.removeValue(forKey: handle) {
            request.cancel()
            return
        }
        if expanded.removeValue(forKey: handle) != nil {
            pruneExpansions()
            onChange?()
            return
        }
        guard let expand = feed?.expand else { return }
        expanding[handle] = start { model in
            let properties = await expand(handle)
            guard !Task.isCancelled else { return }
            model.expanding[handle] = nil
            guard let properties else { return }
            model.expanded[handle] = properties
            model.onChange?()
        }
    }

    /// Discard names from a document which was replaced during the request.
    func completions(for expression: String) async -> [String] {
        guard let complete = feed?.complete else { return [] }
        let generation = generation
        let names = await complete(expression)
        return generation == self.generation ? names : []
    }

    // MARK: Rows

    static func coalesced(_ messages: [ConsoleMessage]) -> [Row] {
        var rows: [Row] = []
        for message in messages {
            if let last = rows.last, message.repeats(last.message) {
                rows[rows.count - 1].count += 1
            } else {
                rows.append(Row(message: message))
            }
        }
        return rows
    }

    /// The text a row is searched by: what it shows, with its chip, its place and its stack.
    static func searchText(of row: Row) -> String {
        let message = row.message
        let frames = message.frames.compactMap(\.functionName)
        return
            ([message.chip, message.summary, message.text, message.position?.text].compactMap { $0 } + frames)
            .joined(separator: "\n")
    }

    /// The rows whose text contains `text`, whatever its case. Blank text keeps every row.
    static func matching(_ rows: [Row], text: String) -> [Row] {
        let wanted = text.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return rows }
        return rows.filter { searchText(of: $0).range(of: wanted, options: .caseInsensitive) != nil }
    }

    static func counts(of rows: [Row]) -> Counts {
        var counts = Counts()
        for row in rows {
            counts.all += 1
            if LevelFilter.errors.includes(row) { counts.errors += 1 }
            if LevelFilter.warnings.includes(row) { counts.warnings += 1 }
            if LevelFilter.logs.includes(row) { counts.logs += 1 }
        }
        return counts
    }
}
