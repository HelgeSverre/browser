import AppKit
import Interface
import Testing

@testable import Browser

/// The developer panel on the console of a real document, in the same series as the other AppKit
/// cases. The page logs as it starts, warns from one timer and throws from another, and holds an
/// object whose getter would rename the document if anything read it.
extension ViewportTests {
    @MainActor
    private struct ConsolePage {
        let browser: Browser
        let window: BrowserWindow
        let tab: BrowserTab

        var model: ConsoleModel { window.developer.model }
        var view: ConsoleToolView { window.developer.view.console }
        var entries: [LogEntry] { view.log.entries }

        /// Load an address and wait for the document's startup and its timers.
        func open(_ address: String, in tab: BrowserTab? = nil) async {
            let tab = tab ?? self.tab
            tab.open(URL(string: address)!)
            await tab.loading?.value
            await tab.viewport.pageTasks?.value
        }

        /// Wait until the panel has heard of `count` entries.
        func shows(_ count: Int) async {
            await eventually { model.messages.count == count }
        }

        /// Run code at the prompt and wait for it, for the timers it started and for the panel.
        func run(_ code: String, shows count: Int) async {
            view.prompt.text = code
            view.prompt.submit()
            for task in model.pending.values { await task.value }
            await tab.viewport.pageTasks?.value
            await shows(count)
        }
    }

    /// A window with the developer panel open on the console page, after its three messages.
    private func consolePage() async throws -> ConsolePage {
        let browser = makeBrowser()
        let tab = browser.openTab()
        let page = ConsolePage(browser: browser, window: try #require(tab.host as? BrowserWindow), tab: tab)
        page.window.toggleConsole(nil)
        await page.open("https://example.org/console")
        await page.shows(3)
        return page
    }

    @Test func aDocumentsMessagesShowWithLevelChipAndPlaceAndClearEmptiesTheEngineToo() async throws {
        let page = try await consolePage()
        defer { for tab in page.browser.tabs { tab.close() } }
        #expect(page.model.messages.map(\.level) == [.log, .warn, .error])
        #expect(page.model.messages.map(\.origin) == [.console, .console, .exception])
        #expect(page.model.messages.map(\.category) == [.js, .js, .js])
        #expect(page.model.messages.map(\.text) == ["ready", "slow", "TypeError"])
        #expect(page.model.messages.map(\.position?.line) == [3, 4, 5])
        #expect(
            page.model.messages.map(\.position?.address)
                == Array(repeating: "https://example.org/console", count: 3)
        )
        #expect(
            page.model.messages[2].errorClass == "TypeError" && page.model.messages[2].message == "broken"
        )
        #expect(page.model.messages[2].frames.first?.position?.line == 5)
        // Ids rise, and the time since the document started never runs backwards.
        #expect(page.model.messages.map(\.id) == page.model.messages.map(\.id).sorted())
        #expect(page.model.messages.map(\.offset) == page.model.messages.map(\.offset).sorted())

        #expect(page.entries.map(\.kind) == [.plain, .warning, .error])
        #expect(page.entries.map(\.chip) == ["JS", "JS", "JS"])
        #expect(page.entries.map(\.text) == ["ready", "slow", "Uncaught TypeError: broken"])
        // The place is the short name of the source and the line.
        #expect(page.entries.map(\.trailing) == ["console:3", "console:4", "console:5"])
        #expect(page.view.levels.options.map(\.count) == ["3", "1", "1", "1"])
        // A document can run code, so the prompt is on.
        #expect(page.view.prompt.isEnabled && page.view.prompt.disabledReason == nil)

        let engine = try #require(await page.tab.viewport.content.console)
        #expect(engine.snapshot.count == 3)
        page.window.clearConsole(nil)
        #expect(engine.snapshot.isEmpty)
        #expect(page.entries.isEmpty && page.model.messages.isEmpty)
        #expect(page.window.developer.errors == 0)
    }

    @Test func aNewDocumentHasANewFeedAndAMoveWithinTheDocumentKeepsIt() async throws {
        let page = try await consolePage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let feed = try #require(page.tab.console)
        let subscription = try #require(page.model.subscription)
        var changes = 0
        let previous = page.model.onChange
        page.model.onChange = {
            changes += 1
            previous?()
        }

        // A fragment is a place in the same document: the feed, its rows and the listener stay.
        let prompt = page.view.prompt
        prompt.text = "basket"
        await page.open("https://example.org/console#part")
        #expect(page.tab.current?.fragment == "part")
        #expect(page.model.subscription == subscription && changes == 0)
        #expect(prompt.text == "basket" && prompt.isEnabled)
        #expect(page.entries.map(\.text) == ["ready", "slow", "Uncaught TypeError: broken"])

        // Another document has a console of its own, and the one before is no longer listened to.
        await page.open("https://example.org/console-next")
        await subscription.value
        #expect(page.model.subscription != subscription)
        #expect(prompt.text.isEmpty && prompt.isEnabled)
        await page.shows(1)
        #expect(page.entries.map(\.text) == ["next"] && page.entries.map(\.kind) == [.info])
        #expect(page.entries.map(\.trailing) == ["console-next:1"])
        // The feed of the document that is gone ends its streams and answers with nothing.
        for await _ in feed.updates() {}
        #expect(feed.snapshot().isEmpty)
        await feed.evaluate?("document.title = 'late'")
        #expect(await feed.complete?("document.qu") == [])
        #expect(page.tab.title == "Next" && page.tab.load == .idle)
        #expect(page.model.messages.count == 1)

        // Loading the same address again is a new document as well.
        let next = try #require(page.model.subscription)
        prompt.history.record("1 + 2")
        let previousEntry = prompt.history.previous(from: "document.title")
        prompt.text = try #require(previousEntry)
        page.tab.reload()
        await page.tab.loading?.value
        await next.value
        #expect(page.model.subscription != next)
        // Down must not recover a draft from the old document.
        #expect(prompt.history.next() == nil && prompt.history.entries == ["1 + 2"])

        // A page the shell draws has no console, and a closed tab has none either.
        page.tab.show(.settings(.appearance))
        #expect(page.tab.console == nil && page.model.feed == nil)
        #expect(page.view.prompt.disabledReason == "Open a web page to run JavaScript")
        await page.open("https://example.org/console")
        #expect(page.tab.console != nil)
        let tab = page.tab
        tab.close()
        #expect(tab.console == nil)
    }

    @Test func aFailedNavigationLeavesTheDraftForTheNextReturn() async throws {
        let page = try await consolePage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let prompt = page.view.prompt
        let subscription = try #require(page.model.subscription)
        prompt.text = "basket.count + 1"
        page.tab.open(URL(string: "https://example.org/unreachable")!)
        // Return before yielding to the load, while the visible document is suspended.
        prompt.submit()
        #expect(prompt.history.entries.isEmpty)
        #expect(page.model.pending.isEmpty)
        await page.tab.loading?.value
        #expect(page.model.subscription == subscription)
        try #require(prompt.text == "basket.count + 1")

        prompt.submit()
        for task in page.model.pending.values { await task.value }
        await page.shows(5)
        #expect(page.entries.suffix(2).map(\.text) == ["basket.count + 1", "3"])
        #expect(prompt.history.entries == ["basket.count + 1"] && prompt.text.isEmpty)
    }

    @Test func thePromptRunsCodeInTheDocumentAndItsRowsComeFromTheFeed() async throws {
        let page = try await consolePage()
        defer { for tab in page.browser.tabs { tab.close() } }
        await page.run("1 + 1", shows: 5)
        // One input and one result: the panel adds no row of its own.
        #expect(page.model.messages.suffix(2).map(\.origin) == [.input, .result])
        #expect(page.model.messages.last?.preview?.kind == .number)
        #expect(page.entries.suffix(2).map(\.kind) == [.input, .result])
        #expect(page.entries.suffix(2).map(\.text) == ["1 + 1", "2"])
        #expect(page.entries.suffix(2).map(\.chip) == [nil, nil])
        #expect(page.entries.last?.runs == [LogRun("2", .number)])

        // A thrown value is a result at level error. It is the prompt's, not one of the page's errors.
        await page.run("throw new RangeError('far')", shows: 7)
        let thrown = try #require(page.model.messages.last)
        #expect(thrown.origin == .result && thrown.level == .error && thrown.preview?.kind == .error)
        #expect(page.entries.last?.kind == .error && page.entries.last?.text == "RangeError: far")
        #expect(page.window.developer.errors == 1)

        // Names complete from what the document holds.
        let methods = await page.model.completions(for: "document.qu")
        #expect(methods.contains(PromptCompletion("querySelector", kind: "method")))
        #expect(
            await page.model.completions(for: "basket.cou") == [PromptCompletion("count", kind: "property")]
        )
    }

    @Test func aResultOpensToItsPropertiesWithoutRunningAGetter() async throws {
        let page = try await consolePage()
        defer { for tab in page.browser.tabs { tab.close() } }
        await page.run("basket", shows: 5)
        let result = try #require(page.entries.last)
        #expect(result.kind == .result && result.disclosure == .closed)
        // On one line the getter is a mark, never its value.
        #expect(result.text == "Object {count: 2, total: (…)}")
        let handle = try #require(page.model.messages.last?.preview?.handle)
        page.model.toggle(handle)
        for task in page.model.pending.values { await task.value }
        #expect(page.entries.last?.disclosure == .open)
        #expect(page.entries.last?.lines.map(\.text) == ["count: 2", "total: (…)"])
        #expect(page.model.expanded[handle]?.map(\.value.kind) == [.number, .accessor])
        // The getter would have renamed the document.
        await page.run("document.title", shows: 7)
        #expect(page.entries.last?.text == "\"Console\"" && page.tab.title == "Console")
    }

    @Test func whatThePromptChangesReachesTheTabAsATaskOfTheDocumentDoes() async throws {
        let page = try await consolePage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let viewport = page.tab.viewport
        await viewport.drawing?.value
        let height = try #require(viewport.frameData?.height)
        // A new title goes to the tab, and a changed document is drawn again.
        await page.run(
            "document.title = 'renamed'; document.body.appendChild(document.createElement('p')).style.height = '900px'",
            shows: 5
        )
        #expect(page.tab.title == "renamed")
        await viewport.drawing?.value
        #expect(try #require(viewport.frameData?.height) >= height + 900)
        // A timer the code started is waited for, though the document had nothing left to do.
        await page.run("setTimeout(() => { document.title = 'later'; console.log('tick'); }, 0)", shows: 8)
        #expect(page.tab.title == "later" && page.model.messages.last?.text == "tick")
        // A navigation the code asked for is the tab's, with a new document and a new console.
        page.view.prompt.text = "location.href = '/console-next'"
        page.view.prompt.submit()
        for task in page.model.pending.values { await task.value }
        await page.tab.loading?.value
        #expect(page.tab.current?.path == "/console-next" && page.tab.title == "Next")
        await page.shows(1)
        #expect(page.entries.map(\.text) == ["next"])
    }

    @Test func stoppingARunEndsItBeforeItsTimeIsUp() async throws {
        let page = try await consolePage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let feed = try #require(page.tab.console)
        let evaluate = try #require(feed.evaluate)
        let run = Task.detached { await evaluate("while (true) {}") }
        // The input is in the console once the code is running. The watcher is off the main actor,
        // so nothing else in the process can hold up the stop.
        await Task.detached {
            for await _ in feed.updates() where feed.snapshot().contains(where: { $0.origin == .input }) {
                break
            }
            run.cancel()
        }.value
        await run.value
        #expect(feed.snapshot().last?.text == "Canceled")
        // The document still runs code afterwards.
        await page.run("2 + 3", shows: 7)
        #expect(page.entries.last?.text == "5")
    }

    @Test func theToolbarCountsFollowTheDocumentOfTheTabInFront() async throws {
        let page = try await consolePage()
        defer { for tab in page.browser.tabs { tab.close() } }
        let button = page.window.developer
        #expect(button.errors == 1 && button.warnings == 1)
        let second = page.window.openTab(beside: page.tab)
        #expect(button.errors == 0 && button.warnings == 0)
        await page.open("https://example.org/console-next", in: second)
        await page.shows(1)
        #expect(button.errors == 0 && button.warnings == 0)
        // A tab behind keeps its console, and its counts are back with it.
        page.window.select(page.tab)
        #expect(button.errors == 1 && button.warnings == 1 && page.entries.count == 3)
        page.window.select(second)
        #expect(button.errors == 0 && page.entries.map(\.text) == ["next"])
    }
}
