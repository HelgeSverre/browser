import AppKit
import Interface
import Profile
import Testing
import Workspace

@testable import Browser

/// Moving bookmarks between folders from their menus, and control-clicks that open the same menus as
/// right clicks, in the same series as the other AppKit cases.
extension ViewportTests {
    /// The bookmarks of a test, by title.
    private struct Folders {
        let ids: [String: BookmarkID]

        subscript(title: String) -> BookmarkID { ids[title]! }
    }

    /// A bar of a link, a folder holding a link and a folder of one link, and another link; the other
    /// root holds a folder of one link.
    private func windowWithFolders(in browser: Browser) throws -> (window: BrowserWindow, ids: Folders) {
        var ids: [String: BookmarkID] = [:]
        try browser.profile.bookmarks.update { tree in
            func add(_ node: Bookmark, to parent: BookmarkID) throws {
                ids[node.title] = node.id
                try tree.add(node, to: parent, at: nil)
            }
            func link(_ title: String) throws -> Bookmark {
                Bookmark(
                    title: title,
                    url: try #require(URL(string: "https://example.org/\(title.lowercased())"))
                )
            }
            try add(try link("Alpha"), to: tree.bar)
            try add(Bookmark(folder: "Reading"), to: tree.bar)
            try add(try link("Gamma"), to: try #require(ids["Reading"]))
            try add(Bookmark(folder: "Work"), to: try #require(ids["Reading"]))
            try add(try link("Epsilon"), to: try #require(ids["Work"]))
            try add(try link("Beta"), to: tree.bar)
            try add(Bookmark(folder: "Archive"), to: tree.other)
            try add(try link("Delta"), to: try #require(ids["Archive"]))
        }
        let window = try #require(browser.openTab().host as? BrowserWindow)
        return (window, Folders(ids: ids))
    }

    private func titles(in folder: BookmarkID, of browser: Browser) -> [String] {
        browser.profile.bookmarks.value.children(of: folder).map(\.title)
    }

    /// The "Move to" submenu of a bookmark's menu.
    private func moveTargets(of id: BookmarkID, in window: BrowserWindow) throws -> NSMenu {
        let entry = window.bookmarks.menu(for: id).items.first { $0.title == "Move to" }
        return try #require(entry?.submenu, "No Move to")
    }

    /// One line per target: indented by depth, with a mark on the checked one and on those that
    /// cannot be chosen.
    private func summary(_ targets: NSMenu) -> [String] {
        targets.items.map { item in
            let enabled = (item.target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
            return String(repeating: "  ", count: item.indentationLevel) + item.title
                + (item.state == .on ? " ✓" : "") + (enabled ? "" : " (off)")
        }
    }

    /// Choose a target of a bookmark's "Move to". It fails when the target is missing or disabled.
    private func move(_ id: BookmarkID, to title: String, in window: BrowserWindow) throws {
        let target = try #require(try moveTargets(of: id, in: window).items.first { $0.title == title })
        let validation = try #require(target.target as? NSMenuItemValidation)
        try #require(validation.validateMenuItem(target), "\(title) cannot be chosen")
        #expect(NSApp.sendAction(try #require(target.action), to: target.target, from: target))
    }

    // MARK: Move to

    @Test func moveToListsEveryFolderButTheBookmarksOwnAndChecksItsFolder() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, ids) = try windowWithFolders(in: browser)

        // A link and a folder offer it after Move Up and Move Down; a root does not.
        #expect(
            window.bookmarks.menu(for: ids["Alpha"]).items.map(\.title) == [
                "Open", "Open in New Tab", "", "Edit…", "Delete", "", "Move Up", "Move Down", "Move to", "",
                "New Folder…",
            ]
        )
        #expect(window.bookmarks.menu(for: ids["Reading"]).items.contains { $0.title == "Move to" })
        #expect(
            window.bookmarks.menu(for: browser.profile.bookmarks.value.other).items.map(\.title) == [
                "New Folder…"
            ]
        )

        // A link in the bar: both roots and every folder, nested by depth, its own folder checked.
        #expect(
            summary(try moveTargets(of: ids["Alpha"], in: window)) == [
                "Bookmarks bar ✓ (off)", "  Reading", "    Work", "Other bookmarks", "  Archive",
            ]
        )
        // A link in a nested folder: that folder is the checked one.
        #expect(
            summary(try moveTargets(of: ids["Epsilon"], in: window)) == [
                "Bookmarks bar", "  Reading", "    Work ✓ (off)", "Other bookmarks", "  Archive",
            ]
        )
        // A folder leaves out itself and everything in it.
        #expect(
            summary(try moveTargets(of: ids["Reading"], in: window)) == [
                "Bookmarks bar ✓ (off)", "Other bookmarks", "  Archive",
            ]
        )
        #expect(
            summary(try moveTargets(of: ids["Work"], in: window)) == [
                "Bookmarks bar", "  Reading ✓ (off)", "Other bookmarks", "  Archive",
            ]
        )

        // The menu bar lists it with each bookmark's commands under Manage Bookmarks.
        func submenu(_ title: String, in items: [NSMenuItem]) -> [NSMenuItem] {
            items.first { $0.title == title }?.submenu?.items ?? []
        }
        let manage = submenu("Manage Bookmarks", in: window.bookmarks.treeItems())
        let work = submenu("Work", in: submenu("Reading", in: submenu("Bookmarks Bar", in: manage)))
        let targets = try #require(work.first { $0.title == "Move to" }?.submenu)
        #expect(summary(targets) == summary(try moveTargets(of: ids["Work"], in: window)))
        // A row of a folder's list offers the same menu as the bookmark's item.
        let row = try #require(window.bookmarks.bar.menuForRow(ids["Gamma"]))
        #expect(row.items.map(\.title) == window.bookmarks.menu(for: ids["Gamma"]).items.map(\.title))
    }

    @Test func choosingAFolderMovesTheBookmarkToItsEndAndTheBarAndPanelFollow() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, ids) = try windowWithFolders(in: browser)
        let store = browser.profile.bookmarks
        let bar = window.bookmarks.bar
        let panel = window.bookmarks.panel
        func shown() -> [String] { panel.tree.rows.map(\.node.title) }
        #expect(shown() == ["Alpha", "Reading", "Beta", "Other bookmarks"])

        // A link goes to the end of a nested folder, which the panel opens to show it.
        try move(ids["Alpha"], to: "Work", in: window)
        #expect(titles(in: ids["Work"], of: browser) == ["Epsilon", "Alpha"])
        #expect(bar.items.map(\.view.title) == ["Reading", "Beta"])
        #expect(shown() == ["Reading", "Gamma", "Work", "Epsilon", "Alpha", "Beta", "Other bookmarks"])

        // Back to the bar, at its end.
        try move(ids["Alpha"], to: "Bookmarks bar", in: window)
        #expect(bar.items.map(\.view.title) == ["Reading", "Beta", "Alpha"])
        #expect(titles(in: ids["Work"], of: browser) == ["Epsilon"])

        // A folder moves with everything in it, and the bar's Other bookmarks keeps showing.
        try move(ids["Reading"], to: "Other bookmarks", in: window)
        #expect(titles(in: store.value.other, of: browser) == ["Archive", "Reading"])
        #expect(titles(in: ids["Reading"], of: browser) == ["Gamma", "Work"])
        #expect(titles(in: ids["Work"], of: browser) == ["Epsilon"])
        #expect(bar.items.map(\.view.title) == ["Beta", "Alpha"])
        #expect(!bar.other.isHidden)
        #expect(
            shown() == ["Beta", "Alpha", "Other bookmarks", "Archive", "Reading", "Gamma", "Work", "Epsilon"]
        )

        // Its own folder and its own subtree are refused, and change nothing.
        let before = store.value
        window.bookmarks.move(ids["Reading"], to: ids["Work"])
        window.bookmarks.move(ids["Reading"], to: ids["Reading"])
        window.bookmarks.move(ids["Beta"], to: store.value.bar)
        window.bookmarks.move(store.value.bar, to: ids["Archive"])
        #expect(store.value == before)
    }

    // MARK: Control-click

    @Test func aControlClickOnABarItemOrAPanelRowAsksForTheSameMenuAsARightClick() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, ids) = try windowWithFolders(in: browser)
        let host = try #require(window.window as? ChromeWindow)
        let bar = window.bookmarks.bar
        var asked: [BookmarkID?] = []
        bar.onContextMenu = { id, event in
            #expect(event.window === host)
            asked.append(id)
        }

        // On a link and on a folder the window hands both clicks to the bar, which names the item
        // under the pointer; the item's button never sees a press.
        for title in ["Beta", "Reading"] {
            let item = try #require(bar.item(for: ids[title]))
            let center = NSPoint(x: item.bounds.midX, y: item.bounds.midY)
            host.sendEvent(try mouseEvent(.leftMouseDown, in: item, at: center, modifiers: .control))
            host.sendEvent(try mouseEvent(.rightMouseDown, in: item, at: center))
            #expect(!item.button.interaction.contains(.pressed))
        }
        #expect(asked == [ids["Beta"], ids["Beta"], ids["Reading"], ids["Reading"]])
        #expect(!bar.folders.isOpen)
        // On the bar's empty space both ask for the bar's own menu.
        asked = []
        let empty = NSPoint(x: bar.bounds.maxX - 200, y: bar.bounds.midY)
        host.sendEvent(try mouseEvent(.leftMouseDown, in: bar, at: empty, modifiers: .control))
        host.sendEvent(try mouseEvent(.rightMouseDown, in: bar, at: empty))
        #expect(asked == [nil, nil])
        // A control-click over the page is left to the page.
        asked = []
        let page = try #require(window.selectedTab?.viewport)
        host.sendEvent(
            try mouseEvent(.leftMouseDown, in: page, at: NSPoint(x: 40, y: 40), modifiers: .control)
        )
        #expect(asked.isEmpty)

        // The side panel: the row under the pointer, which it selects, on a row of the tree.
        browser.profile.settings.update { $0.bookmarksPosition = .side }
        let panel = window.bookmarks.panel
        try #require(panel.window === host)
        var rows: [BookmarkID?] = []
        panel.onContextMenu = { id, _ in rows.append(id) }
        let shown = window.selectedTab?.current
        for (title, event) in [("Beta", NSEvent.EventType.leftMouseDown), ("Alpha", .rightMouseDown)] {
            let frame = try #require(panel.rowFrame(for: ids[title]))
            let center = NSPoint(x: frame.midX, y: frame.midY)
            host.sendEvent(
                try mouseEvent(
                    event,
                    in: panel.tree,
                    at: center,
                    modifiers: event == .leftMouseDown ? .control : []
                )
            )
            #expect(panel.selected == ids[title])
        }
        #expect(rows == [ids["Beta"], ids["Alpha"]])
        // The control-click did not activate the row's link.
        #expect(window.selectedTab?.current == shown && browser.tabs.count == 1)
    }

    @Test func aControlClickOnATabOrAGroupChipAsksForTheSameMenuAsARightClick() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first, selected: false)
        let third = window.openTab(beside: second, selected: false)
        let group = try #require(window.groupTabs([third.id], name: "Reading", color: .green))
        let host = try #require(window.window as? ChromeWindow)
        let strip = window.tabStrip
        var tabs: [TabID?] = []
        var groups: [GroupID] = []
        strip.onContextMenu = { id, event in
            #expect(event?.window === host)
            tabs.append(id)
        }
        strip.onGroupMenu = { id, event in
            #expect(event != nil)
            groups.append(id)
        }

        // A tab that is not selected stays unselected: the click is no press.
        let frame = try #require(strip.frame(of: second.id))
        let tab = CGPoint(x: frame.midX, y: frame.midY)
        host.sendEvent(try mouseEvent(.leftMouseDown, in: strip, at: tab, modifiers: .control))
        host.sendEvent(try mouseEvent(.rightMouseDown, in: strip, at: tab))
        #expect(tabs == [second.id, second.id])
        #expect(window.strip.selected == first.id)

        // A chip asks for its group's menu and stays open.
        let chip = try #require(strip.arrangement.groups.first?.chip)
        let center = CGPoint(x: chip.midX, y: chip.midY)
        host.sendEvent(try mouseEvent(.leftMouseDown, in: strip, at: center, modifiers: .control))
        host.sendEvent(try mouseEvent(.rightMouseDown, in: strip, at: center))
        #expect(groups == [group, group])
        #expect(window.strip.groups.first?.isCollapsed == false)

        // The new tab button belongs to the strip's own menu, as a right click on it does.
        tabs = []
        let button = strip.newTab.convert(
            NSPoint(x: strip.newTab.bounds.midX, y: strip.newTab.bounds.midY),
            to: strip
        )
        host.sendEvent(try mouseEvent(.leftMouseDown, in: strip, at: button, modifiers: .control))
        host.sendEvent(try mouseEvent(.rightMouseDown, in: strip, at: button))
        #expect(tabs == [nil, nil])
        #expect(browser.tabs.count == 3)
    }

    @Test func aRowOfAFolderListOpensTheSameMenuForAControlClickAsForARightClick() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer { KitMenu.dismiss() }
        let (window, ids) = try windowWithFolders(in: browser)
        let bar = window.bookmarks.bar
        let folder = try #require(bar.item(for: ids["Reading"]))
        #expect(folder.accessibilityPerformPress())
        let level = try #require(bar.folders.levels.first)
        defer { bar.folders.close() }
        let row = try #require(level.list.frame(ofRow: ids["Gamma"]))
        let center = NSPoint(x: row.midX, y: row.midY)
        let expected = window.bookmarks.menu(for: ids["Gamma"]).items.map(\.title)

        // The list is a kit view in a panel window of its own, which the main window's routing of
        // these clicks does not reach. The list takes both itself and opens the row's menu.
        func shownTitles() throws -> [String] {
            try #require(KitMenu.shown).elements.map { element in
                if case .item(let item) = element { item.title } else { "" }
            }
        }
        level.list.mouseDown(
            with: try mouseEvent(.leftMouseDown, in: level.list, at: center, modifiers: .control)
        )
        let first = try #require(KitMenu.shown)
        #expect(try shownTitles() == expected)
        level.list.rightMouseDown(with: try mouseEvent(.rightMouseDown, in: level.list, at: center))
        #expect(!first.isShown && KitMenu.shown !== first)
        #expect(try shownTitles() == expected)
        // Neither click was a press on the row, and the list is still open under the menu.
        #expect(browser.tabs.count == 1 && bar.folders.isOpen)
    }
}
