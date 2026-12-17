import AppKit
import Interface
import Profile
import Testing

@testable import Browser

/// Suggestions under the address field, and how the field shows an address.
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

    private struct Stage {
        let window: BrowserWindow
        /// The selected tab of `window`, on the start page.
        let tab: BrowserTab
        /// A background tab of `window`, titled "First".
        let behind: BrowserTab
        let otherWindow: BrowserWindow
        /// The selected tab of `otherWindow`, titled "Control".
        let elsewhere: BrowserTab
    }

    /// Two windows with a loaded tab each beside the one typed in, and two bookmarks.
    private func stage(in browser: Browser) async throws -> Stage {
        try browser.profile.bookmarks.update { tree in
            let links = [
                ("Reading list", "https://example.test/links"), ("Garden", "https://docs.example/plants"),
            ]
            for (title, address) in links {
                try tree.add(
                    Bookmark(title: title, url: try #require(URL(string: address))),
                    to: tree.bar,
                    at: nil
                )
            }
        }
        let otherWindow = browser.openWindow()
        let elsewhere = try #require(otherWindow.selectedTab)
        await load("/control", in: elsewhere)
        let window = browser.openWindow()
        let tab = try #require(window.selectedTab)
        let behind = window.openTab(beside: tab, selected: false)
        await load("/start", in: behind)
        return Stage(window: window, tab: tab, behind: behind, otherWindow: otherWindow, elsewhere: elsewhere)
    }

    /// Put the keyboard in the address field and type, as the field editor does for a key press.
    @discardableResult
    private func type(_ text: String, in window: BrowserWindow) throws -> NSTextView {
        window.openLocation(nil)
        let editor = try #require(window.window?.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
        return editor
    }

    private func press(_ command: Selector, in editor: NSTextView) {
        editor.doCommand(by: command)
    }

    private var down: Selector { #selector(NSResponder.moveDown(_:)) }
    private var up: Selector { #selector(NSResponder.moveUp(_:)) }
    private var enter: Selector { #selector(NSResponder.insertNewline(_:)) }
    private var escape: Selector { #selector(NSResponder.cancelOperation(_:)) }

    private func summary(_ suggestions: AddressSuggestions) -> [String] {
        suggestions.rows.map { "\($0.kind): \($0.title) | \($0.detail)" }
    }

    @Test func typingListsTheTypedAddressOpenTabsOfEveryWindowAndBookmarks() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let stage = try await stage(in: browser)
        let suggestions = stage.window.address.suggestions
        #expect(!suggestions.isOpen)

        let editor = try type("example.test", in: stage.window)
        #expect(suggestions.isOpen)
        // The typed address, this window's tab before the other window's, then the bookmark. The tab
        // typed in is on the start page and is not offered; the bookmark on another host does not match.
        #expect(
            summary(suggestions) == [
                "typedAddress: example.test | https://example.test",
                "openTab: First | example.test/start",
                "openTab: Control | example.test/control",
                "bookmark: Reading list | example.test/links",
            ]
        )
        #expect(suggestions.highlighted == nil)

        // The panel hangs under the field at its width and never takes the keyboard.
        let host = try #require(stage.window.window)
        let panel = suggestions.panel.window
        #expect(panel.parent === host)
        #expect(!panel.canBecomeKey)
        #expect(!panel.isKeyWindow)
        #expect(host.firstResponder === editor)
        let field = host.convertToScreen(stage.window.address.convert(stage.window.address.bounds, to: nil))
        let surface = panel.convertToScreen(suggestions.panel.surface.frame)
        #expect(surface.width == field.width)
        #expect(surface.minX == field.minX)
        #expect(surface.maxY == field.minY - 8)

        // Narrowing the text narrows the list, and text that matches nothing closes it.
        editor.insertText("/st", replacementRange: editor.selectedRange())
        #expect(suggestions.rows.map(\.title) == ["example.test/st", "First"])
        editor.selectAll(nil)
        editor.insertText("about:nothing", replacementRange: editor.selectedRange())
        #expect(!suggestions.isOpen)
        #expect(suggestions.rows.isEmpty)
        #expect(host.firstResponder === editor)
    }

    @Test func theArrowsMoveTheHighlightThroughTheRowsAndReturnOpensTheHighlightedOne() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let stage = try await stage(in: browser)
        let address = stage.window.address
        let suggestions = address.suggestions
        let host = try #require(stage.window.window)
        let editor = try type("read", in: stage.window)
        #expect(suggestions.rows.map(\.kind) == [.typedAddress, .bookmark])
        #expect(suggestions.highlighted == nil)

        // Down from the typed text reaches the first row; the field shows its address, not selected.
        press(down, in: editor)
        #expect(suggestions.highlighted?.kind == .typedAddress)
        #expect(address.displayedText == "https://read")
        press(down, in: editor)
        #expect(suggestions.highlighted?.title == "Reading list")
        #expect(address.displayedText == "https://example.test/links")
        #expect(editor.selectedRange() == NSRange(location: 26, length: 0))
        // The draft is still what the user typed.
        #expect(address.text == "read")
        #expect(stage.tab.addressText == "read")

        // Past the last row there is no highlight and the typed text is back; Up returns to the row.
        press(down, in: editor)
        #expect(suggestions.highlighted == nil)
        #expect(address.displayedText == "read")
        #expect(suggestions.isOpen)
        press(up, in: editor)
        #expect(suggestions.highlighted?.title == "Reading list")
        press(up, in: editor)
        press(up, in: editor)
        #expect(suggestions.highlighted == nil)
        #expect(address.displayedText == "read")
        #expect(host.firstResponder === editor)

        // Return opens the highlighted bookmark in this tab and closes the panel.
        press(up, in: editor)
        #expect(suggestions.highlighted?.title == "Reading list")
        press(enter, in: editor)
        #expect(!suggestions.isOpen)
        await settle(stage.tab)
        #expect(stage.tab.current?.absoluteString == "https://example.test/links")
        #expect(stage.tab.title == "Ready")
        #expect(address.text == "https://example.test/links")
        #expect(stage.window.strip.selected == stage.tab.id)
    }

    @Test func choosingAnOpenTabSelectsItInItsWindowAndLeavesTheCurrentTabAlone() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let stage = try await stage(in: browser)
        let suggestions = stage.window.address.suggestions
        // The other window shows a different tab, so choosing the suggestion has to select the tab.
        let cover = stage.otherWindow.openTab(beside: stage.elsewhere)
        #expect(stage.otherWindow.selectedTab === cover)

        let before = NSApp.orderedWindows
        #expect(
            try #require(before.firstIndex { $0 === stage.window.window })
                < (try #require(before.firstIndex { $0 === stage.otherWindow.window }))
        )
        let editor = try type("contr", in: stage.window)
        #expect(suggestions.rows.map(\.kind) == [.typedAddress, .openTab])
        press(down, in: editor)
        press(down, in: editor)
        #expect(stage.window.address.displayedText == "https://example.test/control")
        press(enter, in: editor)

        #expect(!suggestions.isOpen)
        #expect(stage.otherWindow.selectedTab === stage.elsewhere)
        // Its window came in front of the one typed in.
        let order = NSApp.orderedWindows
        let front = try #require(order.firstIndex { $0 === stage.otherWindow.window })
        let back = try #require(order.firstIndex { $0 === stage.window.window })
        #expect(front < back)
        // The tab typed in did not navigate, is still selected in its window and lost its draft.
        #expect(stage.window.selectedTab === stage.tab)
        #expect(stage.tab.page == .start)
        #expect(stage.tab.loading == nil)
        #expect(stage.tab.addressText == "")
        #expect(stage.elsewhere.current?.path == "/control")

        // A tab of the same window is selected in place, by a press on its row.
        try type("first", in: stage.window)
        let row = try #require(children(of: suggestions.list).last as? NSAccessibilityProtocol)
        #expect(row.accessibilityIdentifier() == "suggestion-2")
        #expect(row.accessibilityPerformPress())
        #expect(!suggestions.isOpen)
        #expect(stage.window.selectedTab === stage.behind)
        #expect(stage.tab.addressText == "")
        #expect(stage.window.address.text == "https://example.test/start")
    }

    @Test func escapeClosesTheSuggestionsAndASecondEscapeRestoresTheAddress() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let stage = try await stage(in: browser)
        let address = stage.window.address
        let suggestions = address.suggestions
        stage.window.select(stage.behind)
        let host = try #require(stage.window.window)

        // The tab typed in is not offered as an open tab, though its title matches.
        try type("first", in: stage.window)
        #expect(suggestions.rows.map(\.kind) == [.typedAddress])

        let editor = try type("read", in: stage.window)
        press(down, in: editor)
        press(down, in: editor)
        #expect(address.displayedText == "https://example.test/links")

        // The first Escape closes the panel and shows the typed text again.
        press(escape, in: editor)
        #expect(!suggestions.isOpen)
        #expect(address.displayedText == "read")
        #expect(stage.behind.addressText == "read")
        #expect(host.firstResponder === editor)
        // With the panel closed the arrows are the field's own again.
        press(down, in: editor)
        #expect(!suggestions.isOpen)

        // The second puts back the address of the page shown, selected, and keeps the keyboard.
        press(escape, in: editor)
        #expect(address.displayedText == "https://example.test/start")
        #expect(stage.behind.addressText == "https://example.test/start")
        #expect(editor.selectedRange() == NSRange(location: 0, length: 26))
        #expect(host.firstResponder === editor)
        #expect(stage.behind.current?.path == "/start")
    }

    @Test func theSuggestionsCloseOnCommitTabSwitchAndFocusLeavingAndIgnoreTextSetWithoutTyping() async throws
    {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let stage = try await stage(in: browser)
        let address = stage.window.address
        let suggestions = address.suggestions
        let host = try #require(stage.window.window)

        // Return with no highlight commits the typed text, as it did before there were suggestions.
        // The start page keeps the keyboard in the field while the address loads.
        var editor = try type("https://example.test/next", in: stage.window)
        #expect(suggestions.isOpen)
        press(enter, in: editor)
        #expect(!suggestions.isOpen)
        #expect(host.firstResponder is NSTextView)
        await settle(stage.tab)
        #expect(stage.tab.current?.absoluteString == "https://example.test/next")

        // A tab on the start page is not offered as an open tab.
        let spare = stage.window.openTab(beside: stage.tab, selected: false)
        try type("new", in: stage.window)
        #expect(suggestions.rows.map(\.kind) == [.typedAddress])

        // A tab switch closes them, also when the next tab holds the same draft and keeps the
        // keyboard in the field, and the draft stays with the tab it was typed in.
        spare.addressText = "fir"
        editor = try type("fir", in: stage.window)
        #expect(suggestions.isOpen)
        press(down, in: editor)
        #expect(suggestions.highlighted?.kind == .typedAddress)
        stage.window.select(spare)
        #expect(host.firstResponder is NSTextView)
        #expect(!suggestions.isOpen)
        #expect(stage.tab.addressText == "fir")
        #expect(address.displayedText == "fir")
        stage.window.select(stage.tab)
        #expect(address.text == "fir")
        #expect(!suggestions.isOpen)

        // The keyboard leaving the field closes them and leaves the typed text in it.
        editor = try type("fir", in: stage.window)
        press(down, in: editor)
        press(down, in: editor)
        #expect(address.displayedText == "https://example.test/start")
        #expect(host.makeFirstResponder(nil))
        #expect(!suggestions.isOpen)
        #expect(address.displayedText == "fir")

        // Text set by the tab or by automation is not typing, and an emptied field shows nothing.
        stage.window.openLocation(nil)
        stage.tab.addressText = "example.test"
        #expect(address.text == "example.test")
        #expect(!suggestions.isOpen)
        address.text = "first"
        #expect(!suggestions.isOpen)
        editor = try type("first", in: stage.window)
        #expect(suggestions.isOpen)
        address.text = "example.org"
        #expect(!suggestions.isOpen)
        editor = try type("f", in: stage.window)
        #expect(suggestions.isOpen)
        editor.deleteBackward(nil)
        #expect(address.text == "")
        #expect(!suggestions.isOpen)
    }

    @Test func aSearchRowComesLastAndOnlyWithASearchTemplate() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let stage = try await stage(in: browser)
        let address = stage.window.address
        let suggestions = address.suggestions

        // Without a template, words that are no address offer nothing, and one word opens over https.
        try type("first page", in: stage.window)
        #expect(!suggestions.isOpen)
        try type("first", in: stage.window)
        #expect(suggestions.rows.map(\.kind) == [.typedAddress, .openTab])

        browser.profile.settings.update { $0.searchTemplate = "https://search.example/find?q=%s" }
        var editor = try type("first", in: stage.window)
        #expect(suggestions.rows.map(\.kind) == [.openTab, .search])
        #expect(suggestions.rows.last?.title == "first")
        // An address gets no search row.
        try type("example.test", in: stage.window)
        #expect(!suggestions.rows.contains { $0.kind == .search })

        // The search row keeps the typed text in the field and opens the search address.
        editor = try type("first page", in: stage.window)
        #expect(suggestions.rows.map(\.kind) == [.search])
        press(up, in: editor)
        #expect(suggestions.highlighted?.kind == .search)
        #expect(address.displayedText == "first page")
        press(enter, in: editor)
        #expect(!suggestions.isOpen)
        await settle(stage.tab)
        #expect(stage.tab.current?.absoluteString == "https://search.example/find?q=first%20page")
    }

    @Test func theOpenSuggestionsAreAListOfNamedRowsWithTheHighlightedOneSelected() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let stage = try await stage(in: browser)
        let address = stage.window.address
        let suggestions = address.suggestions
        let editor = try type("example.test", in: stage.window)

        // The panel is a window of its own; its content is one group holding the list.
        let root = try #require(suggestions.panel.window.contentView)
        let group = try #require(children(of: root).first)
        #expect(children(of: root).count == 1)
        #expect(
            seen(group) == Seen(identifier: "address-suggestions-panel", role: .group, label: "Suggestions")
        )
        let list = try #require(children(of: group).first)
        #expect(children(of: group).count == 1)
        #expect(seen(list) == Seen(identifier: "address-suggestions", role: .list, label: "Suggestions"))
        let rows = children(of: list)
        #expect(
            rows.map(seen) == [
                Seen(identifier: "suggestion-1", role: .button, label: "example.test, https://example.test"),
                Seen(identifier: "suggestion-2", role: .button, label: "First, example.test/start, Open tab"),
                Seen(
                    identifier: "suggestion-3",
                    role: .button,
                    label: "Control, example.test/control, Open tab"
                ),
                Seen(
                    identifier: "suggestion-4",
                    role: .button,
                    label: "Reading list, example.test/links, Bookmark"
                ),
            ]
        )
        let items = rows.compactMap { $0 as? NSAccessibilityProtocol }
        #expect(items.map { $0.accessibilityHelp() } == ["Address", "Open tab", "Open tab", "Bookmark"])
        #expect(items.allSatisfy { $0.isAccessibilityEnabled() })

        // The highlighted row is the list's selected child, and the field shares its focus with the list.
        let listElement = try #require(list as? NSAccessibilityProtocol)
        #expect(listElement.accessibilitySelectedChildren()?.isEmpty == true)
        press(down, in: editor)
        press(down, in: editor)
        #expect(items.map { $0.isAccessibilitySelected() } == [false, true, false, false])
        #expect((listElement.accessibilitySelectedChildren() as? [NSObject]) == [rows[1]])
        let bar = try #require(
            children(of: stage.window.toolbar).first { seen($0).identifier == "address-bar" }
        )
        let field = try #require(children(of: bar).first as? NSAccessibilityProtocol)
        #expect(field.accessibilityIdentifier() == "address-field")
        #expect((field.accessibilitySharedFocusElements() as? [NSObject]) == [suggestions.list])
        // The field's value is what it shows: the highlighted row's address.
        #expect(stage.window.address.displayedText == "https://example.test/start")

        press(escape, in: editor)
        #expect(field.accessibilitySharedFocusElements()?.isEmpty ?? true)
        #expect(children(of: suggestions.list).isEmpty)
    }

    @Test func theFieldShowsOnlyTheSiteWithoutTheKeyboardWhenTheFullAddressIsOff() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let host = try #require(window.window)
        let address = window.address
        let bar = try #require(children(of: window.toolbar).first { seen($0).identifier == "address-bar" })
        let element = try #require(children(of: bar).first as? NSAccessibilityProtocol)
        #expect(element.accessibilityIdentifier() == "address-field")
        let full = "https://example.test/links?sort=name#top"
        tab.addressText = full
        tab.go()
        await settle(tab)
        #expect(host.firstResponder === tab.viewport)

        // The setting is on at first: the field shows the address whole with and without the keyboard.
        #expect(address.displayedText == full)
        window.openLocation(nil)
        #expect(address.displayedText == full)
        #expect(host.makeFirstResponder(tab.viewport))

        // Turned off, it applies at once: the site alone, with the whole address kept everywhere else.
        browser.profile.settings.update { $0.showsFullAddress = false }
        #expect(address.displayedText == "example.test")
        #expect(address.text == full)
        #expect(tab.addressText == full)
        #expect(element.accessibilityValue() as? String == full)

        // A window opened while it is off starts that way.
        let later = browser.openWindow()
        let other = try #require(later.selectedTab)
        await load("/start", in: other)
        #expect(later.address.displayedText == "example.test")
        #expect(later.address.text == "https://example.test/start")

        // Taking the keyboard shows the whole address, selected; giving it up shows the site again.
        window.openLocation(nil)
        var editor = try #require(host.firstResponder as? NSTextView)
        #expect(editor.string == full)
        #expect(editor.selectedRange() == NSRange(location: 0, length: full.utf16.count))
        #expect(address.displayedText == full)
        #expect(element.accessibilityValue() as? String == full)
        #expect(host.makeFirstResponder(tab.viewport))
        #expect(address.displayedText == "example.test")

        // A press on the shortened address goes to the bar, which selects the whole address.
        let inField = address.convert(NSPoint(x: address.keyView.bounds.midX, y: 2), from: address.keyView)
        let inBar = try #require(address.superview).convert(inField, from: address)
        #expect(address.hitTest(inBar) === address)
        let press = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: address.convert(inField, to: nil),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: host.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )
        )
        address.mouseDown(with: press)
        editor = try #require(host.firstResponder as? NSTextView)
        #expect(editor.selectedRange() == NSRange(location: 0, length: full.utf16.count))
        // With the keyboard in the field a press is the field's own, to place the caret.
        #expect(address.hitTest(inBar) !== address)

        // A draft is no address and stays as typed; automation sets and reads the whole address.
        editor.insertText("exam", replacementRange: editor.selectedRange())
        #expect(host.makeFirstResponder(tab.viewport))
        #expect(address.displayedText == "exam")
        element.setAccessibilityValue("https://docs.example:8080/a/b")
        #expect(address.text == "https://docs.example:8080/a/b")
        #expect(address.displayedText == "docs.example")
        #expect(element.accessibilityValue() as? String == "https://docs.example:8080/a/b")
        tab.revertAddress()
        #expect(address.displayedText == "example.test")

        // An internal page shows its address either way.
        tab.show(.settings(.tabs))
        #expect(host.makeFirstResponder(nil))
        #expect(address.displayedText == "about:settings/tabs")
        #expect(element.accessibilityValue() as? String == "about:settings/tabs")
        window.openLocation(nil)
        #expect(address.displayedText == "about:settings/tabs")

        // Turned on again, the whole web address is back without the keyboard.
        tab.addressText = full
        tab.go()
        await settle(tab)
        #expect(host.firstResponder === tab.viewport)
        #expect(address.displayedText == "example.test")
        browser.profile.settings.update { $0.showsFullAddress = true }
        #expect(address.displayedText == full)
        #expect(address.hitTest(inBar) !== address)
        #expect(element.accessibilityValue() as? String == full)
    }

    @Test func aClosedTabStillAppearsInAddressSuggestionsFromHistory() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let stage = try await stage(in: browser)
        stage.behind.close()
        try type("first", in: stage.window)
        #expect(
            summary(stage.window.address.suggestions) == [
                "typedAddress: first | https://first",
                "history: First | example.test/start",
            ]
        )
        let suggestions = stage.window.address.suggestions
        let row = try #require(children(of: suggestions.list).last as? NSAccessibilityProtocol)
        #expect(row.accessibilityHelp() == "History")
        browser.profile.history.clearHistory()
        #expect(!suggestions.isOpen)
        try type("first", in: stage.window)
        #expect(suggestions.rows.map(\.kind) == [.typedAddress])
    }
}
