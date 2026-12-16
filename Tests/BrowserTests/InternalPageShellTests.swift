import AppKit
import Testing

@testable import Browser

/// Internal pages in a window, in the same series as the other AppKit cases.
extension ViewportTests {
    private func settle(_ tab: BrowserTab) async {
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
    }

    private func load(_ path: String, in tab: BrowserTab) async {
        tab.addressText = "https://example.test\(path)"
        tab.go()
        await settle(tab)
    }

    /// The elements assistive technology meets directly below `element`, in its order.
    private func children(of element: NSObject) -> [NSObject] {
        let all = (element as? NSAccessibilityProtocol)?.accessibilityChildren() ?? []
        return NSAccessibility.unignoredChildren(from: all).compactMap { $0 as? NSObject }
    }

    private func identifier(_ element: NSObject) -> String {
        (element as? NSAccessibilityProtocol)?.accessibilityIdentifier() ?? ""
    }

    /// The page region of the window, as automation finds it.
    private func pageRegion(of window: BrowserWindow) throws -> NSObject {
        let root = try #require(window.window?.contentView)
        let regions = NSAccessibility.unignoredChildren(from: [root]).compactMap { $0 as? NSObject }
        return try #require(regions.first { identifier($0) == "page-container" })
    }

    @Test func aNewTabShowsTheStartPageAndThePageRegionListsOnlyWhatIsVisible() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        #expect(tab.page == .start)
        #expect(tab.title == "New Tab")
        #expect(tab.current == InternalPage.start.url)
        #expect(!tab.canGoBack)
        #expect(window.address.text == "")
        #expect(tab.viewport.isHidden && tab.viewport.superview === window.content(of: tab).superview)

        let region = try pageRegion(of: window)
        let start = try #require(children(of: region).first as? NSView)
        #expect(children(of: region).map(identifier) == ["start-page"])
        #expect(start.accessibilityRole() == .group)
        #expect(start.accessibilityLabel() == "New Tab")
        #expect(start === window.content(of: tab))
        #expect(!start.isHidden && start.frame == tab.viewport.frame)
        let texts = children(of: start).compactMap { $0 as? NSAccessibilityProtocol }
        #expect(texts.map { $0.accessibilityRole() } == [.staticText])
        #expect(texts.first?.accessibilityValue() as? String == "New Tab")

        // A second tab on another page hides the first one's view from the tree.
        browser.showSettings(nil)
        let settings = try #require(window.selectedTab)
        #expect(settings !== tab)
        #expect(children(of: region).map(identifier) == ["settings-page"])
        let page = try #require(children(of: region).first as? NSAccessibilityProtocol)
        #expect(page.accessibilityLabel() == "Settings")
        window.select(tab)
        #expect(children(of: region).map(identifier) == ["start-page"])

        // A document replaces the internal page in the region.
        await load("/start", in: tab)
        #expect(tab.page == nil)
        #expect(!tab.viewport.isHidden)
        #expect(window.content(of: tab) === tab.viewport)
        #expect(start.superview == nil)
        #expect(!children(of: region).map(identifier).contains("start-page"))
    }

    @Test func showingSettingsOverADocumentEndsItsTasksSoALaterTimerCannotRetitleTheTab() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        tab.addressText = "https://example.test/ticking"
        tab.go()
        await tab.loading?.value
        // The document's timers are still due when the user leaves it.
        let running = try #require(tab.viewport.pageTasks)

        tab.show(.settings(.tabs))
        #expect(tab.viewport.pageTasks == nil)
        #expect(tab.page == .settings(.tabs))
        #expect(tab.load == .idle)
        #expect(tab.addressText == "about:settings/tabs")
        #expect(window.address.text == "about:settings/tabs")
        #expect(tab.viewport.isHidden && tab.viewport.superview != nil)
        #expect(tab.viewport.bounds.width > 0)
        #expect(window.window?.firstResponder is NSTextView)
        await running.value
        await tab.viewport.drawing?.value
        #expect(tab.title == "Settings")
        #expect(window.window?.title == "Settings")
        #expect(window.tabStrip.titles == ["Settings"])
        #expect(tab.viewport.frameData == nil)

        // A report that was already on its way from the unloaded document changes nothing.
        tab.viewport.onError(URLError(.networkConnectionLost))
        #expect(tab.load == .idle)
        #expect(tab.title == "Settings")
    }

    @Test func historyCrossesInternalPagesAndGoingBackLoadsTheDocumentAgain() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        await load("/start", in: tab)
        tab.viewport.scroll(by: 125)
        await tab.viewport.drawing?.value
        tab.show(.settings(.appearance))
        #expect(tab.canGoBack && !tab.canGoForward)
        #expect(window.toolbar.back.isEnabled)

        tab.previous()
        #expect(tab.page == .settings(.appearance))
        #expect(tab.load == .loading)
        await settle(tab)
        #expect(tab.page == nil)
        #expect(tab.current?.path == "/start")
        #expect(tab.title == "First")
        #expect(tab.addressText == "https://example.test/start")
        #expect(!tab.viewport.isHidden)
        #expect(window.window?.firstResponder === tab.viewport)
        // The stopped viewport draws the reloaded document from its top.
        let frame = try #require(tab.viewport.frameData)
        #expect(frame.request.scroll == 0)
        #expect(frame.links.count == 1)
        #expect(tab.canGoBack && tab.canGoForward)

        tab.next()
        #expect(tab.page == .settings(.appearance))
        #expect(tab.title == "Settings")
        #expect(tab.canGoBack && !tab.canGoForward)
        tab.reload()
        #expect(tab.page == .settings(.appearance))
        #expect(tab.canGoBack && !tab.canGoForward)

        tab.previous()
        await settle(tab)
        tab.previous()
        #expect(tab.page == .start)
        #expect(tab.addressText == "")
        #expect(tab.title == "New Tab")
        #expect(!tab.canGoBack && tab.canGoForward)
        #expect(tab.viewport.isHidden)
    }

    @Test func aDocumentCannotOpenAnInternalPageByScriptOrLink() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        window.onRejectedInput = {}
        await load("/escape", in: tab)
        #expect(tab.page == nil)
        #expect(tab.current?.path == "/escape")
        #expect(tab.title == "Escape")

        for disposition in [Viewport.LinkDisposition.currentTab, .newTab, .backgroundTab] {
            tab.viewport.onLink("about:settings", disposition)
            await settle(tab)
        }
        #expect(tab.page == nil)
        #expect(tab.current?.path == "/escape")
        #expect(browser.tabs == [tab])
        #expect(!window.content(of: tab).isHidden && window.content(of: tab) === tab.viewport)
    }

    @Test func typingAnInternalAddressOpensThePageAndAnUnknownOneIsRefused() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        var rejections = 0
        window.onRejectedInput = { rejections += 1 }
        func type(_ text: String) throws {
            window.openLocation(nil)
            let editor = try #require(window.window?.firstResponder as? NSTextView)
            editor.insertText(text, replacementRange: editor.selectedRange())
            window.address.onCommit()
        }

        try type("about:settings")
        #expect(tab.page == .settings(.appearance))
        #expect(tab.title == "Settings")
        #expect(window.address.text == "about:settings/appearance")
        #expect(tab.current == InternalPage.settings(.appearance).url)
        #expect(tab.canGoBack)

        // Automation sets the field's value without typing, and what it commits is what it set.
        window.address.text = "about:settings/bookmarks"
        window.address.onCommit()
        #expect(tab.page == .settings(.bookmarks))

        try type("about:nothing")
        #expect(rejections == 1)
        #expect(tab.page == .settings(.bookmarks))

        try type("  ABOUT:Start ")
        #expect(tab.page == .start)
        #expect(window.address.text == "")
        #expect(rejections == 1)

        // Text that is not an address is searched only when the profile has a search address.
        browser.profile.settings.update { $0.searchTemplate = "https://example.test/next?q=%s" }
        try type("two words")
        await settle(tab)
        #expect(tab.page == nil)
        #expect(tab.current?.absoluteString == "https://example.test/next?q=two%20words")
    }

    @Test func theSettingsCommandOpensOneSettingsTabAndSelectsItAfterwards() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)

        let app = try #require(MenuCommands.mainMenu().main.items.first?.submenu)
        #expect(app.items.map(\.title) == ["About Browser", "", "Settings…", "", "Quit Browser"])
        let item = try #require(app.items.first { $0.title == "Settings…" })
        #expect(item.keyEquivalent == "," && item.keyEquivalentModifierMask == .command)
        #expect(item.action == #selector(Browser.showSettings(_:)))

        browser.showSettings(nil)
        let settings = try #require(window.selectedTab)
        #expect(settings.page == .settings(.appearance))
        #expect(window.strip.tabs.map(\.id) == [first.id, settings.id])
        #expect(window.tabStrip.titles == ["New Tab", "Settings"])
        browser.showSettings(nil)
        #expect(window.strip.tabs.count == 2)
        window.select(first)
        browser.showSettings(nil)
        #expect(window.strip.selected == settings.id)
        #expect(browser.tabs == [first, settings])
        #expect(browser.windows.count == 1)

        // With every window closed, the command opens one holding only the settings tab.
        for tab in browser.tabs { tab.close() }
        #expect(browser.windows.isEmpty)
        browser.showSettings(nil)
        #expect(browser.tabs.map(\.page) == [.settings(.appearance)])
    }
}
