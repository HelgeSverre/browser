import AppKit
import Carbon.HIToolbox
import Interface
import Testing
import Workspace

@testable import Browser

@Suite("Tab search filter")
struct TabSearchFilterTests {
    @Test func theFilterReadsTitlesAndAddressesWhateverTheirCase() {
        let entries = [
            TabSearch.Entry(id: TabID(), title: "Weather", address: "https://forecast.test/today"),
            TabSearch.Entry(
                id: TabID(),
                title: "Notes",
                address: "https://pad.test/Weekly",
                group: "Forecasts"
            ),
            TabSearch.Entry(id: TabID(), title: "New Tab"),
        ]
        func titles(_ query: String) -> [String] { TabSearch.matches(entries, query: query).map(\.title) }
        #expect(titles("") == ["Weather", "Notes", "New Tab"])
        #expect(titles("   ") == ["Weather", "Notes", "New Tab"])
        #expect(titles("WE") == ["Weather", "Notes"])
        #expect(titles("weather") == ["Weather"])
        #expect(titles("PAD.test") == ["Notes"])
        #expect(titles(" tab ") == ["New Tab"])
        // The group's name is shown but not searched.
        #expect(titles("forecast") == ["Weather"])
        #expect(titles("nothing") == [])
    }
}

/// The panel that lists a window's tabs, driven by its button, its command and the keyboard.
extension ViewportTests {
    private func key(_ characters: String, code: Int, in window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(code)
            )
        )
    }

    private func loaded(_ path: String, in tab: BrowserTab) async {
        tab.addressText = "https://example.test\(path)"
        tab.go()
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
    }

    /// A window with a loaded page, a second loaded page in a group, and a new tab, which is selected.
    private func windowToSearch(in browser: Browser) async throws -> (BrowserWindow, [BrowserTab]) {
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        await loaded("/start", in: first)
        let second = window.openTab(beside: first, selected: false)
        await loaded("/actions", in: second)
        let third = window.openTab(beside: second)
        try #require(window.groupTabs([second.id], name: "Reading", color: .green) != nil)
        try #require(first.title == "First" && second.title == "Ready" && third.title == "New Tab")
        return (window, [first, second, third])
    }

    @Test func tabSearchListsEveryTabFiltersAsTheUserTypesAndShowsTheChosenTabOnReturn() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try await windowToSearch(in: browser)
        let host = try #require(window.window)
        let search = window.tabSearch
        #expect(window.tabStrip.search.isEnabled)

        // The command sits in the Tab menu and opens the panel under the button.
        let command = try #require(
            MenuCommands.mainMenu().main.item(withTitle: "Tab")?.submenu?.item(withTitle: "Search Tabs")
        )
        #expect(command.keyEquivalent == "a" && command.keyEquivalentModifierMask == [.command, .shift])
        #expect(command.action == #selector(BrowserWindow.searchTabs(_:)))
        #expect(window.validateMenuItem(command))
        window.searchTabs(nil)
        let panel = search.panel
        #expect(panel.isShown && panel.mode == .interactive && panel.window.parent === host)
        let button = window.tabStrip.search
        let anchor = host.convertToScreen(button.convert(button.bounds, to: nil))
        let surface = panel.window.convertToScreen(panel.surface.frame)
        #expect(surface.maxX == anchor.maxX && surface.maxY <= anchor.minY)
        #expect(surface.width == TabSearch.width)
        // The field has the keyboard.
        #expect(((panel.window.firstResponder as? NSText)?.delegate as? NSView) === search.field.editor)

        // Every tab is listed in strip order with its host and its group; the selected one is highlighted.
        #expect(search.list.rows.map(\.title) == ["First", "Ready", "New Tab"])
        #expect(search.list.rows.map(\.detail) == ["example.test", "example.test", nil])
        #expect(search.list.rows.map(\.trailing) == [nil, "Reading", nil])
        #expect(search.list.highlightedID == AnyHashable(tabs[2].id))

        // The arrows move through the rows and round the ends, and select nothing by themselves.
        func arrow(_ code: Int) throws {
            let character = code == kVK_UpArrow ? "\u{F700}" : "\u{F701}"
            panel.window.sendEvent(try key(character, code: code, in: panel.window))
        }
        try arrow(kVK_UpArrow)
        #expect(search.list.highlightedID == AnyHashable(tabs[1].id))
        try arrow(kVK_UpArrow)
        #expect(search.list.highlightedID == AnyHashable(tabs[0].id))
        try arrow(kVK_UpArrow)
        #expect(search.list.highlightedID == AnyHashable(tabs[2].id))
        try arrow(kVK_DownArrow)
        #expect(search.list.highlightedID == AnyHashable(tabs[0].id))
        #expect(window.strip.selected == tabs[2].id)

        // Typing narrows the list to the titles and addresses that hold the text.
        func type(_ text: String) throws {
            for character in text {
                panel.window.sendEvent(try key(String(character), code: kVK_ANSI_X, in: panel.window))
            }
        }
        let tall = surface.height
        try type("REA")
        #expect(search.field.text == "REA")
        #expect(search.list.rows.map(\.title) == ["Ready"])
        #expect(search.list.highlightedID == AnyHashable(tabs[1].id))
        #expect(panel.window.convertToScreen(panel.surface.frame).height == tall - 2 * 28)
        #expect(panel.window.convertToScreen(panel.surface.frame).maxY == surface.maxY)
        (panel.window.firstResponder as? NSText)?.selectAll(nil)
        try type("example")
        #expect(search.list.rows.map(\.title) == ["First", "Ready"])
        #expect(search.list.highlightedID == AnyHashable(tabs[0].id))

        try arrow(kVK_DownArrow)
        #expect(search.list.highlightedID == AnyHashable(tabs[1].id))
        #expect(window.strip.selected == tabs[2].id)

        // Return shows the highlighted tab and closes the panel.
        panel.window.sendEvent(try key("\r", code: kVK_Return, in: panel.window))
        #expect(!panel.isShown)
        #expect(window.strip.selected == tabs[1].id)
        #expect(!window.content(of: tabs[1]).isHidden && window.content(of: tabs[2]).isHidden)

        // Text that matches nothing leaves one row that cannot be chosen.
        window.searchTabs(nil)
        #expect(search.field.text.isEmpty && search.list.rows.count == 3)
        #expect(search.list.highlightedID == AnyHashable(tabs[1].id))
        try type("zzz")
        #expect(search.list.rows.map(\.title) == ["No tabs match"])
        #expect(search.list.rows.map(\.isEnabled) == [false] && search.list.highlightedID == nil)
        panel.window.sendEvent(try key("\r", code: kVK_Return, in: panel.window))
        #expect(panel.isShown && window.strip.selected == tabs[1].id)
        // The command closes an open panel.
        window.searchTabs(nil)
        #expect(!panel.isShown)
    }

    @Test func escapeClosesTabSearchAndGivesTheKeyboardBack() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try await windowToSearch(in: browser)
        let host = try #require(window.window)
        func editedField(in window: NSWindow?) -> NSView? {
            (window?.firstResponder as? NSText)?.delegate as? NSView
        }
        let field = try #require(editedField(in: host))
        #expect(field === window.address.keyView)

        // The button opens the panel.
        window.tabStrip.search.performPress()
        let panel = window.tabSearch.panel
        #expect(panel.isShown)
        #expect(editedField(in: panel.window) === window.tabSearch.field.editor)
        panel.window.sendEvent(try key("f", code: kVK_ANSI_F, in: panel.window))
        #expect(window.tabSearch.list.rows.map(\.title) == ["First"])
        panel.window.sendEvent(try key("\u{1B}", code: kVK_Escape, in: panel.window))
        #expect(!panel.isShown)
        #expect(window.strip.selected == tabs[2].id)
        #expect(editedField(in: host) === field)

        // Choosing a tab also gives the keyboard back first, so the tab that is left keeps the
        // address field as its focus and the tab that is shown takes its own.
        window.searchTabs(nil)
        #expect(window.tabSearch.list.rows.count == 3)
        window.tabSearch.list.highlightedID = AnyHashable(tabs[0].id)
        #expect(window.tabSearch.list.activateHighlighted())
        #expect(!panel.isShown && window.strip.selected == tabs[0].id)
        #expect(tabs[2].focus == .address && tabs[0].focus == .page)
        #expect(host.firstResponder === tabs[0].viewport)
    }

    @Test func tabSearchNamesItsFieldItsListAndItsRowsForAutomation() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try await windowToSearch(in: browser)
        window.searchTabs(nil)
        let search = window.tabSearch
        let surface = search.panel.surface
        #expect(seen(surface) == Seen(identifier: "tab-search-panel", role: .group, label: "Search Tabs"))
        #expect(
            children(of: surface).map(seen) == [
                Seen(identifier: "tab-search-field", role: .textField, label: "Search tabs"),
                Seen(identifier: "tab-search-list", role: .list, label: "Tabs"),
            ]
        )
        let rows = children(of: children(of: surface)[1])
        #expect(
            rows.map(seen) == [
                Seen(identifier: "tab-search-row-1", role: .button, label: "First, example.test"),
                Seen(identifier: "tab-search-row-2", role: .button, label: "Ready, example.test, Reading"),
                Seen(identifier: "tab-search-row-3", role: .button, label: "New Tab"),
            ]
        )
        // The highlighted row is the selected child, and rows are numbered as they are listed.
        let list = try #require(children(of: surface)[1] as? NSAccessibilityProtocol)
        #expect(
            (list.accessibilitySelectedChildren() as? [NSObject])?.map { seen($0).identifier } == [
                "tab-search-row-3"
            ]
        )
        search.field.text = "ready"
        // A value set without typing is taken when the field is confirmed through its action.
        #expect(search.field.editor.sendAction(search.field.editor.action, to: search.field.editor.target))
        #expect(!search.panel.isShown && window.strip.selected == tabs[1].id)

        // A row's press shows its tab.
        window.searchTabs(nil)
        let first = try #require(children(of: children(of: surface)[1]).first as? NSAccessibilityProtocol)
        #expect(first.accessibilityIdentifier() == "tab-search-row-1")
        #expect(first.accessibilityPerformPress())
        #expect(!search.panel.isShown && window.strip.selected == tabs[0].id)

        // With many tabs the list scrolls inside a panel of limited height, and every row is
        // still an element.
        for _ in 0..<20 { window.openTab(beside: nil, selected: false) }
        window.searchTabs(nil)
        #expect(search.list.rows.count == 23)
        #expect(children(of: children(of: surface)[1]).count == 23)
        let most = CGFloat(TabSearch.visibleRows) * 28
        #expect(surface.frame.height < most + 80 && search.list.frame.height > most)
        search.panel.dismiss()
    }
}
