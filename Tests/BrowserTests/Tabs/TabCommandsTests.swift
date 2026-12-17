import AppKit
import Testing
import Workspace

@testable import Browser

/// Reload Tab, Duplicate Tab and Close Other Tabs, driven through a tab's menu, the Tab menu and a
/// tab's accessibility actions.
extension ViewportTests {
    private func settle(_ tab: BrowserTab) async {
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
    }

    /// Loads a test page. Pages without a title of their own show the cookies they were sent, so
    /// a page fetched again after another page set a cookie shows a new title.
    private func load(_ path: String, in tab: BrowserTab) async {
        tab.addressText = "https://example.test\(path)"
        tab.go()
        await settle(tab)
    }

    /// A window with `count` tabs on the start page, the first selected.
    private func openWindow(
        withTabs count: Int,
        in browser: Browser
    ) throws -> (BrowserWindow, [BrowserTab]) {
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        var tabs = [first]
        for _ in 1..<count { tabs.append(window.openTab(beside: tabs.last, selected: false)) }
        return (window, tabs)
    }

    /// The item with this title in the menu of a tab.
    private func item(
        _ title: String,
        inMenuOf tab: BrowserTab,
        in window: BrowserWindow
    ) throws -> NSMenuItem {
        try #require(window.tabMenu(for: tab.id).item(withTitle: title))
    }

    /// The item with this title in the Tab menu of the menu bar.
    private func tabMenuItem(_ title: String) throws -> NSMenuItem {
        let menu = try #require(MenuCommands.mainMenu().main.item(withTitle: "Tab")?.submenu)
        return try #require(menu.item(withTitle: title))
    }

    /// Chooses an item as AppKit does: only an enabled item sends its action. An item without a
    /// target goes to the window, as the responder chain takes it there.
    @discardableResult
    private func choose(_ item: NSMenuItem, in window: BrowserWindow) -> Bool {
        guard window.validateMenuItem(item), let action = item.action else { return false }
        return NSApplication.shared.sendAction(action, to: item.target ?? window, from: item)
    }

    @Test func reloadTabLoadsThatTabAgainAndLeavesTheSelectionAlone() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let loose = browser.openTab()
        let window = try #require(loose.host as? BrowserWindow)
        await load("/next", in: loose)
        let grouped = window.openTab(beside: loose)
        await load("/next", in: grouped)
        window.groupTabs([grouped.id], name: "Reading", color: .blue)
        let setter = window.openTab(beside: loose, selected: false)
        await load("/start", in: setter)
        #expect([loose.title, grouped.title] == ["missing", "missing"])
        #expect(window.strip.selected == grouped.id)

        // The Tab menu reloads the selected tab, here a grouped one, and no other.
        #expect(choose(try tabMenuItem("Reload Tab"), in: window))
        await settle(grouped)
        #expect(grouped.title == "session=shared")
        #expect(loose.title == "missing")

        // A tab's menu reloads that tab, in the background.
        #expect(choose(try item("Reload Tab", inMenuOf: loose, in: window), in: window))
        #expect(loose.load == .loading)
        #expect(window.strip.selected == grouped.id)
        await settle(loose)
        #expect(loose.title == "session=shared")
        #expect(loose.current?.path == "/next")
        #expect(loose.viewport.isHidden && !grouped.viewport.isHidden)
        #expect(window.strip.selected == grouped.id)

        // An internal page in the background shows itself again, which drops the draft address.
        let page = window.openTab(beside: loose, selected: false)
        page.addressText = "draft"
        #expect(choose(try item("Reload Tab", inMenuOf: page, in: window), in: window))
        #expect(page.page == .start)
        #expect(page.addressText.isEmpty)
        #expect(!page.canGoBack)
        #expect(window.strip.selected == grouped.id)
        #expect(window.address.text == "https://example.test/next")
    }

    @Test(arguments: [true, false])
    func newTabUsesTheBackgroundOpenerAndTheGroupPreference(sameGroup: Bool) throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        browser.profile.settings.update { $0.newTabOpensInSameGroup = sameGroup }
        let (window, tabs) = try openWindow(withTabs: 3, in: browser)
        let group = try #require(window.groupTabs([tabs[1].id], name: "Reading", color: .blue))
        #expect(window.selectedTab === tabs[0])

        #expect(choose(try item("New Tab", inMenuOf: tabs[1], in: window), in: window))
        let opened = try #require(window.selectedTab)
        try #require(window.strip.tabs.count == 4)
        let entry = window.strip.tabs[sameGroup ? 2 : 3]
        #expect(entry.id == opened.id)
        #expect(entry.group == (sameGroup ? group : nil))
    }

    @Test(arguments: [true, false])
    func duplicateTabOpensASelectedCopyRightAfterTheTabInItsGroup(sameGroup: Bool) async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        browser.profile.settings.update { $0.newTabOpensInSameGroup = sameGroup }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        #expect(window.tabStripPreferences.newTabOpensInSameGroup == sameGroup)
        await load("/start", in: first)
        let second = window.openTab(beside: first, selected: false)
        await load("/next", in: second)
        let group = try #require(window.groupTabs([first.id, second.id], name: "Reading", color: .blue))
        #expect(window.strip.selected == first.id)

        // The selected tab's copy goes between it and the next tab of its group, whatever the
        // setting for new tabs says.
        #expect(choose(try item("Duplicate Tab", inMenuOf: first, in: window), in: window))
        let copy = try #require(window.selectedTab)
        #expect(copy !== first)
        #expect(window.strip.tabs.map(\.id) == [first.id, copy.id, second.id])
        #expect(window.strip.tabs.map(\.group) == [group, group, group])
        #expect(window.tabStrip.tabIDs == window.strip.tabs.map(\.id))
        await settle(copy)
        #expect(copy.current == first.current)
        #expect(copy.title == "First")
        #expect(copy.page == nil)
        // The copy's history starts at the address.
        #expect(first.canGoBack && !copy.canGoBack)
        #expect(!copy.viewport.isHidden && first.viewport.isHidden)

        // A background tab's copy is selected too, at the end of the group when the tab ends it.
        #expect(choose(try item("Duplicate Tab", inMenuOf: second, in: window), in: window))
        let other = try #require(window.selectedTab)
        #expect(window.strip.tabs.map(\.id) == [first.id, copy.id, second.id, other.id])
        #expect(window.strip.tabs.map(\.group) == [group, group, group, group])
        await settle(other)
        #expect(other.current == second.current)
        #expect(other.title == "session=shared")

        // The Tab menu duplicates the selected tab; a loose tab's copy stays loose.
        let loose = window.openTab()
        #expect(choose(try tabMenuItem("Duplicate Tab"), in: window))
        let last = try #require(window.selectedTab)
        #expect(Array(window.strip.tabs.map(\.id).suffix(2)) == [loose.id, last.id])
        #expect(window.strip.tabs.last?.group == nil)
        #expect(window.strip.tabs.count == 6)
    }

    @Test func duplicateTabCopiesAnInternalPage() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        first.show(.settings(.tabs))
        #expect(first.canGoBack)

        #expect(choose(try tabMenuItem("Duplicate Tab"), in: window))
        let copy = try #require(window.selectedTab)
        #expect(window.strip.tabs.map(\.id) == [first.id, copy.id])
        #expect(copy.page == .settings(.tabs))
        #expect(copy.current == first.current)
        #expect(copy.title == "Settings")
        #expect(!copy.canGoBack)
        #expect(!window.content(of: copy).isHidden && window.content(of: first).isHidden)
        #expect(window.address.text == "about:settings/tabs")

        // A tab that has shown nothing yet is copied as a new tab.
        let empty = window.openTab(beside: copy, selected: false, showing: nil)
        #expect(empty.current == nil)
        #expect(choose(try item("Duplicate Tab", inMenuOf: empty, in: window), in: window))
        let fresh = try #require(window.selectedTab)
        #expect(window.strip.tabs.map(\.id) == [first.id, copy.id, empty.id, fresh.id])
        #expect(fresh.page == .start)
        #expect(window.address.text.isEmpty)
    }

    @Test(arguments: [false, true])
    func closeOtherTabsKeepsOneTabThePinnedOnesAndOnlyTheGroupItIsIn(fromTabMenu: Bool) throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try openWindow(withTabs: 6, in: browser)
        let pinned = tabs[0]
        #expect(window.run(.pin, on: pinned))
        let kept = try #require(window.groupTabs([tabs[1].id, tabs[2].id], name: "Reading", color: .blue))
        let hidden = try #require(window.groupTabs([tabs[3].id, tabs[4].id], name: "Later", color: .green))
        #expect(window.toggleGroup(hidden))
        window.select(tabs[5])
        let keep = tabs[2]

        if fromTabMenu {
            window.select(keep)
            #expect(choose(try tabMenuItem("Close Other Tabs"), in: window))
        } else {
            #expect(choose(try item("Close Other Tabs", inMenuOf: keep, in: window), in: window))
        }
        // The tabs of the collapsed group close with the rest, and the groups left empty go. The
        // pinned tab stays.
        #expect(window.strip.tabs.map(\.id) == [pinned.id, keep.id])
        #expect(window.strip.groups.map(\.id) == [kept])
        #expect(window.strip.groups.first?.isCollapsed == false)
        #expect(window.strip.selected == keep.id)
        #expect(browser.tabs == [pinned, keep])
        #expect(browser.windows.count == 1)
        #expect(
            tabs.filter { $0 !== keep && $0 !== pinned }.allSatisfy {
                $0.host == nil && $0.viewport.superview == nil
            }
        )
        #expect(!window.content(of: keep).isHidden)
        #expect(window.tabStrip.tabIDs == [pinned.id, keep.id])
        #expect(window.tabStrip.chip(for: hidden) == nil)
        #expect(window.tabStrip.chip(for: kept) != nil)

        // With only a pinned tab besides there is nothing else to close, from either menu. The
        // pinned tab's own menu can still close the kept tab, which is not pinned.
        #expect(!window.validateMenuItem(try item("Close Other Tabs", inMenuOf: keep, in: window)))
        #expect(!window.validateMenuItem(try tabMenuItem("Close Other Tabs")))
        window.closeOtherTabs(nil)
        #expect(browser.tabs == [pinned, keep])
        #expect(window.validateMenuItem(try item("Close Other Tabs", inMenuOf: pinned, in: window)))
        #expect(window.window?.isVisible == true)
    }

    @Test func pinTabMovesATabToThePinnedTabsAndUnpinTabPutsItRightAfterThem() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try openWindow(withTabs: 4, in: browser)
        let ids = tabs.map(\.id)
        tabs[3].show(.settings(.tabs))
        let later = try #require(window.groupTabs([ids[1]], name: "Later", color: .green))
        let reading = try #require(window.groupTabs([ids[2], ids[3]], name: "Reading", color: .blue))
        let strip = window.tabStrip

        // A tab's menu pins that tab: it leaves its group for the end of the pinned tabs, where it
        // is drawn as its mark alone, and the selection stays where it was.
        #expect(choose(try item("Pin Tab", inMenuOf: tabs[3], in: window), in: window))
        #expect(window.strip.tabs.map(\.id) == [ids[3], ids[0], ids[1], ids[2]])
        #expect(window.strip.runs.first == .pinned([ids[3]]))
        #expect(window.strip.groups.map(\.id) == [later, reading])
        #expect(window.strip.selected == ids[0])
        let mark = try #require(strip.frame(of: ids[3]))
        #expect(mark.minX == 0 && mark.width == 34)
        #expect(strip.frame(of: ids[0])?.minX == mark.maxX + 8)
        #expect(strip.item(for: ids[3])?.isPinned == true)

        // The tab's Pin action pins another after it, and the group it leaves empty goes.
        let pin = strip.item(for: ids[2])?.accessibilityCustomActions()?.first { $0.name == "Pin" }
        #expect(try #require(pin).handler?() == true)
        #expect(window.strip.tabs.map(\.id) == [ids[3], ids[2], ids[0], ids[1]])
        #expect(window.strip.groups.map(\.id) == [later])
        #expect(strip.frame(of: ids[2])?.minX == mark.maxX + 2)

        // Automation meets the pinned tabs first, under their titles and told they are pinned,
        // and each offers Unpin where the others offer Pin.
        let elements = children(of: strip)
        #expect(
            elements.map { seen($0).identifier } == [
                "tab-1", "tab-2", "tab-3", "tab-group-1", "new-tab", "tab-search",
            ]
        )
        #expect(seen(elements[0]) == Seen(identifier: "tab-1", role: .radioButton, label: "Settings"))
        #expect(elements.prefix(3).map { ($0 as? NSView)?.accessibilityHelp() } == ["Pinned", "Pinned", nil])
        #expect(
            (elements[0] as? NSView)?.accessibilityCustomActions()?.map(\.name) == [
                "Close", "Move Left", "Move Right", "Reload", "Duplicate", "Unpin", "Close Others",
            ]
        )

        // A pinned tab's menu offers Unpin Tab, and shows the group items disabled.
        let menu = window.tabMenu(for: ids[2])
        #expect(
            menu.items.map(\.title) == [
                "New Tab", "", "Reload Tab", "Duplicate Tab", "Unpin Tab", "", "Add to New Group",
                "Add to Group", "Move Tab to New Window", "", "Close Tab", "Close Other Tabs",
            ]
        )
        menu.update()
        #expect(
            menu.items.filter { !$0.isSeparatorItem && !$0.isEnabled }.map(\.title) == [
                "Add to New Group", "Add to Group",
            ]
        )
        #expect(window.tabMenu(for: ids[0]).item(withTitle: "Add to Group")?.submenu != nil)

        // The Tab menu names what it will do to the selected tab. A pinned tab joins no group.
        let command = try tabMenuItem("Pin Tab")
        #expect(window.validateMenuItem(command) && command.title == "Pin Tab")
        #expect(window.validateMenuItem(try tabMenuItem("New Tab Group")))
        window.select(tabs[3])
        #expect(window.validateMenuItem(command) && command.title == "Unpin Tab")
        #expect(!window.validateMenuItem(try tabMenuItem("New Tab Group")))
        #expect(window.groupTabs([ids[3]]) == nil)

        // Unpinning puts the tab first after the pinned tabs, outside every group.
        #expect(choose(command, in: window))
        #expect(window.strip.tabs.map(\.id) == [ids[2], ids[3], ids[0], ids[1]])
        #expect(window.strip.runs.first == .pinned([ids[2]]))
        #expect(window.strip.tabs.map(\.group) == [nil, nil, nil, later])
        #expect(strip.frame(of: ids[3])?.width ?? 0 > 34)
        #expect(strip.item(for: ids[3])?.accessibilityHelp() == nil)
        #expect(strip.item(for: ids[3])?.accessibilityCustomActions()?.contains { $0.name == "Pin" } == true)
        #expect(window.validateMenuItem(command) && command.title == "Pin Tab")

        // Close Tab still closes a pinned tab.
        #expect(choose(try item("Close Tab", inMenuOf: tabs[2], in: window), in: window))
        #expect(window.strip.tabs.map(\.id) == [ids[3], ids[0], ids[1]])
        #expect(window.strip.runs.first == .loose([ids[3], ids[0]]))
    }

    @Test func aTabsMenuFollowsTheKitAndTheTabMenuCarriesTheSameCommands() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tabs) = try openWindow(withTabs: 3, in: browser)
        window.groupTabs([tabs[0].id], name: "Reading", color: .blue)
        window.groupTabs([tabs[1].id], name: "Later", color: .green)

        let menu = window.tabMenu(for: tabs[0].id)
        #expect(
            menu.items.map(\.title) == [
                "New Tab", "", "Reload Tab", "Duplicate Tab", "Pin Tab", "", "Add to New Group",
                "Add to Group", "Remove from Group", "Move Tab to New Window", "", "Close Tab",
                "Close Other Tabs",
            ]
        )
        #expect(menu.items.indices.filter { menu.items[$0].isSeparatorItem } == [1, 5, 10])
        for title in ["Reload Tab", "Duplicate Tab", "Pin Tab", "Close Other Tabs"] {
            let item = try #require(menu.item(withTitle: title))
            #expect(item.target === window)
            #expect(item.representedObject as? BrowserTab === tabs[0])
            #expect(item.keyEquivalent.isEmpty)
            #expect(window.validateMenuItem(item))
        }

        // The Tab menu opens with the same commands for the selected tab. None has a key: Reload
        // keeps Command-R.
        let main = MenuCommands.mainMenu().main
        let tab = try #require(main.item(withTitle: "Tab")?.submenu)
        #expect(
            tab.items.prefix(5).map(\.title) == [
                "Reload Tab", "Duplicate Tab", "Pin Tab", "Close Other Tabs", "",
            ]
        )
        #expect(tab.items.prefix(4).allSatisfy { $0.keyEquivalent.isEmpty })
        #expect(main.item(withTitle: "Go")?.submenu?.item(withTitle: "Reload")?.keyEquivalent == "r")
        for command in BrowserWindow.tabCommands {
            guard let action = command.action else { continue }
            #expect(BrowserWindow.instancesRespond(to: action), "\(action)")
            #expect(!NSWindow.instancesRespond(to: action), "\(action)")
            #expect(!NSTextView.instancesRespond(to: action), "\(action)")
        }

        // A tab that has shown nothing yet has nothing to reload, whatever the selected tab has.
        let empty = window.openTab(beside: tabs[2], selected: false, showing: nil)
        #expect(!window.validateMenuItem(try item("Reload Tab", inMenuOf: empty, in: window)))
        #expect(window.validateMenuItem(try item("Duplicate Tab", inMenuOf: empty, in: window)))
        #expect(window.validateMenuItem(try tabMenuItem("Reload Tab")))
        window.select(empty)
        #expect(!window.validateMenuItem(try tabMenuItem("Reload Tab")))
        #expect(window.validateMenuItem(try tabMenuItem("Duplicate Tab")))
    }

    @Test func aTabsAccessibilityActionsRunItsCommands() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let loose = browser.openTab()
        let window = try #require(loose.host as? BrowserWindow)
        await load("/next", in: loose)
        let grouped = window.openTab(beside: loose, selected: false)
        await load("/next", in: grouped)
        let group = try #require(window.groupTabs([grouped.id], name: "Reading", color: .blue))
        let front = window.openTab()
        await load("/start", in: front)

        let strip = window.tabStrip
        #expect(
            children(of: strip).map { seen($0).identifier } == [
                "tab-1", "tab-group-1", "tab-3", "new-tab", "tab-search",
            ]
        )
        let element = try #require(children(of: children(of: strip)[1]).first)
        #expect(seen(element) == Seen(identifier: "tab-2", role: .radioButton, label: "missing"))
        func action(_ name: String, on element: NSObject) throws -> NSAccessibilityCustomAction {
            let actions = (element as? NSView)?.accessibilityCustomActions() ?? []
            #expect(
                actions.map(\.name) == [
                    "Close", "Move Left", "Move Right", "Reload", "Duplicate", "Pin", "Close Others",
                ]
            )
            return try #require(actions.first { $0.name == name })
        }

        // Reload: the grouped tab loads again, in the background.
        #expect(try action("Reload", on: element).handler?() == true)
        #expect(grouped.load == .loading)
        #expect(window.strip.selected == front.id)
        await settle(grouped)
        #expect(grouped.title == "session=shared")
        #expect(seen(element).label == "session=shared")
        #expect(loose.title == "missing")

        // Duplicate: the copy joins the group right after the tab, and is selected.
        #expect(try action("Duplicate", on: element).handler?() == true)
        let copy = try #require(window.selectedTab)
        #expect(window.strip.tabs.map(\.id) == [loose.id, grouped.id, copy.id, front.id])
        #expect(window.strip.tabs.map(\.group) == [nil, group, group, nil])
        #expect(children(of: children(of: strip)[1]).map { seen($0).identifier } == ["tab-2", "tab-3"])
        await settle(copy)
        #expect(copy.current == grouped.current)

        // Close Others: only the first tab is left, and the tree follows.
        let first = try #require(children(of: strip).first)
        #expect(try action("Close Others", on: first).handler?() == true)
        #expect(window.strip.tabs.map(\.id) == [loose.id])
        #expect(window.strip.groups.isEmpty)
        #expect(
            children(of: strip).map(seen) == [
                Seen(identifier: "tab-1", role: .radioButton, label: "missing"),
                Seen(identifier: "new-tab", role: .button, label: "New Tab"),
                Seen(identifier: "tab-search", role: .button, label: "Search Tabs"),
            ]
        )
        // With one tab there is nothing else to close, and the action says so.
        #expect(try action("Close Others", on: first).handler?() == false)
        #expect(browser.tabs == [loose])
        #expect(try action("Reload", on: first).handler?() == true)
    }
}
