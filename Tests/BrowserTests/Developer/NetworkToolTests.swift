import AppKit
import Interface
import Networking
import Profile
import Synchronization
import Testing

@testable import Browser

/// A request log that tests fill by hand. It behaves as the engine's does: it signals at once and
/// after each change, and it notes what was asked of it.
final class FakeNetwork: Sendable {
    private struct State {
        var requests: [NetworkRequest] = []
        var nextID: UInt64 = 1
        var milestones = NetworkRequest.Milestones()
        var bodies: [UInt64: NetworkRequest.Body] = [:]
        var bodiesAsked: [UInt64] = []
        var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
        var cleared = 0
        var recording = false
        var preserve = false
        var bypass = false
    }

    private let state = Mutex(State())

    var cleared: Int { state.withLock { $0.cleared } }
    /// The requests whose bodies were asked for, in the order they were asked.
    var bodiesAsked: [UInt64] { state.withLock { $0.bodiesAsked } }
    /// How many readers are listening now.
    var subscriptions: Int { state.withLock { $0.listeners.count } }
    var isRecording: Bool { state.withLock { $0.recording } }
    var preservesLog: Bool { state.withLock { $0.preserve } }
    var skipsCache: Bool { state.withLock { $0.bypass } }

    private func change(_ body: (inout State) -> Void) {
        let listeners = state.withLock { state in
            body(&state)
            return Array(state.listeners.values)
        }
        for listener in listeners { listener.yield() }
    }

    /// Adds a finished request with status 200 for a path of the document's host, or for a whole address.
    @discardableResult
    func add(
        _ address: String,
        _ kind: NetworkRequest.Kind = .other,
        _ adjust: (inout NetworkRequest) -> Void = { _ in }
    ) -> UInt64 {
        var id: UInt64 = 0
        change { state in
            id = state.nextID
            state.nextID += 1
            var request = NetworkRequest(
                id: id,
                address: address.contains(":") ? address : "https://example.org/" + address,
                kind: kind,
                state: .finished,
                status: 200,
                statusText: "OK"
            )
            adjust(&request)
            state.requests.append(request)
        }
        return id
    }

    func update(_ id: UInt64, _ adjust: (inout NetworkRequest) -> Void) {
        change { state in
            guard let index = state.requests.firstIndex(where: { $0.id == id }) else { return }
            adjust(&state.requests[index])
        }
    }

    /// Forget a request, as a full log does with its oldest.
    func remove(_ id: UInt64) { change { $0.requests.removeAll { $0.id == id } } }

    func setBody(_ body: NetworkRequest.Body, for id: UInt64) { state.withLock { $0.bodies[id] = body } }
    func setLoad(_ load: Duration) { change { $0.milestones.load = load } }
    func setPreservesLog(_ value: Bool) { state.withLock { $0.preserve = value } }

    func feed() -> NetworkFeed {
        NetworkFeed(
            identity: ObjectIdentifier(self),
            snapshot: { [self] in state.withLock { $0.requests } },
            milestones: { [self] in state.withLock { $0.milestones } },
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
                    state.requests.removeAll()
                    state.milestones = NetworkRequest.Milestones()
                }
            },
            body: { [self] id in
                state.withLock { state in
                    state.bodiesAsked.append(id)
                    return state.bodies[id]
                }
            },
            recording: NetworkFeed.Option(
                get: { [self] in isRecording },
                set: { [self] value in state.withLock { $0.recording = value } }
            ),
            preserveLog: NetworkFeed.Option(
                get: { [self] in preservesLog },
                set: { [self] value in state.withLock { $0.preserve = value } }
            ),
            disableCache: NetworkFeed.Option(
                get: { [self] in skipsCache },
                set: { [self] value in state.withLock { $0.bypass = value } }
            )
        )
    }

    /// The requests of a small page: its document, a style sheet, a font from another site, a fetch
    /// that failed with its body, a blocked one, and a fetch that went well. Returns their ids.
    @discardableResult
    func loadSamplePage() -> [UInt64] {
        let document = add("cart", .document) {
            $0.initiator = "Address field"
            $0.transferredSize = 4100
            $0.duration = .milliseconds(96)
            $0.timing.download = .milliseconds(14)
        }
        let sheet = add("cart.css", .styleSheet) {
            $0.initiator = "https://example.org/cart"
            $0.line = 8
            $0.transferredSize = 6800
            $0.start = .milliseconds(104)
            $0.duration = .milliseconds(41)
        }
        let font = add("https://fonts.example.net/text.woff2", .font) {
            $0.initiator = "https://example.org/cart.css"
            $0.line = 4
            $0.transferredSize = 48200
            $0.start = .milliseconds(150)
            $0.duration = .milliseconds(122)
        }
        let failed = add("https://api.example.org/prices?currency=EUR", .fetch) {
            $0.initiator = "https://example.org/cart.js"
            $0.line = 31
            $0.state = .failed("HTTP error")
            $0.status = 404
            $0.statusText = "Not Found"
            $0.mediaType = "application/json"
            $0.serverAddress = "203.0.113.10"
            $0.transferredSize = 58
            $0.decodedSize = 58
            $0.start = .milliseconds(412)
            $0.duration = .milliseconds(31)
            $0.requestHeaders = ["accept": ["*/*"]]
            $0.responseHeaders = ["content-type": ["application/json"], "set-cookie": ["a=1", "b=2"]]
            $0.timing = NetworkRequest.Timing(
                queued: .milliseconds(1),
                requestSent: .milliseconds(1),
                waiting: .milliseconds(27),
                download: .milliseconds(2),
                reusedConnection: true
            )
        }
        setBody(
            NetworkRequest.Body(
                data: Data(#"{"error":"not_found","message":"No price list for EUR"}"#.utf8),
                mediaType: "application/json"
            ),
            for: failed
        )
        let blocked = add("https://stats.example.net/collect", .fetch) {
            $0.initiator = "https://example.org/cart.js"
            $0.line = 90
            $0.state = .blocked("Resource policy")
            $0.status = nil
            $0.statusText = nil
            $0.start = .milliseconds(430)
            $0.duration = .milliseconds(6)
        }
        let more = add("https://api.example.org/recommendations", .fetch) {
            $0.initiator = "https://example.org/cart.js"
            $0.line = 104
            $0.transferredSize = 2300
            $0.start = .milliseconds(700)
            $0.duration = .milliseconds(142)
            $0.timing.download = .milliseconds(22)
        }
        setLoad(.milliseconds(842))
        return [document, sheet, font, failed, blocked, more]
    }
}

@MainActor
@Suite("Network model")
struct NetworkModelTests {
    @Test func requestsFollowTheFeedInOrderWithItsMilestones() async {
        let network = FakeNetwork()
        network.add("first")
        network.add("second")
        let model = NetworkModel()
        var changes = 0
        model.onChange = { changes += 1 }
        model.attach(network.feed())
        // What the feed already holds shows before its first signal.
        #expect(model.requests.map(\.address) == ["https://example.org/first", "https://example.org/second"])
        let third = network.add("third") { $0.state = .pending }
        await eventually { model.requests.count == 3 }
        #expect(model.requests.map(\.id) == [1, 2, 3] && changes >= 2)
        network.update(third) { $0.state = .finished }
        network.setLoad(.milliseconds(500))
        await eventually { model.milestones.load != nil }
        #expect(model.requests.last?.state == .finished && model.milestones.load == .milliseconds(500))
    }

    @Test func clearEmptiesTheFeedAndTheRequests() {
        let network = FakeNetwork()
        network.loadSamplePage()
        let model = NetworkModel()
        model.attach(network.feed())
        #expect(model.requests.count == 6)
        model.clear()
        #expect(network.cleared == 1 && model.requests.isEmpty && model.milestones.load == nil)
        // With no feed there is nothing to clear.
        model.attach(nil)
        model.clear()
        #expect(network.cleared == 1)
    }

    @Test func anotherFeedReplacesTheRequestsAndEndsTheSubscriptionAndTheSameFeedChangesNothing() async {
        let one = FakeNetwork()
        one.add("one", .document)
        let two = FakeNetwork()
        two.add("two", .document)
        let model = NetworkModel()
        model.attach(one.feed())
        await eventually { one.subscriptions == 1 }
        let subscription = model.subscription
        // The feed already followed is kept, with its subscription.
        model.attach(one.feed())
        #expect(model.subscription == subscription && one.subscriptions == 1)
        model.attach(two.feed())
        #expect(model.requests.map(\.address) == ["https://example.org/two"])
        await eventually { one.subscriptions == 0 && two.subscriptions == 1 }
        #expect(one.subscriptions == 0 && two.subscriptions == 1)
        // What the earlier feed still says is not heard.
        one.add("late")
        two.add("more")
        await eventually { model.requests.count == 2 }
        #expect(model.requests.map(\.address) == ["https://example.org/two", "https://example.org/more"])
        model.attach(nil)
        await eventually { two.subscriptions == 0 }
        #expect(two.subscriptions == 0 && model.requests.isEmpty && model.feed == nil)
        // A feed that is replaced before its listener ever ran is let go of all the same.
        let brief = FakeNetwork()
        model.attach(brief.feed())
        let listener = model.subscription
        model.attach(nil)
        await listener?.value
        await eventually { brief.subscriptions == 0 }
        #expect(brief.subscriptions == 0)
    }

    @Test func aBodyIsAskedForOnceAndOnlyWhenItsRequestIsOver() async throws {
        let network = FakeNetwork()
        let done = network.add("done")
        let pending = network.add("pending") { $0.state = .pending }
        let body = NetworkRequest.Body(data: Data("hello".utf8), mediaType: "text/plain")
        network.setBody(body, for: done)
        let model = NetworkModel()
        model.attach(network.feed())
        #expect(network.bodiesAsked.isEmpty)
        #expect(model.body(for: model.requests[0]) == body)
        #expect(model.body(for: model.requests[0]) == body)
        #expect(network.bodiesAsked == [done])
        // A request still under way has nothing to ask for; a body that was not kept is not asked for again.
        #expect(model.body(for: model.requests[1]) == nil && network.bodiesAsked == [done])
        network.update(pending) { $0.state = .finished }
        await eventually { model.requests.last?.state == .finished }
        #expect(model.body(for: model.requests[1]) == nil)
        #expect(model.body(for: model.requests[1]) == nil)
        #expect(network.bodiesAsked == [done, pending])
        // A request that left the log is forgotten with what was known of it.
        network.remove(done)
        await eventually { model.requests.count == 1 }
        #expect(model.requests.map(\.id) == [pending])
    }

    @Test func theSwitchesWriteThroughToTheFeed() {
        let network = FakeNetwork()
        network.setPreservesLog(true)
        let model = NetworkModel()
        // With no feed the switches are off and stay off.
        model.preserveLog = true
        #expect(!model.preserveLog && !model.isRecording)
        model.attach(network.feed())
        #expect(model.preserveLog && !model.disableCache && !model.isRecording)
        var changes = 0
        model.onChange = { changes += 1 }
        model.preserveLog = false
        model.disableCache = true
        model.isRecording = true
        #expect(!network.preservesLog && network.skipsCache && network.isRecording)
        #expect(!model.preserveLog && model.disableCache && model.isRecording && changes == 2)
    }

    @Test func theAdapterCopiesTheEnginesLogFieldForField() async throws {
        let log = NetworkLog()
        let feed = NetworkFeed(log)
        #expect(feed.identity == ObjectIdentifier(log) && feed.identity == NetworkFeed(log).identity)
        // The log starts off, and each switch of the feed is a switch of the log.
        #expect(!feed.recording.get() && !feed.preserveLog.get() && !feed.disableCache.get())
        feed.recording.set(true)
        feed.preserveLog.set(true)
        feed.disableCache.set(true)
        #expect(log.isRecording && log.preserveLog && log.disableCache)
        log.preserveLog = false
        #expect(!feed.preserveLog.get())
        #expect(feed.snapshot().isEmpty && feed.milestones() == NetworkRequest.Milestones())
        #expect(feed.body(7) == nil)
        // A signal comes at once, and the stream ends with its reader.
        var signals = feed.updates().makeAsyncIterator()
        #expect(await signals.next() != nil)
        feed.clear()
        #expect(await signals.next() != nil)
    }
}

/// Pages for the Network tool: a document that loads a style sheet, a script and an image and makes
/// two fetches, of which one is not found.
final class NetworkPages: URLProtocol, @unchecked Sendable {
    static let pixel = Data(
        base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
    )!
    static let missing = #"{"error":"not_found","message":"No such list"}"#

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let (status, type, body): (Int, String, Data) =
            switch url.path {
            case "/shop":
                (
                    200, "text/html",
                    Data(
                        """
                        <!doctype html><title>Shop</title>
                        <link rel="stylesheet" href="/shop.css">
                        <img src="/pixel.png" width="1" height="1">
                        <script src="/shop.js"></script>
                        """.utf8
                    )
                )
            case "/shop.css": (200, "text/css", Data("body { margin: 0 }\n".utf8))
            case "/shop.js":
                (
                    200, "text/javascript",
                    Data(
                        """
                        fetch("/items.json").then(reply => reply.text()).then(() => fetch("/missing.json"))
                          .then(reply => reply.text()).then(() => { document.title = "Shop ready"; });
                        """.utf8
                    )
                )
            case "/pixel.png", "/favicon.ico": (200, "image/png", Self.pixel)
            case "/items.json": (200, "application/json", Data(#"{"items":[1,2]}"#.utf8))
            case "/missing.json": (404, "application/json", Data(Self.missing.utf8))
            case "/start", "/plain":
                (200, "text/html", Data("<!doctype html><title>Plain</title><p>Plain</p>".utf8))
            default: (404, "text/plain", Data("not found".utf8))
            }
        var headers = ["Content-Type": type, "Content-Length": "\(body.count)", "X-Shop": "local"]
        // A delayed icon request from the setup page could enter the log after recording starts.
        if url.path == "/start" || url.path == "/plain" {
            headers["Content-Security-Policy"] = "img-src 'none'"
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// The Network tool in a window, in the same series as the other AppKit cases.
extension ViewportTests {
    /// A window whose tab shows a web page, so that it has requests to show.
    private func webWindow(_ browser: Browser) async throws -> (BrowserWindow, BrowserTab) {
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        await loadWithoutSettling("/start", in: tab)
        return (window, tab)
    }

    /// Loads a test page and waits for the load alone, which must leave the tab idle. Unlike
    /// `load(_:in:)` it does not wait for the page's tasks or drawing.
    private func loadWithoutSettling(_ path: String, in tab: BrowserTab) async {
        tab.addressText = "https://example.test\(path)"
        tab.go()
        await tab.loading?.value
        #expect(tab.load == .idle)
    }

    /// Opens the panel on the Network tool, as the user does with the toolbar button and the tab.
    private func showNetwork(in window: BrowserWindow) -> NetworkToolView {
        if !window.developer.isOpen { window.toggleConsole(nil) }
        window.developer.view.tools.select(DeveloperPanelView.Tool.network.rawValue)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return window.developer.network.view
    }

    private func cells(_ table: DataTable) -> [[String]] { table.rows.map { $0.cells.map(\.spokenText) } }

    @Test func theNetworkToolListsTheRequestsOfThePageWithFiltersAndTotals() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try await webWindow(browser)
        let network = FakeNetwork()
        let ids = network.loadSamplePage()
        tab.networkFeed = network.feed()
        let console = FakeConsole()
        console.log(.log, "kept")
        tab.console = console.feed()
        let panel = window.developer.view
        let view = showNetwork(in: window)
        #expect(panel.tool == .network && !view.isHidden && panel.console.isHidden)
        #expect(view.frame == panel.console.frame && view.frame.width == panel.bounds.width)

        // Each request is a row, in the order the page made them, with a cell for each column.
        #expect(view.table.columns == NetworkList.columns)
        #expect(
            cells(view.table) == [
                ["cart", "200", "Document", "Address field", "4.1 kB", "96 ms", ""],
                ["cart.css", "200", "Style sheet", "cart:8", "6.8 kB", "41 ms", ""],
                ["text.woff2 · fonts.example.net", "200", "Font", "cart.css:4", "48.2 kB", "122 ms", ""],
                ["prices?currency=EUR · api", "404", "Fetch", "cart.js:31", "58 B", "31 ms", ""],
                ["collect · stats.example.net", "Blocked", "Fetch", "cart.js:90", "", "", ""],
                ["recommendations · api", "200", "Fetch", "cart.js:104", "2.3 kB", "142 ms", ""],
            ]
        )
        // A failed request is marked as an error and a blocked one as a warning.
        #expect(view.table.rows.map(\.mark) == [.none, .none, .none, .error, .warning, .none])
        #expect(view.table.rows.map(\.id) == ids.map { AnyHashable($0) })
        // The timeline is as long as the last request, which ends 842 ms in.
        #expect(
            view.table.rows[3].cells[6].timeline
                == TimelineSpan(start: 412.0 / 842, wait: 29.0 / 842, load: 2.0 / 842)
        )
        #expect(view.table.rows[4].cells[6].timeline == TimelineSpan(start: 430.0 / 842, wait: 0, load: 0))
        #expect(
            view.totals.totals.text
                == "6 requests, 61.5 kB transferred, Loaded in 842 ms, 1 failed, 1 blocked"
        )
        // The list takes the tool's width under the filter bar, over its totals.
        #expect(view.table.frame.width == view.bounds.width && view.detail.isHidden)
        #expect(
            view.totals.frame.minY == view.table.frame.maxY && view.totals.frame.maxY == view.bounds.height
        )
        #expect(view.table.frame.minY >= NetworkToolView.barHeight)

        // A kind shows its requests alone, and the totals are of what is shown.
        view.kinds.select(NetworkList.KindFilter.fetch.rawValue)
        #expect(view.table.rows.map(\.id) == ids.suffix(3).map { AnyHashable($0) })
        #expect(
            view.totals.totals.text
                == "3 of 6 requests, 2.4 kB transferred, Loaded in 842 ms, 1 failed, 1 blocked"
        )
        view.kinds.select(NetworkList.KindFilter.font.rawValue)
        #expect(cells(view.table).map(\.first) == ["text.woff2 · fonts.example.net"])
        view.kinds.select(NetworkList.KindFilter.all.rawValue)
        view.filter.text = "API.example"
        view.filter.onChange?(view.filter.text)
        #expect(cells(view.table).map(\.first) == ["prices?currency=EUR · api", "recommendations · api"])
        #expect(
            view.kinds.pills.map { $0.accessibilityValue() as? String } == [
                "2", "0", "0", "0", "0", "0", "2",
            ]
        )
        view.filter.text = "nothing like it"
        view.filter.onChange?(view.filter.text)
        #expect(view.table.rows.isEmpty && view.table.accessibilityHelp() == "No requests match the filter")
        #expect(!view.table.isHidden && view.emptyHeading.isHidden)
        view.filter.text = ""
        view.filter.onChange?("")
        #expect(view.table.rows.count == 6)

        // A request that arrives joins the end; one of no known kind shows under All alone.
        let late = network.add("beacon") {
            $0.state = .pending
            $0.status = nil
            $0.start = .milliseconds(900)
        }
        await eventually { view.table.rows.count == 7 }
        #expect(cells(view.table).last == ["beacon", "Pending", "Other", "", "", "", ""])
        #expect(view.totals.totals.parts.first?.text == "7 requests")
        view.kinds.select(NetworkList.KindFilter.fetch.rawValue)
        #expect(!view.table.rows.contains { $0.id == AnyHashable(late) })
        view.kinds.select(NetworkList.KindFilter.all.rawValue)

        // The Clear button of the panel empties the tool in front and leaves the other alone.
        #expect(panel.clear.label == "Clear Network")
        panel.clear.performPress()
        #expect(network.cleared == 1 && console.cleared == 0)
        #expect(view.isEmpty && view.table.isHidden && view.totals.isHidden)
        #expect(!view.emptyHeading.isHidden && !view.reloadPage.isHidden)
        #expect(view.emptyHeading.text == "No requests recorded")
        #expect(
            view.emptyText.text
                == "Requests are recorded while this panel is open. Reload the page to see everything it loads."
        )
        view.layoutSubtreeIfNeeded()
        #expect(abs(view.reloadPage.frame.midX - view.bounds.midX) <= 1)
        #expect(view.emptyHeading.frame.maxY < view.emptyText.frame.minY)
        #expect(view.emptyText.frame.maxY < view.reloadPage.frame.minY)
        // The Console's own command still clears the Console, and its tab brings it back.
        window.clearConsole(nil)
        #expect(console.cleared == 1 && network.cleared == 1)
        panel.tools.select(DeveloperPanelView.Tool.console.rawValue)
        #expect(panel.tool == .console && view.isHidden && !panel.console.isHidden)
        #expect(panel.clear.label == "Clear Console")
        panel.onClear()
        #expect(console.cleared == 2 && network.cleared == 1)

        // With no document among the requests, as when the tool opens on a page that has loaded,
        // the tab's own address tells which host is the page's.
        network.add("https://example.test/later.json", .fetch)
        network.add("https://cdn.example.test/lib.js", .script)
        network.add("https://example.org/other.js", .script)
        await eventually { view.table.rows.count == 3 }
        #expect(cells(view.table).map(\.first) == ["later.json", "lib.js · cdn", "other.js · example.org"])
    }

    @Test func selectingARequestOpensThePaneAboutItBesideTheNarrowedList() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try await webWindow(browser)
        let network = FakeNetwork()
        let ids = network.loadSamplePage()
        let failed = ids[3]
        tab.networkFeed = network.feed()
        let view = showNetwork(in: window)
        let detail = view.detail
        #expect(view.selectedID == nil && detail.isHidden && network.bodiesAsked.isEmpty)

        view.table.select(AnyHashable(failed))
        view.layoutSubtreeIfNeeded()
        #expect(view.selectedID == failed && !detail.isHidden)
        // The list keeps the name alone, at its narrow width, and the pane takes the rest.
        let listWidth = NetworkToolView.listWidth(in: view.bounds.width)
        #expect(view.table.columns == [TableColumn("Name")] && view.table.rows.count == 6)
        #expect(view.table.rows.allSatisfy { $0.cells.count == 1 })
        #expect(listWidth == 280, "the window is too narrow for the list beside the pane")
        #expect(view.table.frame.width == listWidth && view.totals.frame.width == listWidth)
        #expect(detail.frame.minX == listWidth + 1 && detail.frame.maxX == view.bounds.width)
        #expect(detail.frame.minY == view.table.frame.minY && detail.frame.maxY == view.bounds.height)
        #expect(view.table.selectedID == AnyHashable(failed))
        // The body is asked for on selection, once.
        #expect(network.bodiesAsked == [failed])

        // Headers: what the request was, then what came back and what was sent.
        #expect(detail.tab == .headers && detail.tabs.selectedIndex == 0)
        #expect(
            detail.headers.groups == [
                KeyValueGroup(
                    "Request",
                    [
                        KeyValueItem("Address", "https://api.example.org/prices?currency=EUR"),
                        KeyValueItem("Method", "GET"), KeyValueItem("Status", "404 Not Found", tone: .error),
                        KeyValueItem("Server address", "203.0.113.10"),
                        KeyValueItem("Started by", "cart.js:31"),
                    ]
                ),
                KeyValueGroup(
                    "Response headers",
                    [
                        KeyValueItem("content-type", "application/json"), KeyValueItem("set-cookie", "a=1"),
                        KeyValueItem("set-cookie", "b=2"),
                    ]
                ),
                KeyValueGroup("Request headers", [KeyValueItem("accept", "*/*")]),
            ]
        )

        // Response: the type and the size, and the body set out as JSON or as it came.
        detail.tabs.select(NetworkDetail.Tab.response.rawValue)
        #expect(detail.tab == .response)
        let sent = #"{"error":"not_found","message":"No price list for EUR"}"#
        #expect(detail.type.text == "application/json" && detail.size.text == "\(sent.utf8.count) bytes")
        #expect(detail.truncated.isHidden && !detail.format.isHidden && detail.note.isHidden)
        #expect(
            detail.body.lines.map(\.text) == [
                "{", "  \"error\": \"not_found\",", "  \"message\": \"No price list for EUR\"", "}",
            ]
        )
        #expect(detail.body.lines[1].runs.first == LogRun("\"error\"", .keyword))
        detail.format.select(1)
        #expect(detail.body.lines.map(\.text) == [sent])
        detail.format.select(0)
        #expect(detail.body.lines.count == 4)

        // Timing: when it started, how long it took, and a bar for each part.
        detail.tabs.select(NetworkDetail.Tab.timing.rawValue)
        #expect(detail.timing.started.text == "Started 412 ms after the page began loading")
        #expect(detail.timing.total.text == "31 ms in all")
        #expect(
            detail.timing.phases.phases.map(\.label) == [
                "Queued", "Name lookup", "Connect", "Secure handshake", "Request sent",
                "Waiting for the server",
                "Download",
            ]
        )
        #expect(
            detail.timing.phases.phases.map(\.trailing) == [
                "1 ms", "reused", "reused", "reused", "1 ms", "27 ms", "2 ms",
            ]
        )
        #expect(detail.timing.note.text == NetworkDetail.reusedNote + NetworkDetail.barsNote)

        // The selection and the tab stay through changes to other requests and to the list.
        network.add("late.png", .image)
        await eventually { view.table.rows.count == 7 }
        view.kinds.select(NetworkList.KindFilter.image.rawValue)
        #expect(view.selectedID == failed && detail.tab == .timing && !detail.isHidden)
        view.kinds.select(NetworkList.KindFilter.all.rawValue)
        #expect(view.table.selectedID == AnyHashable(failed) && network.bodiesAsked == [failed])

        // Another request starts at Headers; a body that is not text is described in words.
        let image = network.add("photo.png", .image) {
            $0.mediaType = "image/png"
            $0.decodedSize = 61_000
        }
        network.setBody(
            NetworkRequest.Body(data: Data([0x89, 0x50, 0, 1]), mediaType: "image/png", truncated: true),
            for: image
        )
        await eventually { view.table.rows.count == 8 }
        view.table.select(AnyHashable(image))
        #expect(view.selectedID == image && detail.tab == .headers && network.bodiesAsked == [failed, image])
        detail.tabs.select(NetworkDetail.Tab.response.rawValue)
        #expect(detail.note.text == "Image, 61.0 kB. Binary data is not shown." && !detail.note.isHidden)
        #expect(detail.format.isHidden && !detail.truncated.isHidden && detail.size.text == "4 bytes")
        #expect(detail.body.superview?.isHidden == true)

        // A request still under way is not asked for its body until it is over.
        let pending = network.add("slow.json", .fetch) {
            $0.state = .pending
            $0.status = nil
        }
        await eventually { view.table.rows.count == 9 }
        view.table.select(AnyHashable(pending))
        detail.tabs.select(NetworkDetail.Tab.response.rawValue)
        #expect(detail.note.text == "The response has not arrived yet.")
        #expect(network.bodiesAsked == [failed, image])
        network.setBody(
            NetworkRequest.Body(data: Data("[1]".utf8), mediaType: "application/json"),
            for: pending
        )
        network.update(pending) {
            $0.state = .finished
            $0.status = 200
        }
        await eventually { network.bodiesAsked.count == 3 }
        #expect(network.bodiesAsked == [failed, image, pending])
        #expect(detail.body.lines.map(\.text) == ["[", "  1", "]"] && detail.note.isHidden)
        #expect(detail.tab == .response)

        // Docked at the side the tool is too narrow for both, and the pane takes the list's place.
        browser.profile.settings.update { $0.developerPanelDock = .side }
        view.layoutSubtreeIfNeeded()
        if NetworkToolView.listWidth(in: view.bounds.width) == 0 {
            #expect(view.table.frame.width == 0 && detail.frame.minX == 0)
            #expect(detail.frame.width == view.bounds.width)
        }
        browser.profile.settings.update { $0.developerPanelDock = .bottom }
        view.layoutSubtreeIfNeeded()
        #expect(view.table.frame.width == listWidth)

        // Escape and the close button both return to the whole table.
        view.cancelOperation(nil)
        view.layoutSubtreeIfNeeded()
        #expect(view.selectedID == nil && detail.isHidden && view.table.selectedID == nil)
        #expect(view.table.columns == NetworkList.columns && view.table.frame.width == view.bounds.width)
        view.table.select(AnyHashable(failed))
        #expect(!detail.isHidden && network.bodiesAsked == [failed, image, pending])
        detail.close.performPress()
        #expect(view.selectedID == nil && detail.isHidden)

        // The selection ends when its request leaves the log.
        view.table.select(AnyHashable(image))
        network.remove(image)
        await eventually { view.selectedID == nil }
        #expect(view.selectedID == nil && detail.isHidden && view.table.columns == NetworkList.columns)
        #expect(view.table.rows.count == 8)
    }

    @Test func requestsAreRecordedFromTheFirstTimeTheToolShowsForATabUntilThePanelCloses() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, first) = try await webWindow(browser)
        let one = FakeNetwork()
        one.setPreservesLog(true)
        one.add("one", .document)
        first.networkFeed = one.feed()
        let panel = window.developer.view
        let controller = window.developer.network
        let view = controller.view
        // A tab nobody inspects records nothing: not closed, and not with the Console in front.
        #expect(!one.isRecording && panel.networkIsAvailable)
        window.toggleConsole(nil)
        #expect(panel.tool == .console && !one.isRecording && !controller.isShowing)
        panel.tools.select(DeveloperPanelView.Tool.network.rawValue)
        #expect(panel.tool == .network && one.isRecording && controller.isShowing)
        let console = FakeConsole()
        first.console = console.feed()
        console.log(.error, "failed")
        await eventually { window.developer.errors == 1 }
        #expect(window.developer.errors == 1 && panel.console.log.entries.isEmpty)
        // Back on the Console the tab keeps recording, so nothing is lost while looking at an error.
        panel.tools.select(DeveloperPanelView.Tool.console.rawValue)
        #expect(one.isRecording && !controller.isShowing)
        #expect(panel.console.log.entries.map(\.text) == ["failed"])
        // Closing the panel stops it; opening it on the tool chosen last starts it again.
        window.toggleConsole(nil)
        #expect(!window.developer.isOpen && !one.isRecording)
        panel.tools.select(DeveloperPanelView.Tool.network.rawValue)
        #expect(!one.isRecording)
        window.toggleConsole(nil)
        #expect(one.isRecording && panel.tool == .network)

        // The checkboxes show the feed's switches and write through to them.
        #expect(view.preserve.isChecked && !view.skipCache.isChecked)
        #expect(view.preserve.accessibilityPerformPress() && view.skipCache.accessibilityPerformPress())
        #expect(!one.preservesLog && one.skipsCache)
        #expect(!view.preserve.isChecked && view.skipCache.isChecked)

        // Another tab in front shows its own requests and is recorded too; the first no longer
        // has a listener, and keeps recording while the panel is open.
        let second = window.openTab(beside: first)
        await loadWithoutSettling("/next", in: second)
        let two = FakeNetwork()
        two.add("two", .document)
        second.networkFeed = two.feed()
        await eventually { one.subscriptions == 0 && two.subscriptions == 1 }
        #expect(one.subscriptions == 0 && two.subscriptions == 1)
        #expect(view.table.rows.map(\.label) == ["two, 200, Document, 0 B"])
        #expect(two.isRecording && one.isRecording)
        #expect(!view.preserve.isChecked && !view.skipCache.isChecked)
        // A tab behind does not move the list.
        one.add("behind", .script)
        two.add("in-front", .script)
        await eventually { view.table.rows.count == 2 }
        #expect(view.table.rows.map(\.label) == ["two, 200, Document, 0 B", "in-front, 200, Script, 0 B"])
        // A selection belongs to the feed it was made in.
        view.table.select(AnyHashable(UInt64(1)))
        #expect(view.selectedID == 1)
        window.select(first)
        #expect(view.selectedID == nil && view.table.rows.map(\.label).first == "one, 200, Document, 0 B")
        #expect(view.table.rows.count == 2 && view.skipCache.isChecked)

        // Replacing a feed ends both recording and listening on the old one.
        let fresh = FakeNetwork()
        fresh.add("fresh", .document)
        first.networkFeed = fresh.feed()
        await eventually { one.subscriptions == 0 && two.subscriptions == 0 }
        #expect(one.subscriptions == 0 && two.subscriptions == 0)
        #expect(!one.isRecording && two.isRecording)
        #expect(view.table.rows.map(\.label) == ["fresh, 200, Document, 0 B"] && fresh.isRecording)

        // A page the shell draws makes no requests: the tab is dimmed and the Console stands in.
        first.show(.settings(.appearance))
        #expect(first.network == nil && !panel.networkIsAvailable && panel.tool == .console)
        #expect(!panel.tools.pills[1].isAccessibilityEnabled())
        #expect(panel.tools.pills[1].accessibilityHelp() == "This page makes no requests")
        #expect(view.isHidden && controller.model.feed == nil && !controller.isShowing)
        panel.tools.select(DeveloperPanelView.Tool.network.rawValue)
        #expect(panel.tool == .console)
        // A tab with a web page in front brings the tool the user chose back.
        window.select(second)
        #expect(panel.tool == .network && panel.networkIsAvailable && !view.isHidden)
        #expect(view.table.rows.count == 2)

        // Closing the panel stops every tab it started, and closing the window ends the listening.
        window.toggleConsole(nil)
        #expect(!two.isRecording && !fresh.isRecording)
        window.toggleConsole(nil)
        #expect(two.isRecording && !fresh.isRecording)
        window.window?.close()
        await eventually { two.subscriptions == 0 }
        #expect(two.subscriptions == 0)
        #expect(fresh.subscriptions == 0)
        #expect(one.subscriptions == 0 && !two.isRecording)
    }

    @Test func theNetworkToolsAccessibilityTreeNamesEveryPartInReadingOrder() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab) = try await webWindow(browser)
        let network = FakeNetwork()
        let ids = network.loadSamplePage()
        tab.networkFeed = network.feed()
        let panel = window.developer.view
        let view = showNetwork(in: window)
        #expect(
            children(of: panel).map(seen) == [
                Seen(identifier: "developer-tools", role: .tabGroup, label: "Developer tools"),
                Seen(identifier: "developer-panel-clear", role: .button, label: "Clear Network"),
                Seen(identifier: "developer-panel-dock", role: .button, label: "Dock at the Side"),
                Seen(identifier: "developer-panel-close", role: .button, label: "Close Developer Panel"),
                Seen(identifier: "network-tool", role: .group, label: "Network"),
                Seen(identifier: "developer-panel-resize", role: .splitter, label: "Resize developer panel"),
            ]
        )
        let pills = children(of: panel.tools).compactMap { $0 as? PillButton }
        #expect(pills.map { $0.isAccessibilityEnabled() } == [true, true, false])
        #expect(pills.map { $0.isAccessibilitySelected() } == [false, true, false])
        #expect(pills[1].accessibilityHelp() == nil)
        // The tool is a group: its filters, the table and the totals.
        #expect(
            children(of: view).map(seen) == [
                Seen(identifier: "network-filter", role: .textField, label: "Filter requests"),
                Seen(identifier: "network-kinds", role: .radioGroup, label: "Kinds"),
                Seen(identifier: "network-preserve", role: .checkBox, label: "Keep on navigation"),
                Seen(identifier: "network-skip-cache", role: .checkBox, label: "Skip the cache"),
                Seen(identifier: "network-requests", role: .table, label: "Requests"),
                Seen(identifier: "network-totals", role: .staticText, label: "Totals"),
            ]
        )
        #expect(view.preserve.accessibilityValue() as? Int == 0)
        #expect(view.preserve.accessibilityPerformPress() && view.preserve.accessibilityValue() as? Int == 1)
        #expect(
            view.totals.accessibilityValue() as? String
                == "6 requests, 61.5 kB transferred, Loaded in 842 ms, 1 failed, 1 blocked"
        )
        #expect(
            children(of: view.kinds).map { seen($0).label } == [
                "All", "Document", "Style", "Script", "Image", "Font", "Fetch",
            ]
        )
        // The table: its column names, then a row for each request that reads name, status, kind,
        // size and time.
        let parts = children(of: view.table)
        #expect(seen(parts[0]) == Seen(identifier: "network-requests.header", role: .group, label: "Columns"))
        #expect(
            children(of: parts[0]).map { seen($0).label } == [
                "Name", "Status", "Kind", "Started by", "Size", "Time", "Timeline",
            ]
        )
        #expect(
            parts.dropFirst().map(seen) == [
                Seen(identifier: "network-row.1", role: .row, label: "cart, 200, Document, 4.1 kB, 96 ms"),
                Seen(
                    identifier: "network-row.2",
                    role: .row,
                    label: "cart.css, 200, Style sheet, 6.8 kB, 41 ms"
                ),
                Seen(
                    identifier: "network-row.3",
                    role: .row,
                    label: "text.woff2 · fonts.example.net, 200, Font, 48.2 kB, 122 ms"
                ),
                Seen(
                    identifier: "network-row.4",
                    role: .row,
                    label: "prices?currency=EUR · api, 404, Fetch, 58 B, 31 ms"
                ),
                Seen(
                    identifier: "network-row.5",
                    role: .row,
                    label: "collect · stats.example.net, Blocked, Fetch"
                ),
                Seen(
                    identifier: "network-row.6",
                    role: .row,
                    label: "recommendations · api, 200, Fetch, 2.3 kB, 142 ms"
                ),
            ]
        )
        // A cell is named by its column and holds its text; the timeline is decoration.
        let cells = children(of: parts[4])
        #expect(
            cells.map(seen) == [
                Seen(identifier: "network-row.4.0", role: .cell, label: "Name"),
                Seen(identifier: "network-row.4.1", role: .cell, label: "Status"),
                Seen(identifier: "network-row.4.2", role: .cell, label: "Kind"),
                Seen(identifier: "network-row.4.3", role: .cell, label: "Started by"),
                Seen(identifier: "network-row.4.4", role: .cell, label: "Size"),
                Seen(identifier: "network-row.4.5", role: .cell, label: "Time"),
            ]
        )
        #expect(
            cells.map { ($0 as? NSAccessibilityProtocol)?.accessibilityValue() as? String } == [
                "prices?currency=EUR · api", "404", "Fetch", "cart.js:31", "58 B", "31 ms",
            ]
        )

        // Pressing a row selects it, which the table and the row both say, and opens the pane.
        let row = try #require(parts[4] as? NSView)
        #expect(row.accessibilityPerformPress())
        #expect(view.selectedID == ids[3] && row.isAccessibilitySelected())
        #expect((view.table.accessibilitySelectedRows() as? [NSView]) == [row])
        #expect(
            children(of: view).map { seen($0).identifier }.suffix(3) == [
                "network-requests", "network-totals", "network-detail",
            ]
        )
        let detail = view.detail
        #expect(seen(detail) == Seen(identifier: "network-detail", role: .group, label: "Request details"))
        #expect(
            children(of: detail).map(seen) == [
                Seen(identifier: "network-detail-close", role: .button, label: "Close Details"),
                Seen(identifier: "network-detail-tabs", role: .tabGroup, label: "Request details"),
                Seen(identifier: "network-headers", role: .group, label: "Headers"),
            ]
        )
        #expect(
            children(of: detail.tabs).map(seen) == [
                Seen(identifier: "network-detail-tabs.0", role: .radioButton, label: "Headers"),
                Seen(identifier: "network-detail-tabs.1", role: .radioButton, label: "Response"),
                Seen(identifier: "network-detail-tabs.2", role: .radioButton, label: "Timing"),
            ]
        )
        #expect(
            children(of: detail.headers).map(seen) == [
                Seen(identifier: "network-headers.0", role: .group, label: "Request"),
                Seen(identifier: "network-headers.1", role: .group, label: "Response headers"),
                Seen(identifier: "network-headers.2", role: .group, label: "Request headers"),
            ]
        )
        let status = try #require(children(of: children(of: detail.headers)[0])[2] as? NSView)
        #expect(seen(status) == Seen(identifier: "network-headers.0.2", role: .staticText, label: "Status"))
        #expect(status.accessibilityValue() as? String == "404 Not Found")
        // What is met in each state is noted as it is met: a view that has left the tree says nothing.
        var everything: [(shown: Seen, text: String?, element: ObjectIdentifier)] = []
        func note(_ elements: [NSObject]) {
            everything += elements.map { element in
                let item = element as? NSAccessibilityProtocol
                let text =
                    item?.accessibilityRole() == .staticText ? item?.accessibilityValue() as? String : nil
                return (seen(element), text, ObjectIdentifier(element))
            }
        }
        note([panel] + descendants(of: panel))

        detail.tabs.select(NetworkDetail.Tab.response.rawValue)
        #expect(
            children(of: detail).dropFirst(2).map { seen($0).identifier } == [
                "network-response-type", "network-response-size", "network-response-format",
                "network-response-body",
            ]
        )
        #expect(
            seen(detail.body)
                == Seen(identifier: "network-response-body", role: .staticText, label: "Response body")
        )
        #expect(
            detail.body.accessibilityValue() as? String
                == "{\n  \"error\": \"not_found\",\n  \"message\": \"No price list for EUR\"\n}"
        )
        #expect(children(of: detail.format).map { seen($0).label } == ["Formatted", "Raw"])
        note(descendants(of: detail))

        detail.tabs.select(NetworkDetail.Tab.timing.rawValue)
        #expect(
            children(of: detail).dropFirst(2).map { seen($0).identifier } == [
                "network-timing-start", "network-timing-total", "network-timing-phases",
                "network-timing-note",
            ]
        )
        #expect(seen(detail.timing.phases).role == .list)
        let waiting = try #require(children(of: detail.timing.phases)[5] as? NSView)
        #expect(
            seen(waiting)
                == Seen(
                    identifier: "network-timing-phases.5",
                    role: .staticText,
                    label: "Waiting for the server"
                )
        )
        #expect(waiting.accessibilityValue() as? String == "27 ms")
        note(descendants(of: detail))

        // The empty tool says how to record something and offers to reload the page.
        panel.clear.performPress()
        #expect(view.kinds.pills.allSatisfy { $0.accessibilityValue() as? String == "0" })
        #expect(
            children(of: view).dropFirst(4).map { seen($0).identifier } == [
                "network-empty-title", "network-empty-message", "network-reload",
            ]
        )
        #expect(
            seen(view.reloadPage) == Seen(identifier: "network-reload", role: .button, label: "Reload page")
        )
        note(descendants(of: view))

        // Everything met has a role, a name and an identifier, and no identifier names two things.
        var identifiers: [String: ObjectIdentifier] = [:]
        for (shown, text, element) in everything {
            #expect(shown.role != nil && shown.role != .unknown, "\(shown)")
            #expect(!shown.identifier.isEmpty, "\(shown)")
            #expect(!shown.label.isEmpty || text?.isEmpty == false, "\(shown)")
            let known = identifiers.updateValue(element, forKey: shown.identifier)
            #expect(known == nil || known == element, "\(shown) is used twice")
        }
        #expect(identifiers.count == 76)
    }
}

/// The Network tool over the engine's own log, with pages served from memory.
extension ViewportTests {
    /// Waits for the log to reach a state, one signal of the log at a time. No clock is involved.
    private func until(_ log: NetworkLog, _ reached: @escaping @Sendable (NetworkLog) -> Bool) async {
        for await _ in log.updates() where reached(log) { return }
    }

    /// Loads a page and waits until the log holds `count` requests that are all over.
    private func visit(_ path: String, in tab: BrowserTab, expecting count: Int) async {
        tab.addressText = "https://example.test\(path)"
        tab.go()
        await tab.loading?.value
        await until(tab.viewport.networkLog) { log in
            log.snapshot.count == count && log.snapshot.allSatisfy { $0.state != .pending }
        }
    }

    private func waitForShop(in tab: BrowserTab) async throws {
        while tab.title != "Shop ready" {
            try Task.checkCancellation()
            await tab.viewport.pageTasks?.value
            await Task.yield()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anOpenNetworkToolRecordsTheFirstNavigationFromANativePage() async throws {
        let browser = makeBrowser(serving: [NetworkPages.self])
        defer { for tab in browser.tabs { tab.close() } }
        let (window, first) = try await webWindow(browser)
        let view = showNetwork(in: window)
        let panel = window.developer.view
        first.viewport.networkLog.preserveLog = true
        await loadWithoutSettling("/plain", in: first)
        let earlier = first.viewport.networkLog.snapshot
        try #require(earlier.count == 1)

        let second = window.openTab()
        let log = second.viewport.networkLog
        #expect(!log.isRecording && !log.preserveLog && log.snapshot.isEmpty)
        #expect(panel.tool == .console && !panel.networkIsAvailable && view.isEmpty)
        second.addressText = "https://example.test/shop"
        second.go()
        #expect(panel.tool == .console && !panel.networkIsAvailable && view.isEmpty)
        await second.loading?.value
        try #require(second.load == .idle)
        try await waitForShop(in: second)
        #expect(panel.tool == .network && log.isRecording)
        #expect(view.table.rows.first?.cells[0].text == "shop")
        #expect(log.snapshot.first?.kind == .document)
        #expect(
            log.snapshot.filter { $0.kind == .fetch }.map(\.address) == [
                "https://example.test/items.json", "https://example.test/missing.json",
            ]
        )
        window.select(first)
        #expect(first.viewport.networkLog.snapshot == earlier)
        #expect(view.table.rows.map { $0.cells[0].text } == ["plain"])
        window.select(second)
        #expect(
            view.table.rows.filter { $0.cells[2].text == "Fetch" }.map { $0.cells[0].text } == [
                "items.json", "missing.json",
            ]
        )
        #expect(!view.preserve.isChecked)
    }

    @Test(arguments: [true, false])
    func abortingTheFirstWebNavigationLeavesTheNativePageUninspected(panelOpen: Bool) async throws {
        let browser = makeBrowser(serving: [NetworkPages.self])
        defer { for tab in browser.tabs { tab.close() } }
        let (window, first) = try await webWindow(browser)
        let view = showNetwork(in: window)
        let tab = window.openTab()
        let log = tab.viewport.networkLog
        tab.addressText = "https://example.test/plain"
        tab.go()
        let pending = tab.loading
        #expect(log.isRecording)
        window.select(first)
        tab.show(.start)
        await pending?.value
        #expect(!log.isRecording && tab.network == nil)

        if panelOpen {
            window.developer.view.tools.select(DeveloperPanelView.Tool.console.rawValue)
        } else {
            window.toggleConsole(nil)
        }
        window.select(tab)
        #expect(view.isEmpty)
        await loadWithoutSettling("/plain", in: tab)
        #expect(!log.isRecording && log.snapshot.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func networkRecordingFollowsTheReceivingWindow(inspecting: Bool, lastTab: Bool) async throws {
        let browser = makeBrowser(serving: [NetworkPages.self])
        defer { for tab in browser.tabs { tab.close() } }
        let source = browser.openWindow()
        let tab = try #require(source.selectedTab)
        await loadWithoutSettling("/plain", in: tab)
        _ = showNetwork(in: source)
        let log = tab.viewport.networkLog
        log.preserveLog = true
        await loadWithoutSettling("/plain", in: tab)
        let recorded = log.snapshot
        try #require(log.isRecording && recorded.count == 1)
        if !lastTab { source.openTab() }

        let destination = browser.openWindow()
        if inspecting {
            let other = try #require(destination.selectedTab)
            await loadWithoutSettling("/plain", in: other)
            _ = showNetwork(in: destination)
        }
        browser.move(tab, to: destination, at: 0)
        #expect(destination.selectedTab === tab)
        #expect(log.isRecording == inspecting)
        #expect(log.snapshot == recorded)
        #expect(source.developer.network.model.feed == nil)

        if !lastTab { source.window?.close() }
        #expect(!browser.windows.contains { $0 === source })
        #expect(log.isRecording == inspecting)
        await loadWithoutSettling("/plain", in: tab)
        #expect(log.snapshot.count == (inspecting ? 2 : 1))
        #expect(log.snapshot.first == recorded.first)

        destination.window?.close()
        #expect(!log.isRecording)
        #expect(destination.developer.network.model.subscription == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func theNetworkToolShowsWhatAPageReallyLoadsOnceItIsReloadedWithTheToolOpen() async throws {
        let browser = makeBrowser(serving: [NetworkPages.self])
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let log = tab.viewport.networkLog
        let panel = window.developer.view
        // The start page makes no requests, so the tool cannot be chosen there.
        #expect(tab.network == nil && !panel.networkIsAvailable)

        // Ordinary browsing records nothing. The page is left to finish its own fetches.
        tab.addressText = "https://example.test/shop"
        tab.go()
        await tab.loading?.value
        try await waitForShop(in: tab)
        #expect(!log.isRecording && log.snapshot.isEmpty)
        #expect(tab.network != nil && panel.networkIsAvailable)

        // Opened on a page that has loaded, the tool has nothing yet and says to reload.
        window.toggleConsole(nil)
        panel.tools.select(DeveloperPanelView.Tool.network.rawValue)
        let view = window.developer.network.view
        #expect(log.isRecording && view.isEmpty && !view.reloadPage.isHidden)
        #expect(view.emptyText.text.hasSuffix("Reload the page to see everything it loads."))

        // Its button reloads the tab, and everything the page loads is a row.
        view.reloadPage.performPress()
        #expect(tab.load == .loading)
        await tab.loading?.value
        await until(log) { log in
            log.snapshot.count == 7 && log.snapshot.allSatisfy { $0.state != .pending }
                && log.milestones.load != nil
        }
        await eventually {
            view.table.rows.count == 7 && !view.table.rows.contains { $0.cells[1].text == "Pending" }
                && view.totals.totals.text.contains("Loaded in")
        }
        func row(_ name: String) throws -> TableRow {
            try #require(view.table.rows.first { $0.cells[0].text == name })
        }
        #expect(view.table.rows.first?.cells[0].text == "shop")
        #expect(view.table.rows.allSatisfy { $0.cells[0].suffix == nil })
        let expected = [
            ("shop", "200", "Document", TableRow.Mark.none), ("shop.css", "200", "Style sheet", .none),
            ("shop.js", "200", "Script", .none), ("pixel.png", "200", "Image", .none),
            ("favicon.ico", "200", "Image", .none),
            ("items.json", "200", "Fetch", .none), ("missing.json", "404", "Fetch", .error),
        ]
        for (name, status, kind, mark) in expected {
            let row = try row(name)
            #expect(row.cells[1].text == status && row.cells[2].text == kind && row.mark == mark, "\(name)")
            // Every reply has a size and a time.
            #expect(row.cells[4].text.hasSuffix(" B") && row.cells[5].text.hasSuffix("s"), "\(name)")
            #expect(row.cells[6].timeline != nil)
        }
        #expect(try row("shop").cells[3].text == "Address field")
        #expect(try row("shop.css").cells[3].text.hasPrefix("shop"))
        let totals = view.totals.totals.parts
        #expect(totals.first?.text == "7 requests")
        #expect(totals.contains { $0.text.hasPrefix("Loaded in ") })
        #expect(totals.last == NetworkList.Totals.Part(text: "1 failed", tone: .error))

        // The request that was not found shows its headers and the body that came with it.
        let missing = try row("missing.json")
        view.table.select(missing.id)
        let detail = view.detail
        #expect(!detail.isHidden && view.selected?.status == 404)
        let groups = detail.headers.groups
        #expect(groups.map(\.title) == ["Request", "Response headers", "Request headers"])
        let summary = try #require(groups.first?.items)
        #expect(summary[0] == KeyValueItem("Address", "https://example.test/missing.json"))
        #expect(summary[1] == KeyValueItem("Method", "GET"))
        #expect(summary[2].key == "Status" && summary[2].value.hasPrefix("404") && summary[2].tone == .error)
        #expect(summary.last?.key == "Started by" && summary.last?.value.hasPrefix("shop") == true)
        let reply = try #require(groups.first { $0.title == "Response headers" }?.items)
        #expect(reply.contains { $0.key.lowercased() == "content-type" && $0.value == "application/json" })
        #expect(reply.contains { $0.key.lowercased() == "x-shop" && $0.value == "local" })
        detail.tabs.select(NetworkDetail.Tab.response.rawValue)
        #expect(detail.type.text == "application/json")
        #expect(detail.size.text == "\(NetworkPages.missing.utf8.count) bytes")
        #expect(
            detail.body.lines.map(\.text) == [
                "{", "  \"error\": \"not_found\",", "  \"message\": \"No such list\"", "}",
            ]
        )
        detail.format.select(1)
        #expect(detail.body.lines.map(\.text) == [NetworkPages.missing])
        // A body that is not text is described, not drawn.
        view.table.select(try row("pixel.png").id)
        detail.tabs.select(NetworkDetail.Tab.response.rawValue)
        #expect(detail.type.text == "image/png" && detail.note.text.hasSuffix("Binary data is not shown."))

        // Clear empties the log and the list.
        panel.clear.performPress()
        #expect(log.snapshot.isEmpty && view.isEmpty && view.selectedID == nil)

        // Another page starts another list.
        await visit("/plain", in: tab, expecting: 1)
        await eventually { view.table.rows.count == 1 }
        #expect(view.table.rows.map { $0.cells[0].text } == ["plain"])
        // With "Keep on navigation" the earlier requests stay above the new ones.
        #expect(view.preserve.accessibilityPerformPress() && log.preserveLog)
        await visit("/shop", in: tab, expecting: 8)
        await eventually { view.table.rows.count == 8 }
        #expect(view.table.rows.first?.cells[0].text == "plain")
        #expect(view.table.rows.dropFirst().first?.cells[0].text == "shop")
        #expect(view.totals.totals.parts.first?.text == "8 requests")
        // Without it the next page has the list to itself again.
        #expect(view.preserve.accessibilityPerformPress() && !log.preserveLog)
        await visit("/plain", in: tab, expecting: 1)
        await eventually { view.table.rows.count == 1 }
        #expect(view.table.rows.map { $0.cells[0].text } == ["plain"])

        // "Skip the cache" is the log's own switch, and closing the panel stops the recording.
        #expect(view.skipCache.accessibilityPerformPress() && log.disableCache)
        window.toggleConsole(nil)
        #expect(!log.isRecording)
        // A page the shell draws takes the tool away with the document.
        tab.show(.settings(.appearance))
        #expect(tab.network == nil && !panel.networkIsAvailable)
    }
}
