import AppKit
import Carbon.HIToolbox
import Interface
import Profile
import Synchronization
import Testing

@testable import Browser

/// A console that tests fill by hand. It behaves as the engine's does: it signals at once and
/// after each change, and what the prompt runs comes back as entries of its own.
final class FakeConsole: Sendable {
    private struct State {
        var entries: [ConsoleMessage] = []
        var nextID: UInt64 = 1
        var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
        var cleared = 0
        var evaluated: [String] = []
        var results: [String: ConsoleMessage.Preview] = [:]
        var properties: [ConsoleMessage.Handle: [ConsoleMessage.Property]] = [:]
        var names: [String: [PromptCompletion]] = [:]
    }

    private let state = Mutex(State())

    var entries: [ConsoleMessage] { state.withLock { $0.entries } }
    var cleared: Int { state.withLock { $0.cleared } }
    var evaluated: [String] { state.withLock { $0.evaluated } }
    /// How many readers are listening now.
    var subscriptions: Int { state.withLock { $0.listeners.count } }

    private func change(_ body: (inout State) -> Void) {
        let listeners = state.withLock { state in
            body(&state)
            return Array(state.listeners.values)
        }
        for listener in listeners { listener.yield() }
    }

    @discardableResult
    func log(
        _ level: ConsoleMessage.Level,
        _ text: String,
        origin: ConsoleMessage.Origin = .console,
        _ adjust: (inout ConsoleMessage) -> Void = { _ in }
    ) -> UInt64 {
        var id: UInt64 = 0
        change { state in
            id = state.nextID
            state.nextID += 1
            var message = ConsoleMessage(id: id, level: level, origin: origin, text: text)
            adjust(&message)
            state.entries.append(message)
        }
        return id
    }

    /// Forget the oldest entries, as a full buffer does.
    func dropFirst(_ count: Int) { change { $0.entries.removeFirst(count) } }

    func answer(_ code: String, with preview: ConsoleMessage.Preview) {
        state.withLock { $0.results[code] = preview }
    }

    func setProperties(_ properties: [ConsoleMessage.Property], of handle: ConsoleMessage.Handle) {
        state.withLock { $0.properties[handle] = properties }
    }

    func complete(_ expression: String, with names: [PromptCompletion]) {
        state.withLock { $0.names[expression] = names }
    }

    /// The feed of this console. `prompt` is whether it can run code, open values and complete.
    func feed(prompt: Bool = true) -> ConsoleFeed {
        var feed = ConsoleFeed(
            snapshot: { [self] in entries },
            updates: { [self] in
                let (stream, continuation) = AsyncStream<Void>.makeStream(
                    bufferingPolicy: .bufferingNewest(1)
                )
                let id = UUID()
                continuation.onTermination = { [weak self] _ in
                    self?.state.withLock { $0.listeners[id] = nil }
                }
                state.withLock { $0.listeners[id] = continuation }
                continuation.yield()
                return stream
            },
            clear: { [self] in
                change { state in
                    state.cleared += 1
                    state.entries.removeAll()
                }
            }
        )
        guard prompt else { return feed }
        feed.evaluate = { [self] code in
            let preview = state.withLock { state in
                state.evaluated.append(code)
                return state.results[code]
            }
            log(.log, code, origin: .input)
            if let preview {
                log(.log, preview.text, origin: .result) { $0.preview = preview }
            } else {
                let failure = "ReferenceError: \(code) is not defined"
                log(.error, failure, origin: .result) {
                    $0.preview = ConsoleMessage.Preview(kind: .error, text: failure)
                }
            }
        }
        feed.expand = { [self] handle in state.withLock { $0.properties[handle] } }
        feed.complete = { [self] expression in state.withLock { $0.names[expression] ?? [] } }
        return feed
    }
}

@Suite("Developer panel layout")
struct DeveloperPanelLayoutTests {
    typealias Layout = DeveloperPanelLayout

    @Test func thePanelTakesItsRoomFromThePageAtTheBottomOrTheTrailingSide() {
        let room = CGSize(width: 1000, height: 700)
        let closed = Layout.frames(in: room, dock: nil, size: 400)
        #expect(closed.page == CGRect(x: 0, y: 0, width: 1000, height: 700) && closed.panel == nil)
        let bottom = Layout.frames(in: room, dock: .bottom, size: 400)
        #expect(bottom.page == CGRect(x: 0, y: 0, width: 1000, height: 300))
        #expect(bottom.panel == CGRect(x: 0, y: 300, width: 1000, height: 400))
        let side = Layout.frames(in: room, dock: .side, size: 480)
        #expect(side.page == CGRect(x: 0, y: 0, width: 520, height: 700))
        #expect(side.panel == CGRect(x: 520, y: 0, width: 480, height: 700))
    }

    @Test(
        arguments: [
            // Asked for, the room on the panel's axis, shown.
            (Layout.Dock.bottom, 400.0, 700.0, 400.0), (.bottom, 50, 700, 140), (.bottom, 900, 700, 580),
            (.bottom, 400, 300, 180), (.bottom, 400, 200, 140), (.bottom, 400, 100, 100),
            (.side, 480, 1000, 480), (.side, 10, 1000, 320), (.side, 2000, 1000, 760), (.side, 480, 500, 320),
            (.side, 480, 200, 200),
        ] as [(Layout.Dock, Double, Double, Double)]
    )
    func theShownSizeLeavesThePageRoomAndNeverGoesUnderThePanelsMinimum(
        dock: Layout.Dock,
        asked: Double,
        extent: Double,
        shown: Double
    ) {
        #expect(Layout.fitted(CGFloat(asked), dock: dock, extent: CGFloat(extent)) == CGFloat(shown))
    }

    @Test func aStoredSizeThatIsNoSizeTakesTheDefault() {
        #expect(Layout.size(for: 400, dock: .bottom) == 400)
        #expect(Layout.size(for: 512.5, dock: .side) == 512.5)
        #expect(Layout.size(for: 0, dock: .bottom) == 140)
        #expect(Layout.size(for: -30, dock: .side) == 320)
        for broken in [Double.nan, .infinity, -.infinity] {
            #expect(Layout.size(for: broken, dock: .bottom) == 400)
            #expect(Layout.size(for: broken, dock: .side) == 480)
        }
    }

    @MainActor @Test func draggingTheInnerEdgeAwayFromThePanelMakesItLarger() {
        // Window coordinates point up: a panel at the bottom grows as its top edge goes up.
        let up = NSPoint(x: 30, y: 25)
        #expect(DeveloperPanelResizer.size(from: 400, movedBy: up, dock: .bottom) == 425)
        #expect(DeveloperPanelResizer.size(from: 400, movedBy: up, dock: .side) == 370)
    }
}

@MainActor
@Suite("Console model")
struct ConsoleModelTests {
    private func message(
        _ id: UInt64,
        _ level: ConsoleMessage.Level,
        _ text: String,
        origin: ConsoleMessage.Origin = .console
    ) -> ConsoleMessage {
        ConsoleMessage(id: id, level: level, origin: origin, text: text)
    }

    @Test func rowsFollowTheFeedInOrder() async {
        let console = FakeConsole()
        console.log(.log, "first")
        console.log(.error, "second")
        let model = ConsoleModel()
        var changes = 0
        model.onChange = { changes += 1 }
        model.attach(console.feed())
        // What the feed already holds shows before its first signal.
        #expect(model.rows.map(\.message.text) == ["first", "second"])
        console.log(.warn, "third")
        await eventually { model.rows.count == 3 }
        #expect(model.rows.map(\.message.text) == ["first", "second", "third"])
        #expect(changes >= 2)
        // Entries the feed dropped go from the start.
        console.dropFirst(2)
        await eventually { model.rows.count == 1 }
        #expect(model.rows.map(\.message.text) == ["third"])
    }

    @Test(arguments: [false, true])
    func aDelayedSignalPublishesOnlyNewConsoleState(appended: Bool) async {
        let console = FakeConsole()
        console.log(.log, "first")
        let (updates, signal) = AsyncStream<Void>.makeStream()
        var feed = console.feed()
        feed.updates = { updates }
        let model = ConsoleModel()
        model.attach(feed)
        var changed = false
        model.onChange = { changed = true }

        // A message can arrive between the immediate snapshot and the first signal.
        if appended { console.log(.warn, "second") }
        signal.yield()
        signal.finish()
        await model.subscription?.value
        #expect(changed == appended)
        #expect(model.messages == console.entries)

        // Replacing the feed still tells the view to reset its draft when the entries match.
        changed = false
        model.attach(console.feed())
        #expect(changed)
        model.attach(nil)
    }

    @Test func consecutiveRepeatsFoldIntoOneRowWithACount() {
        let place = ConsoleMessage.Position(address: "https://example.org/a.js", resource: "a.js", line: 4)
        var elsewhere = message(6, .warn, "slow")
        elsewhere.position = place
        var styled = message(7, .warn, "slow")
        styled.position = place
        styled.category = .css
        let rows = ConsoleModel.coalesced([
            message(1, .warn, "slow"), message(2, .warn, "slow"), message(3, .warn, "slow"),
            message(4, .error, "slow"), message(5, .warn, "slow"), elsewhere, styled,
            message(8, .warn, "slow", origin: .diagnostic), message(9, .warn, "slower"),
            message(10, .log, "x", origin: .input), message(11, .log, "x", origin: .input),
        ])
        // A change of level, place, category, origin or text starts a new row, and so does every prompt row.
        #expect(rows.map(\.id) == [1, 4, 5, 6, 7, 8, 9, 10, 11])
        #expect(rows.map(\.count) == [3, 1, 1, 1, 1, 1, 1, 1, 1])

        var error = message(12, .error, "TypeError", origin: .exception)
        error.position = place
        error.errorClass = "TypeError"
        error.message = "first"
        var other = error
        other.message = "second"
        var caller = other
        caller.frames = [.init(functionName: "read", position: place)]
        #expect(ConsoleModel.coalesced([error, other, caller, caller]).map(\.count) == [1, 1, 2])
    }

    @Test func levelsAndTextFilterRowsAndCountThem() {
        var failed = message(5, .error, "request failed")
        failed.category = .network
        failed.position = ConsoleMessage.Position(address: "", resource: "cart.js", line: 31)
        let rows = ConsoleModel.coalesced([
            message(1, .log, "ready"), message(2, .info, "Ready again"), message(3, .debug, "tick"),
            message(4, .warn, "slow"), failed, message(6, .log, "1 + 1", origin: .input),
            message(7, .error, "ReferenceError", origin: .result),
        ])
        #expect(
            ConsoleModel.counts(of: rows) == ConsoleModel.Counts(all: 7, errors: 1, warnings: 1, logs: 3)
        )
        func ids(_ filter: ConsoleModel.LevelFilter) -> [UInt64] { rows.filter(filter.includes).map(\.id) }
        #expect(ids(.all) == [1, 2, 3, 4, 5, 6, 7])
        #expect(ids(.errors) == [5])
        #expect(ids(.warnings) == [4])
        // Info and debug count as logs; what the prompt ran shows only under All.
        #expect(ids(.logs) == [1, 2, 3])
        #expect(ConsoleModel.matching(rows, text: "READY").map(\.id) == [1, 2])
        #expect(ConsoleModel.matching(rows, text: "  ").count == 7)
        // The chip and the place are searched too.
        #expect(ConsoleModel.matching(rows, text: "network").map(\.id) == [5])
        #expect(ConsoleModel.matching(rows, text: "cart.js:31").map(\.id) == [5])
        #expect(ConsoleModel.matching(rows, text: "absent").isEmpty)
    }

    @Test func clearEmptiesTheFeedAndTheRows() async {
        let console = FakeConsole()
        console.log(.log, "one")
        let model = ConsoleModel()
        model.attach(console.feed())
        model.clear()
        #expect(console.cleared == 1)
        #expect(model.rows.isEmpty)
        console.log(.log, "two")
        await eventually { !model.rows.isEmpty }
        #expect(model.rows.map(\.message.text) == ["two"])
        // Without a feed there is nothing to clear.
        model.attach(nil)
        model.clear()
        #expect(console.cleared == 1)
    }

    @Test func anotherFeedReplacesTheRowsAndEndsTheSubscription() async {
        let first = FakeConsole()
        let second = FakeConsole()
        first.log(.error, "from the first")
        second.log(.log, "from the second")
        let model = ConsoleModel()
        model.attach(first.feed())
        await eventually { first.subscriptions == 1 }
        #expect(first.subscriptions == 1)

        model.attach(second.feed())
        #expect(model.rows.map(\.message.text) == ["from the second"])
        await eventually { first.subscriptions == 0 }
        #expect(first.subscriptions == 0)
        // The first feed is no longer heard.
        first.log(.error, "late")
        second.log(.log, "more")
        await eventually { model.rows.count == 2 }
        #expect(model.rows.map(\.message.text) == ["from the second", "more"])

        model.attach(nil)
        await eventually { second.subscriptions == 0 }
        #expect(second.subscriptions == 0)
        #expect(model.rows.isEmpty && model.subscription == nil && model.feed == nil)
    }

    @Test func thePromptRunsCodeThroughTheFeedWhichEchoesItAndAnswers() async {
        let console = FakeConsole()
        console.answer("1 + 1", with: ConsoleMessage.Preview(kind: .number, text: "2"))
        let model = ConsoleModel()
        // A feed that cannot run code leaves the prompt without effect.
        model.attach(console.feed(prompt: false))
        #expect(!model.canEvaluate && !model.canExpand)
        model.submit("1 + 1")
        #expect(model.pending.isEmpty && console.evaluated.isEmpty)

        model.attach(console.feed())
        #expect(model.canEvaluate && model.canExpand)
        model.submit("1 + 1")
        model.submit("missing")
        await eventually { model.rows.count == 4 }
        #expect(console.evaluated == ["1 + 1", "missing"])
        // The model adds no rows of its own: the input and the result are the feed's entries.
        #expect(model.rows.map(\.message.origin) == [.input, .result, .input, .result])
        #expect(
            model.rows.map(\.message.text) == [
                "1 + 1", "2", "missing", "ReferenceError: missing is not defined",
            ]
        )
        #expect(model.rows.map(\.message.level) == [.log, .log, .log, .error])
        await eventually { model.pending.isEmpty }
        #expect(model.pending.isEmpty)
    }

    @Test func aValueOpensToOneLevelOfPropertiesAndClosesAgain() async {
        let console = FakeConsole()
        let cart = ConsoleMessage.Handle("cart")
        let items = ConsoleMessage.Handle("items")
        let gone = ConsoleMessage.Handle("gone")
        console.setProperties(
            [
                ConsoleMessage.Property(
                    name: "items",
                    value: ConsoleMessage.Preview(kind: .array, text: "Array(2)", handle: items)
                )
            ],
            of: cart
        )
        console.setProperties([], of: items)
        console.answer("cart", with: ConsoleMessage.Preview(kind: .object, text: "Cart", handle: cart))
        let model = ConsoleModel()
        model.attach(console.feed())
        model.submit("cart")
        await eventually { model.rows.count == 2 }

        model.toggle(cart)
        await eventually { model.expanded[cart] != nil }
        #expect(model.expanded[cart]?.map(\.name) == ["items"])
        model.toggle(items)
        await eventually { model.expanded[items] != nil }
        #expect(model.expanded[items] == [])
        // A value of a document that is gone has nothing to show and stays closed.
        model.toggle(gone)
        await eventually { model.pending.isEmpty }
        #expect(model.expanded[gone] == nil)
        model.toggle(cart)
        #expect(model.expanded[cart] == nil)
        // Clearing the rows forgets what was open under them.
        model.clear()
        #expect(model.expanded.isEmpty)
    }

    @Test func aSecondPressOrClearDiscardsPendingExpansion() async {
        let console = FakeConsole()
        let handle = ConsoleMessage.Handle(1)
        console.log(.log, "Object", origin: .result) {
            $0.preview = .init(kind: .object, text: "Object", handle: handle)
        }
        console.setProperties([], of: handle)
        let model = ConsoleModel()
        model.attach(console.feed())
        model.toggle(handle)
        model.toggle(handle)
        await eventually { model.pending.isEmpty }
        #expect(model.expanded.isEmpty)
        model.toggle(handle)
        model.clear()
        await eventually { model.pending.isEmpty }
        #expect(model.expanded.isEmpty)
    }

    @Test func handlesCompareByWhatTheyWrap() {
        #expect(ConsoleMessage.Handle("a") == ConsoleMessage.Handle("a"))
        #expect(ConsoleMessage.Handle("a") != ConsoleMessage.Handle("b"))
        #expect(ConsoleMessage.Handle(1) != ConsoleMessage.Handle("1"))
        #expect(Set([ConsoleMessage.Handle(7), ConsoleMessage.Handle(7)]).count == 1)
        #expect(ConsoleMessage.Handle(7).base(as: Int.self) == 7)
        #expect(ConsoleMessage.Handle(7).base(as: String.self) == nil)
    }

    @Test func aRowShowsWhatTheEntryCarriesAndNothingItDoesNot() {
        func entry(_ message: ConsoleMessage, count: Int = 1) -> LogEntry {
            ConsoleToolView.entry(for: ConsoleModel.Row(message: message, count: count))
        }
        // The fields every console supplies: a chip for script, no place, no lines.
        let plain = entry(message(3, .log, "ready"))
        #expect(plain.kind == .plain && plain.chip == "JS" && plain.trailing == nil && plain.lines.isEmpty)
        #expect(plain.identifier == "console-row.3" && plain.count == 1 && plain.disclosure == nil)
        #expect(entry(message(1, .debug, "x")).kindName == "Debug")
        #expect(entry(message(1, .info, "x")).kind == .info)
        #expect(entry(message(1, .warn, "x"), count: 4).count == 4)
        #expect(entry(message(1, .error, "x", origin: .diagnostic)).chip == "JS")

        var failure = message(4, .error, "fallback text", origin: .exception)
        failure.category = .js
        failure.errorClass = "TypeError"
        failure.message = "price.toFixed is not a function"
        failure.position = ConsoleMessage.Position(address: "", resource: "cart.js", line: 42, column: 18)
        failure.frames = [
            ConsoleMessage.Frame(functionName: "formatPrice", position: failure.position),
            ConsoleMessage.Frame(functionName: nil, position: nil),
        ]
        let uncaught = entry(failure)
        #expect(uncaught.kind == .error && uncaught.trailing == "cart.js:42")
        #expect(uncaught.text == "Uncaught TypeError: price.toFixed is not a function")
        #expect(uncaught.lines.map(\.text) == ["at formatPrice (cart.js:42:18)", "at (anonymous)"])
        #expect(uncaught.lines[0].runs.last?.tone == .tertiary)
        failure.errorClass = "Error"
        failure.message = "failed"
        #expect(entry(failure).text == "Uncaught Error: failed")
        failure.errorClass = nil
        #expect(entry(failure).text == "Uncaught failed")

        var request = message(5, .error, "fallback", origin: .diagnostic)
        request.category = .network
        request.network = ConsoleMessage.NetworkFailure(
            method: "GET",
            address: "example.org/api/prices",
            status: 404
        )
        #expect(entry(request).text == "GET example.org/api/prices  404" && entry(request).chip == "Network")
        request.network?.status = nil
        #expect(entry(request).text == "GET example.org/api/prices")
        for (category, chip) in zip(
            ConsoleMessage.Category.allCases,
            ["JS", "CSS", "HTML", "Layout", "Network"]
        ) {
            var styled = message(1, .warn, "x", origin: .diagnostic)
            styled.category = category
            #expect(entry(styled).chip == chip)
        }

        // What the prompt ran has no chip; a thrown value is an error row that reads as a result.
        let input = entry(message(6, .log, "cart", origin: .input))
        #expect(input.kind == .input && input.chip == nil)
        let thrown = entry(message(7, .error, "TypeError: no", origin: .result))
        #expect(thrown.kind == .error && thrown.kindName == "Result" && thrown.chip == nil)
    }

    @Test func textFromThePageIsShownAsItIs() {
        let hostile = "<b onclick=\"x()\">bold</b> https://example.org/?q=1 %@ \u{202E}"
        let row = ConsoleModel.Row(message: message(1, .log, hostile))
        let entry = ConsoleToolView.entry(for: row)
        // One run, in the row's own colour, holding the text unchanged.
        #expect(entry.runs == [LogRun(hostile)])
        let long = String(repeating: "x", count: 4050)
        let logged = ConsoleToolView.entry(for: ConsoleModel.Row(message: message(2, .log, long)))
        #expect(logged.text == long)
    }

    @Test func aPreviewIsColouredByKindAndNeverAsksAnAccessorOrAProxyForMore() {
        typealias Preview = ConsoleMessage.Preview
        func runs(_ kind: Preview.Kind, _ text: String) -> [LogRun] {
            ConsoleToolView.runs(Preview(kind: kind, text: text))
        }
        #expect(runs(.string, "EUR") == [LogRun("\"EUR\"", .string)])
        #expect(runs(.number, "148.5") == [LogRun("148.5", .number)])
        #expect(runs(.bigint, "10") == [LogRun("10", .number)])
        #expect(runs(.boolean, "true") == [LogRun("true", .keyword)])
        #expect(runs(.null, "null") == [LogRun("null", .tertiary)])
        #expect(runs(.undefined, "undefined") == [LogRun("undefined", .tertiary)])
        #expect(runs(.function, "ƒ formatPrice()") == [LogRun("ƒ ", .keyword), LogRun("formatPrice()")])
        #expect(runs(.element, "<div class=\"line\">") == [LogRun("<div class=\"line\">", .keyword)])
        #expect(runs(.error, "TypeError: no") == [LogRun("TypeError: no", .error)])
        #expect(runs(.symbol, "Symbol(id)") == [LogRun("Symbol(id)")])
        // Whatever text they carry, these two are shown by a fixed mark.
        #expect(runs(.accessor, "[Accessor]") == [LogRun("(…)", .tertiary)])
        #expect(runs(.proxy, "anything") == [LogRun("Proxy")])

        let handle = ConsoleMessage.Handle("cart")
        let cart = Preview(
            kind: .object,
            text: "Cart",
            handle: handle,
            properties: [
                ConsoleMessage.Property(name: "total", value: Preview(kind: .number, text: "148.5")),
                ConsoleMessage.Property(name: "label", value: Preview(kind: .accessor, text: "[Accessor]")),
                ConsoleMessage.Property(
                    name: "items",
                    value: Preview(
                        kind: .array,
                        text: "Array(2)",
                        handle: ConsoleMessage.Handle("items"),
                        properties: [
                            ConsoleMessage.Property(name: "0", value: Preview(kind: .number, text: "1"))
                        ]
                    )
                ),
            ]
        )
        #expect(
            ConsoleToolView.runs(cart).map(\.text).joined()
                == "Cart {total: 148.5, label: (…), items: Array(2)}"
        )
        let list = Preview(
            kind: .array,
            text: "Array(2)",
            properties: [
                ConsoleMessage.Property(name: "0", value: Preview(kind: .number, text: "12.5")),
                ConsoleMessage.Property(name: "1", value: Preview(kind: .string, text: "a")),
            ]
        )
        #expect(ConsoleToolView.runs(list).map(\.text).joined() == "Array(2) [12.5, \"a\"]")
        // An array's own length is in its text already. Only what it holds is listed, and a
        // property that is not a place in the array keeps its name.
        func array(_ text: String, _ properties: [(String, String)]) -> String {
            let preview = Preview(
                kind: .array,
                text: text,
                properties: properties.map {
                    ConsoleMessage.Property(name: $0.0, value: Preview(kind: .number, text: $0.1))
                }
            )
            return ConsoleToolView.runs(preview).map(\.text).joined()
        }
        #expect(
            array("Array(3)", [("0", "5"), ("1", "6"), ("2", "7"), ("length", "3")]) == "Array(3) [5, 6, 7]"
        )
        #expect(array("Array(0)", [("length", "0")]) == "Array(0)")
        #expect(array("Array(1)", [("0", "4"), ("length", "1"), ("extra", "9")]) == "Array(1) [4, extra: 9]")

        #expect(
            array("Array(3)", [("1", "7"), ("length", "3"), ("01", "9")])
                == "Array(3) [empty, 7, empty, 01: 9]"
        )

        // A value with a handle is closed until its properties are loaded, then lists them set in by depth.
        var result = message(9, .log, "Cart", origin: .result)
        result.preview = cart
        let row = ConsoleModel.Row(message: result)
        #expect(ConsoleToolView.entry(for: row).disclosure == nil)
        let closed = ConsoleToolView.entry(for: row, expanded: [:])
        #expect(closed.disclosure == .closed && closed.lines.isEmpty && closed.kind == .result)
        let items = ConsoleMessage.Handle("items")
        let open = ConsoleToolView.entry(
            for: row,
            expanded: [
                handle: cart.properties,
                items: [ConsoleMessage.Property(name: "0", value: Preview(kind: .number, text: "1"))],
            ]
        )
        #expect(open.disclosure == .open)
        #expect(open.lines.map(\.text) == ["total: 148.5", "label: (…)", "▾ items: Array(2)", "0: 1"])
        #expect(open.lines.map(\.depth) == [0, 0, 0, 1])
        // Only a property with a handle can be pressed.
        #expect(open.lines.map { $0.id != nil } == [false, false, true, false])
        #expect(open.lines[2].id == AnyHashable(items) && open.lines[2].name == "items")
    }

    @Test func completionIsAskedOnlyAfterANameOrADot() {
        for text in ["document.qu", "document.", "a", "x_", "$", "items[0].na"] {
            #expect(ConsoleToolView.wantsCompletion(text), "\(text)")
        }
        for text in ["", "1 + ", "call(", "a b ", "'text'", "x;"] {
            #expect(!ConsoleToolView.wantsCompletion(text), "\(text)")
        }
    }
}

extension ViewportTests {
    /// The window's content view, which places the page and the panel.
    private func chrome(of window: BrowserWindow) throws -> ChromeView {
        try #require(window.developer.chrome)
    }

    @Test(
        arguments: [Settings.BookmarksPosition.top, .side, .bottom, .hidden],
        [Settings.DeveloperPanelDock.bottom, .side]
    )
    func theDeveloperPanelSharesThePagesPlaceWithEveryBookmarksPosition(
        position: Settings.BookmarksPosition,
        dock: Settings.DeveloperPanelDock
    ) throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        browser.profile.settings.update { $0.bookmarksPosition = position }
        let (window, tab) = try openWindow(browser)
        let chrome = try chrome(of: window)
        let panel = window.developer.view
        let pages = try #require(tab.viewport.superview)
        chrome.layoutSubtreeIfNeeded()
        // Closed, the page has all of its place and the panel is not in the window.
        let place = try #require(chrome.arrangement?.page)
        #expect(pages.frame == place)
        #expect(panel.superview == nil && !window.developer.isOpen)

        browser.profile.settings.update {
            $0.developerPanelDock = dock
            $0.developerPanelIsOpen = true
        }
        // The bookmarks keep their place; the page and the panel share what the page had.
        #expect(chrome.arrangement?.page == place)
        #expect(panel.superview === chrome && window.developer.isOpen)
        let stored = dock == .bottom ? Settings().developerPanelHeight : Settings().developerPanelWidth
        let extent = dock == .bottom ? place.height : place.width
        let size = DeveloperPanelLayout.fitted(CGFloat(stored), dock: dock, extent: extent)
        if dock == .bottom {
            #expect(
                panel.frame == CGRect(x: place.minX, y: place.maxY - size, width: place.width, height: size)
            )
            #expect(
                pages.frame
                    == CGRect(x: place.minX, y: place.minY, width: place.width, height: place.height - size)
            )
        } else {
            // At the side the page is between the bookmarks panel and the developer panel.
            #expect(
                panel.frame == CGRect(x: place.maxX - size, y: place.minY, width: size, height: place.height)
            )
            #expect(
                pages.frame
                    == CGRect(x: place.minX, y: place.minY, width: place.width - size, height: place.height)
            )
        }
        #expect(tab.viewport.frame.size == pages.frame.size)
        #expect(window.developer.shownSize == size)
        // Assistive technology meets the panel right after the page.
        let root = try #require(window.window?.contentView)
        let regions = identifiers(regions(in: root))
        let page = try #require(regions.firstIndex(of: "page-container"))
        #expect(regions[page...].prefix(2) == ["page-container", "developer-panel"])

        browser.profile.settings.update { $0.developerPanelIsOpen = false }
        #expect(pages.frame == place && panel.superview == nil)
    }

    @Test func dockSizeAndOpenStateAreKeptInTheProfileAndFollowedByEveryWindow() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _) = try openWindow(browser)
        let developer = window.developer
        let settings = browser.profile.settings
        let place = try #require(try chrome(of: window).arrangement?.page)
        #expect(!developer.isOpen && developer.dock == .bottom)

        window.toggleConsole(nil)
        #expect(settings.value.developerPanelIsOpen && developer.isOpen)
        // Dragging the inner edge shows the new size at once and stores it when the drag ends.
        let resizer = developer.view.resizer
        let before = developer.shownSize
        resizer.onResize(before - 60)
        #expect(developer.shownSize == before - 60)
        #expect(settings.value.developerPanelHeight == Settings().developerPanelHeight)
        resizer.onCommit()
        #expect(settings.value.developerPanelHeight == Double(before - 60))
        // Too small and too large are held at the panel's minimum and at what the page must keep.
        resizer.onResize(4)
        resizer.onCommit()
        #expect(settings.value.developerPanelHeight == Double(DeveloperPanelLayout.minimumHeight))
        resizer.onResize(100_000)
        resizer.onCommit()
        let most = place.height - DeveloperPanelLayout.minimumPage.height
        #expect(developer.shownSize == most && settings.value.developerPanelHeight == Double(most))
        // Assistive technology moves the edge by steps.
        #expect(resizer.accessibilityPerformDecrement())
        #expect(settings.value.developerPanelHeight == Double(most - DeveloperPanelResizer.step))
        #expect(resizer.accessibilityValue() as? Double == Double(most - DeveloperPanelResizer.step))

        // The side has a width of its own, and the height comes back with the bottom.
        developer.view.dockToggle.performPress()
        #expect(settings.value.developerPanelDock == .side && developer.dock == .side)
        #expect(developer.view.dockToggle.accessibilityLabel() == "Dock at the Bottom")
        let width = DeveloperPanelLayout.fitted(480, dock: .side, extent: place.width)
        #expect(developer.shownSize == width)
        resizer.onResize(width - 40)
        resizer.onCommit()
        #expect(settings.value.developerPanelWidth == Double(width - 40))
        #expect(settings.value.developerPanelHeight == Double(most - DeveloperPanelResizer.step))

        // A second window opens with the panel as the profile has it, and closes with the first.
        let other = browser.openWindow()
        #expect(other !== window)
        #expect(other.developer.isOpen && other.developer.dock == .side)
        #expect(other.developer.view.superview != nil)
        developer.view.close.performPress()
        #expect(!settings.value.developerPanelIsOpen)
        #expect(!other.developer.isOpen && other.developer.view.superview == nil)
    }

    @Test func theToolbarCountsAndThePanelFollowTheTabInFrontAndItsDocument() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, first) = try openWindow(browser)
        let button = window.developer
        let model = window.developer.model
        let view = window.developer.view.console
        // A page the shell draws has no console: the panel says so and its prompt is off.
        window.toggleConsole(nil)
        #expect(model.feed == nil && view.log.entries.isEmpty)
        #expect(
            view.log.accessibilityHelp()
                == "No console on this page. The start page and settings run no scripts. Open a web page to see its console."
        )
        #expect(view.prompt.disabledReason == "Open a web page to run JavaScript")

        let one = FakeConsole()
        one.log(.error, "failed") { $0.frames = [.init(functionName: "first")] }
        one.log(.warn, "slow")
        one.log(.warn, "slow")
        one.log(.warn, "slower")
        one.log(.log, "ready")
        first.console = one.feed(prompt: false)
        // Counts are of rows, as the levels show them: the repeated warning is one.
        #expect(button.errors == 1 && button.warnings == 2)
        #expect(view.log.entries.map(\.text) == ["failed", "slow", "slower", "ready"])
        #expect(view.log.entries.map(\.count) == [1, 2, 1, 1])
        #expect(view.levels.options.map(\.count) == ["4", "1", "2", "1"])
        #expect(view.prompt.disabledReason == "Running JavaScript here is not available yet")
        #expect(!view.prompt.editor.isEnabled)
        one.log(.error, "again")
        await eventually { button.errors == 2 }
        #expect(button.errors == 2 && view.log.entries.count == 5)

        // Another tab in front shows its own console, and the first is no longer listened to.
        let second = window.openTab(beside: first)
        let two = FakeConsole()
        second.console = two.feed()
        await eventually { one.subscriptions == 0 }
        #expect(one.subscriptions == 0)
        #expect(button.errors == 0 && button.warnings == 0 && view.log.entries.isEmpty)
        #expect(view.prompt.isEnabled)
        #expect(
            view.log.accessibilityHelp()
                == "No messages. Output from the page, uncaught errors and engine diagnostics show up here."
                + " Type an expression below to run it in the page."
        )
        // A tab behind does not move the counts.
        one.log(.error, "behind")
        two.log(.warn, "in front")
        await eventually { button.warnings == 1 }
        #expect(button.errors == 0 && button.warnings == 1)
        window.select(first)
        #expect(button.errors == 3 && button.warnings == 2)

        // A new document in the tab has a new console.
        let fresh = FakeConsole()
        fresh.log(.info, "fresh") { $0.frames = [.init(functionName: "other")] }
        let row = UInt64(1)
        view.log.setExpanded(false, for: row)
        #expect(!view.log.isExpanded(row))
        first.console = fresh.feed()
        #expect(view.log.isExpanded(row))
        await eventually { one.subscriptions == 0 }
        #expect(one.subscriptions == 0)
        #expect(view.log.entries.map(\.text) == ["fresh"] && button.errors == 0)
        // An internal page takes the console away with the document.
        first.show(.settings(.appearance))
        #expect(first.console == nil && model.feed == nil && view.log.entries.isEmpty)
        // Closing the window ends the last subscription.
        window.select(second)
        window.window?.close()
        await eventually { two.subscriptions == 0 }
        #expect(two.subscriptions == 0 && fresh.subscriptions == 0)
    }

    @Test func filtersClearAndThePromptWorkThroughThePanel() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        let console = FakeConsole()
        console.log(.error, "Request failed") { $0.category = .network }
        console.log(.warn, "slow request")
        console.log(.info, "ready")
        console.answer("1 + 1", with: ConsoleMessage.Preview(kind: .number, text: "2"))
        tab.console = console.feed()
        let panel = window.developer.view
        let view = panel.console
        // Keep the toolbar counts live without constructing the hidden console rows.
        #expect(window.developer.errors == 1 && window.developer.warnings == 1)
        #expect(view.log.entries.isEmpty)
        window.toggleConsole(nil)
        #expect(view.log.entries.map(\.text) == ["Request failed", "slow request", "ready"])
        // Opening the panel puts the keyboard in the prompt.
        #expect(window.window?.firstResponder === view.prompt.editor.currentEditor())

        view.levels.select(1)
        #expect(view.log.entries.map(\.text) == ["Request failed"])
        view.levels.select(3)
        #expect(view.log.entries.map(\.text) == ["ready"])
        view.levels.select(0)
        view.filter.text = "REQUEST"
        view.filter.onChange?(view.filter.text)
        #expect(view.log.entries.map(\.text) == ["Request failed", "slow request"])
        // The counts beside the levels are of the rows the text leaves.
        #expect(view.levels.options.map(\.count) == ["2", "1", "1", "0"])
        func selectSource(_ title: String) throws {
            view.sources.choose(try #require(view.sources.options.firstIndex(of: title)))
        }
        try selectSource("Network")
        #expect(view.log.entries.map(\.text) == ["Request failed"])
        #expect(view.levels.options.map(\.count) == ["1", "1", "0", "0"])
        view.levels.select(2)
        #expect(view.log.entries.isEmpty)
        try selectSource("JS")
        #expect(view.log.entries.map(\.text) == ["slow request"])
        view.levels.select(0)
        try selectSource("All sources")
        view.filter.text = "nothing like it"
        view.filter.onChange?("")
        #expect(view.log.entries.isEmpty)
        #expect(view.log.accessibilityHelp() == "No messages match the filter")
        view.filter.text = ""
        view.filter.onChange?("")
        #expect(view.log.entries.count == 3)

        // The prompt hands the code to the feed, which echoes it and answers.
        view.prompt.text = "1 + 1"
        view.prompt.submit()
        await eventually { view.log.entries.count == 5 }
        #expect(console.evaluated == ["1 + 1"])
        #expect(view.log.entries.suffix(2).map(\.kind) == [.input, .result])
        #expect(view.log.entries.suffix(2).map(\.text) == ["1 + 1", "2"])
        #expect(view.log.entries.last?.runs == [LogRun("2", .number)])
        #expect(view.prompt.history.entries == ["1 + 1"] && view.prompt.text.isEmpty)
        #expect(view.levels.options.map(\.count) == ["5", "1", "1", "1"])
        #expect(window.developer.errors == 1)

        try selectSource("Prompt")
        #expect(view.log.entries.map(\.kind) == [.input, .result])
        try selectSource("JS")
        #expect(view.log.entries.map(\.text) == ["slow request", "ready"])
        try selectSource("All sources")

        // ⌘K clears while the keyboard is in the panel, and only then.
        let key = try keyEvent("k", code: kVK_ANSI_K, modifiers: .command, in: window.window)
        #expect(window.window?.makeFirstResponder(nil) == true)
        #expect(!panel.performKeyEquivalent(with: key))
        #expect(console.cleared == 0)
        view.focus()
        #expect(panel.performKeyEquivalent(with: key))
        #expect(console.cleared == 1 && view.log.entries.isEmpty)
        // The button in the panel's bar and the menu command do the same.
        console.log(.log, "more")
        await eventually { view.log.entries.count == 1 }
        panel.clear.performPress()
        #expect(console.cleared == 2 && view.log.entries.isEmpty)
        window.clearConsole(nil)
        #expect(console.cleared == 3)
    }

    @Test func aResultOpensItsPropertiesAndThePromptOffersCompletions() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        let console = FakeConsole()
        let cart = ConsoleMessage.Handle("cart")
        let items = ConsoleMessage.Handle("items")
        typealias Preview = ConsoleMessage.Preview
        console.answer("cart", with: Preview(kind: .object, text: "Cart", handle: cart))
        console.setProperties(
            [
                ConsoleMessage.Property(name: "total", value: Preview(kind: .number, text: "148.5")),
                ConsoleMessage.Property(
                    name: "items",
                    value: Preview(kind: .array, text: "Array(1)", handle: items)
                ),
            ],
            of: cart
        )
        console.setProperties(
            [ConsoleMessage.Property(name: "0", value: Preview(kind: .string, text: "pen"))],
            of: items
        )
        console.complete(
            "document.qu",
            with: [
                PromptCompletion("querySelector", kind: "method"),
                PromptCompletion("querySelectorAll", kind: "method"),
            ]
        )
        tab.console = console.feed()
        window.toggleConsole(nil)
        let view = window.developer.view.console
        view.prompt.text = "cart"
        view.prompt.submit()
        await eventually { view.log.entries.count == 2 }
        let result = try #require(view.log.accessibilityChildren()?.last as? NSView)
        #expect(view.log.entries.last?.disclosure == .closed)
        #expect(!result.isAccessibilityExpanded())

        // Pressing the row asks the feed for one level of properties.
        #expect(result.accessibilityPerformPress())
        await eventually { view.log.entries.last?.disclosure == .open }
        #expect(view.log.entries.last?.lines.map(\.text) == ["total: 148.5", "▸ items: Array(1)"])
        #expect(result.isAccessibilityExpanded())
        // A property with properties of its own opens under it, by its action.
        let actions = try #require(result.accessibilityCustomActions())
        #expect(actions.map(\.name) == ["Toggle items"])
        #expect(actions[0].handler?() == true)
        await eventually { view.log.entries.last?.lines.count == 3 }
        #expect(
            view.log.entries.last?.lines.map(\.text) == ["total: 148.5", "▾ items: Array(1)", "0: \"pen\""]
        )
        #expect(view.log.entries.last?.lines.map(\.depth) == [0, 0, 1])
        #expect(result.accessibilityPerformPress())
        #expect(view.log.entries.last?.disclosure == .closed && view.log.entries.last?.lines.isEmpty == true)

        // Typing a name asks the feed for completions and shows them above the prompt.
        let editor = try #require(view.prompt.editor.currentEditor() as? NSTextView)
        func type(_ text: String) {
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            view.prompt.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: view.prompt.editor)
            )
        }
        type("document.qu")
        await view.completing?.value
        #expect(view.prompt.completions.map(\.name) == ["querySelector", "querySelectorAll"])
        // An answer to a question the user has typed past is dropped.
        type("document.qu")
        let stale = view.completing
        type("1 + ")
        await stale?.value
        #expect(view.prompt.completions.isEmpty && view.completing == nil)
    }

    @Test func delayedSuggestionsExpireWithTheEditingContext() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        let view = window.developer.view.console
        let requests = AsyncStream<CheckedContinuation<[PromptCompletion], Never>>.makeStream()
        var replies = requests.stream.makeAsyncIterator()
        var feed = FakeConsole().feed()
        feed.complete = { _ in
            await withCheckedContinuation { reply in requests.continuation.yield(reply) }
        }
        tab.console = feed
        window.toggleConsole(nil)
        func check(_ change: (NSTextView) -> Void) async throws {
            view.focus()
            let editor = try #require(view.prompt.editor.currentEditor() as? NSTextView)
            editor.string = "item"
            editor.setSelectedRange(NSRange(location: 4, length: 0))
            view.prompt.controlTextDidChange(
                Notification(name: NSControl.textDidChangeNotification, object: view.prompt.editor)
            )
            let task = try #require(view.completing)
            let reply = await replies.next(isolation: #isolation)
            change(editor)
            reply?.resume(returning: [PromptCompletion("items", kind: "binding")])
            await task.value
            #expect(view.prompt.completions.isEmpty)
        }
        try await check { $0.setSelectedRange(NSRange(location: 2, length: 0)) }
        try await check { _ in view.prompt.submit() }
        try await check { _ in view.filter.focus() }
        try await check { _ in tab.console = FakeConsole().feed() }
    }

    @Test func theConsoleCommandsAreInTheViewMenuAndOnTheToolbarButton() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        for command in BrowserWindow.developerCommands {
            let action = try #require(command.action)
            #expect(BrowserWindow.instancesRespond(to: action), "\(action)")
            #expect(!NSWindow.instancesRespond(to: action) && !NSTextView.instancesRespond(to: action))
        }
        let view = try #require(MenuCommands.mainMenu().main.items.first { $0.title == "View" }?.submenu)
        #expect(
            view.items.filter { !$0.isHidden }.map(\.title)
                == [
                    "Full Screen Video", "", "Show Console", "Dock Console at the Side", "Clear Console",
                    "Allow JavaScript from Apple Events",
                    "", "Site Settings…", "Block Ads on This Site", "Zoom In", "Zoom Out",
                    "Actual Size",
                ]
        )
        let toggle = try #require(view.item(withTitle: "Show Console"))
        let dock = try #require(view.item(withTitle: "Dock Console at the Side"))
        let clear = try #require(view.item(withTitle: "Clear Console"))
        #expect(toggle.keyEquivalent == "j" && toggle.keyEquivalentModifierMask == [.command, .option])
        #expect(clear.keyEquivalent.isEmpty)
        // The toolbar's menu lists them too.
        let actions = MenuCommands.actionsMenu(in: window).items.map(\.title)
        #expect(actions.contains("Show Console") && actions.contains("Clear Console"))

        // The titles say what the command would do now; there is nothing to clear without a console.
        #expect(window.validateMenuItem(toggle) && toggle.title == "Show Console")
        #expect(window.validateMenuItem(dock) && dock.title == "Dock Console at the Side")
        #expect(!window.validateMenuItem(clear))
        window.toggleConsole(nil)
        #expect(window.developer.isOpen)
        window.toggleConsoleDock(nil)
        tab.console = FakeConsole().feed()
        #expect(window.validateMenuItem(toggle) && toggle.title == "Hide Console")
        #expect(window.validateMenuItem(dock) && dock.title == "Dock Console at the Bottom")
        #expect(window.validateMenuItem(clear))
        window.toggleConsole(nil)
        #expect(!window.developer.isOpen)
    }

    @Test func theDeveloperPanelsAccessibilityTreeNamesEveryPartInReadingOrder() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try openWindow(browser)
        let console = FakeConsole()
        console.log(.error, "price.toFixed is not a function", origin: .exception) {
            $0.position = ConsoleMessage.Position(address: "", resource: "cart.js", line: 42)
        }
        console.log(.warn, "ignored") { $0.category = .css }
        console.log(.warn, "ignored") { $0.category = .css }
        console.log(.debug, "tick")
        tab.console = console.feed()
        window.toggleConsole(nil)
        let panel = window.developer.view
        #expect(seen(panel) == Seen(identifier: "developer-panel", role: .group, label: "Developer panel"))
        #expect(
            children(of: panel).map(seen) == [
                Seen(identifier: "developer-tools", role: .tabGroup, label: "Developer tools"),
                Seen(identifier: "developer-panel-clear", role: .button, label: "Clear Console"),
                Seen(identifier: "developer-panel-dock", role: .button, label: "Dock at the Side"),
                Seen(identifier: "developer-panel-close", role: .button, label: "Close Developer Panel"),
                Seen(identifier: "console-filter", role: .textField, label: "Filter messages"),
                Seen(identifier: "console-levels", role: .radioGroup, label: "Levels"),
                Seen(identifier: "console-sources", role: .popUpButton, label: "Sources"),
                Seen(identifier: "console-log", role: .list, label: "Console messages"),
                Seen(identifier: "console-prompt", role: .textField, label: "Run JavaScript in the page"),
                Seen(identifier: "developer-panel-resize", role: .splitter, label: "Resize developer panel"),
            ]
        )
        // A page the shell draws makes no requests, and Elements is not built: both are dimmed and say why.
        let tools = children(of: panel.tools)
        #expect(
            tools.map(seen) == [
                Seen(identifier: "developer-tools.0", role: .radioButton, label: "Console"),
                Seen(identifier: "developer-tools.1", role: .radioButton, label: "Network"),
                Seen(identifier: "developer-tools.2", role: .radioButton, label: "Elements"),
            ]
        )
        let pills = tools.compactMap { $0 as? PillButton }
        #expect(pills.map { $0.isAccessibilityEnabled() } == [true, false, false])
        #expect(pills.map { $0.isAccessibilitySelected() } == [true, false, false])
        #expect(pills[1].accessibilityHelp() == "This page makes no requests")
        #expect(pills[2].accessibilityHelp() == "Elements comes in a later version")
        panel.tools.select(1)
        #expect(panel.tools.selectedIndex == 0)

        // Each level has its count as its value.
        let levels = children(of: panel.console.levels).compactMap { $0 as? PillButton }
        #expect(levels.map { $0.accessibilityLabel() } == ["All", "Errors", "Warnings", "Logs"])
        #expect(levels.map { $0.accessibilityValue() as? String } == ["3", "1", "1", "1"])
        #expect(levels.map { $0.accessibilityIdentifier() }.first == "console-levels.0")
        // A row reads its level, its source, its text, its repeats and its place.
        let rows = children(of: panel.console.log)
        #expect(
            rows.map(seen) == [
                Seen(
                    identifier: "console-row.1",
                    role: .staticText,
                    label: "Error, JS, Uncaught price.toFixed is not a function, cart.js:42"
                ),
                Seen(identifier: "console-row.2", role: .staticText, label: "Warning, CSS, ignored, 2 times"),
                Seen(identifier: "console-row.4", role: .staticText, label: "Debug, JS, tick"),
            ]
        )
        #expect(rows.allSatisfy { children(of: $0).isEmpty })
        // Everything in the panel has a role, a label and an identifier of its own.
        let all = [panel as NSObject] + descendants(of: panel)
        for element in all.map(seen) {
            #expect(element.role != nil && element.role != .unknown, "\(element)")
            #expect(!element.label.isEmpty && !element.identifier.isEmpty, "\(element)")
        }
        let identifiers = all.map { seen($0).identifier }
        #expect(Set(identifiers).count == identifiers.count)
        #expect(panel.console.sources.accessibilityValue() as? String == "All sources")

        panel.clear.performPress()
        #expect(levels.map { $0.accessibilityValue() as? String } == ["0", "0", "0", "0"])
        #expect(levels.map { $0.isAccessibilitySelected() } == [true, false, false, false])
    }
}
