import AppKit
import Interface
import Networking
import Profile
import Testing
import Workspace

@testable import Browser

@Suite("Bookmarks bar layout")
struct BookmarksBarLayoutTests {
    @Test(arguments: [
        // Three items of 60 with two gaps of 2 need 184.
        (184, 3), (183, 2),
        // Two items, their gaps and a 24 point button need 148.
        (148, 2), (147, 1), (86, 1), (85, 0), (0, 0),
    ])
    func itemsThatDoNotFitGiveWayToTheOverflowButton(available: CGFloat, shown: Int) {
        let count = BookmarksBarLayout.visibleCount(
            widths: [60, 60, 60],
            available: available,
            overflowWidth: 24
        )
        #expect(count == shown)
    }

    @Test func anEmptyBarAndUnevenWidthsSplitByTheSameRule() {
        #expect(BookmarksBarLayout.visibleCount(widths: [], available: 0, overflowWidth: 24) == 0)
        // 100 + 2 + 24 fits in 130, and the next item of 20 would need 148.
        #expect(
            BookmarksBarLayout.visibleCount(widths: [100, 20, 40], available: 130, overflowWidth: 24) == 1
        )
        #expect(
            BookmarksBarLayout.visibleCount(widths: [100, 20, 40], available: 148, overflowWidth: 24) == 2
        )
        #expect(
            BookmarksBarLayout.visibleCount(widths: [100, 20, 40], available: 164, overflowWidth: 24) == 3
        )
    }

    @Test func itemsSitAboveTheTopBarsPaddingAndUnderTheBottomBarsRule() {
        // 24 point items: centred in the 28 points above the padding, and in the 33 below the rule.
        #expect(BookmarksBarLayout.itemY(edge: .top, height: ChromeLayout.topBarHeight) == 2)
        #expect(BookmarksBarLayout.itemY(edge: .bottom, height: ChromeLayout.bottomBarHeight) == 6)
    }

    @Test func aLinkKeepsItsHueForItsHostAndIsNamedAfterItsAddressWithoutATitle() throws {
        let first = try #require(URL(string: "https://example.org/a"))
        let second = try #require(URL(string: "https://EXAMPLE.org/b?c"))
        #expect(BookmarkLook.hue(for: first) == BookmarkLook.hue(for: second))
        let hosts = (1...40).compactMap { URL(string: "https://host\($0).example/") }
        #expect(Set(hosts.map(BookmarkLook.hue)).count == Hue.allCases.count)
        #expect(BookmarkLook.title(of: Bookmark(title: "", url: first)) == "example.org")
        #expect(BookmarkLook.title(of: Bookmark(title: "Notes", url: first)) == "Notes")
        #expect(BookmarkLook.leading(of: Bookmark(folder: "Work")) == .icon(.folder))
    }

    @Test func aLinkChosenWithCommandHeldOpensInANewTab() throws {
        let cases: [(NSEvent.ModifierFlags, Bool)] = [
            (.command, true), ([.command, .shift], true), (.shift, false), ([], false),
        ]
        for (modifiers, newTab) in cases {
            let event = try #require(
                NSEvent.mouseEvent(
                    with: .leftMouseUp,
                    location: .zero,
                    modifierFlags: modifiers,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    eventNumber: 1,
                    clickCount: 1,
                    pressure: 0
                )
            )
            #expect(BookmarkLook.opensNewTab(event) == newTab)
        }
        #expect(!BookmarkLook.opensNewTab(nil))
    }
}

/// A tree for the drop rules. The bar holds a link, a folder and a link; the folder holds a link and
/// a folder of one link; the other root holds one link.
struct DropTree {
    var tree = BookmarkTree()
    private var ids: [String: BookmarkID] = [:]

    init() throws {
        ids = ["bar": tree.bar, "other": tree.other]
        try add("First", to: "bar")
        try add("Folder", to: "bar", isFolder: true)
        try add("Inner", to: "Folder")
        try add("Nested", to: "Folder", isFolder: true)
        try add("Deep", to: "Nested")
        try add("Last", to: "bar")
        try add("Later", to: "other")
    }

    private mutating func add(_ title: String, to parent: String, isFolder: Bool = false) throws {
        let url = try #require(URL(string: "https://example.com/\(title)"))
        let node = isFolder ? Bookmark(folder: title) : Bookmark(title: title, url: url)
        ids[title] = node.id
        try tree.add(node, to: self[parent], at: nil)
    }

    subscript(name: String) -> BookmarkID { ids[name]! }
}

/// A place a piece is held at, and where the drop rules must put it.
struct Landing: Sendable, CustomTestStringConvertible {
    var x: CGFloat = 200
    var y: CGFloat = 0
    /// The bookmark that is moved; nil for a link that is new to the tree.
    var dragging: String?
    /// The folder that takes the piece; nil where the piece cannot go.
    var folder: String?
    var index = 0
    /// The centre of the line that marks the place; nil when the folder itself is marked.
    var line: CGFloat?
    var depth = 0

    var testDescription: String { "\(dragging ?? "a new link") at \(x), \(y)" }

    func expected(in made: DropTree) -> BookmarkDrop.Target? {
        folder.map {
            BookmarkDrop.Target(
                folder: made[$0],
                index: index,
                mark: line.map { .line(at: $0, depth: depth) } ?? .folder(made[$0])
            )
        }
    }
}

@Suite("Bookmark drops on the bar")
struct BookmarkBarDropTests {
    /// Three items of 60 with gaps of 2 from 10, and "Other bookmarks" from 300.
    private func bar(_ made: DropTree, shown: Int = 3, overflow: ClosedRange<CGFloat>? = nil)
        -> BookmarkDrop.Bar
    {
        let items = ["First", "Folder", "Last"].prefix(shown).enumerated().map { index, name in
            let start = 10 + CGFloat(index) * 62
            return BookmarkDrop.Bar.Item(id: made[name], span: start...(start + 60))
        }
        return BookmarkDrop.Bar(items: items, overflow: overflow, other: 300...380)
    }

    @Test(arguments: [
        // A new link goes before an item up to its middle, at 40, and after it from there.
        Landing(x: 0, folder: "bar", index: 0, line: 9),
        Landing(x: 39.5, folder: "bar", index: 0, line: 9),
        Landing(x: 40.5, folder: "bar", index: 1, line: 71),
        // The folder is 72 to 132. Its first and last quarter belong to the spaces beside it.
        Landing(x: 86.5, folder: "bar", index: 1, line: 71),
        Landing(x: 87, folder: "Folder", index: 2),
        Landing(x: 117, folder: "Folder", index: 2),
        Landing(x: 117.5, folder: "bar", index: 2, line: 133),
        Landing(x: 163, folder: "bar", index: 2, line: 133),
        Landing(x: 165, folder: "bar", index: 3, line: 195),
        Landing(x: 299, folder: "bar", index: 3, line: 195),
        Landing(x: 300, folder: "other", index: 1),
        // A bookmark of the bar that moves toward the end leaves its place first.
        Landing(x: 117.5, dragging: "First", folder: "bar", index: 1, line: 133),
        Landing(x: 165, dragging: "First", folder: "bar", index: 2, line: 195),
        Landing(x: 0, dragging: "Last", folder: "bar", index: 0, line: 9),
        Landing(x: 165, dragging: "Folder", folder: "bar", index: 2, line: 195),
        Landing(x: 100, dragging: "First", folder: "Folder", index: 2),
        Landing(x: 300, dragging: "First", folder: "other", index: 1),
        // From inside the folder it goes to the folder's end, or out to the bar.
        Landing(x: 100, dragging: "Inner", folder: "Folder", index: 1),
        Landing(x: 0, dragging: "Inner", folder: "bar", index: 0, line: 9),
        // The spaces on either side of a bookmark, and the end of the folder it is last in, would
        // leave it where it is.
        Landing(x: 0, dragging: "First"),
        Landing(x: 40.5, dragging: "First"),
        Landing(x: 117.5, dragging: "Last"),
        Landing(x: 165, dragging: "Last"),
        Landing(x: 40.5, dragging: "Folder"),
        Landing(x: 117.5, dragging: "Folder"),
        Landing(x: 100, dragging: "Nested"),
        Landing(x: 300, dragging: "Later"),
        // A folder does not go into itself.
        Landing(x: 100, dragging: "Folder"),
    ])
    func aPieceHeldOverTheBarLandsBesideTheNearerItemOrInTheFolderUnderIt(_ held: Landing) throws {
        let made = try DropTree()
        let target = BookmarkDrop.target(
            at: held.x,
            in: bar(made),
            dragging: held.dragging.map { made[$0] },
            tree: made.tree
        )
        #expect(target == held.expected(in: made))
    }

    @Test(arguments: [
        // One item is shown and the button from 72 holds the other two.
        Landing(x: 71, folder: "bar", index: 1, line: 71),
        Landing(x: 72, folder: "bar", index: 3),
        Landing(x: 299, folder: "bar", index: 3),
        Landing(x: 300, folder: "other", index: 1),
        Landing(x: 80, dragging: "First", folder: "bar", index: 2),
        Landing(x: 80, dragging: "Folder", folder: "bar", index: 2),
        Landing(x: 80, dragging: "Last"),
    ])
    func theOverflowButtonTakesAPieceAtTheEndOfTheBar(_ held: Landing) throws {
        let made = try DropTree()
        let target = BookmarkDrop.target(
            at: held.x,
            in: bar(made, shown: 1, overflow: 72...96),
            dragging: held.dragging.map { made[$0] },
            tree: made.tree
        )
        var expected = held.expected(in: made)
        // The bar root is marked on the button.
        if held.line == nil, held.folder == "bar" {
            expected = BookmarkDrop.Target(folder: made["bar"], index: held.index, mark: .folder(made["bar"]))
        }
        #expect(target == expected)
    }

    @Test func anEmptyBarTakesALinkAtItsStart() {
        let tree = BookmarkTree()
        #expect(
            BookmarkDrop.target(at: 400, in: BookmarkDrop.Bar(), dragging: nil, tree: tree)
                == BookmarkDrop.Target(folder: tree.bar, index: 0, mark: .line(at: 10, depth: 0))
        )
    }

    @Test func everyPlaceTheRulesGiveIsAMoveTheTreeAccepts() throws {
        let made = try DropTree()
        for name in ["First", "Folder", "Inner", "Nested", "Deep", "Last", "Later"] {
            for x in stride(from: CGFloat(0), through: 400, by: 3.5) {
                guard
                    let target = BookmarkDrop.target(
                        at: x,
                        in: bar(made),
                        dragging: made[name],
                        tree: made.tree
                    )
                else { continue }
                var moved = made.tree
                try moved.move(made[name], to: target.folder, at: target.index)
                // The piece ends where the rules said, and somewhere it was not.
                #expect(
                    moved.children(of: target.folder).map(\.id).firstIndex(of: made[name]) == target.index
                )
                #expect(moved != made.tree, "\(name) at \(x)")
            }
        }
    }
}

/// The bookmarks a test made, by title.
private struct Named {
    let ids: [String: BookmarkID]

    subscript(title: String) -> BookmarkID { ids[title]! }
}

/// Bookmarks in a window, in the same series as the other AppKit cases.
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

    private func browser(profile: UserProfile) -> Browser {
        _ = NSApplication.shared
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TabPages.self]
        return Browser(session: BrowserSession(configuration: configuration), profile: profile)
    }

    private func link(_ title: String, _ path: String) throws -> Bookmark {
        Bookmark(title: title, url: try #require(URL(string: "https://example.test\(path)")))
    }

    /// A window whose bar holds two links and then a folder with two links and a folder of one.
    private func windowWithBookmarks(
        in browser: Browser
    ) throws -> (window: BrowserWindow, tab: BrowserTab, ids: Named) {
        var ids: [String: BookmarkID] = [:]
        try browser.profile.bookmarks.update { tree in
            func add(_ node: Bookmark, to parent: BookmarkID) throws {
                ids[node.title] = node.id
                try tree.add(node, to: parent, at: nil)
            }
            try add(link("Alpha", "/start"), to: tree.bar)
            try add(link("Beta", "/control"), to: tree.bar)
            try add(Bookmark(folder: "Reading"), to: tree.bar)
            let reading = try #require(ids["Reading"])
            try add(link("Gamma", "/next"), to: reading)
            try add(link("Delta", "/links"), to: reading)
            try add(Bookmark(folder: "Work"), to: reading)
            let work = try #require(ids["Work"])
            try add(link("Epsilon", "/actions"), to: work)
        }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        return (window, tab, Named(ids: ids))
    }

    private func titles(in folder: BookmarkID, of browser: Browser) -> [String] {
        browser.profile.bookmarks.value.children(of: folder).map(\.title)
    }

    private func barTitles(of browser: Browser) -> [String] {
        titles(in: browser.profile.bookmarks.value.bar, of: browser)
    }

    /// Choose the item at the end of a path of titles, as the keyboard would after walking there.
    /// It fails when an item on the way is missing or the last one is disabled.
    /// An item of the menu's own commands has no target; it reaches the front window, here `window`.
    private func choose(_ path: [String], in menu: NSMenu, of window: BrowserWindow) throws {
        var menu = menu
        for title in path.dropLast() {
            let item = try #require(menu.items.first { $0.title == title }, "no item \(title)")
            menu = try #require(item.submenu, "\(title) has no submenu")
        }
        let last = try #require(path.last)
        let item = try #require(menu.items.first { $0.title == last }, "no item \(last)")
        let target = item.target ?? window
        try #require((target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true, "\(last) is disabled")
        let action = try #require(item.action)
        #expect(NSApp.sendAction(action, to: target, from: item))
    }

    private func isEnabled(_ item: NSMenuItem) -> Bool {
        (item.target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
    }

    private func item(_ path: [String], in menu: NSMenu) -> NSMenuItem? {
        var menu: NSMenu? = menu
        var found: NSMenuItem?
        for title in path {
            found = menu?.items.first { $0.title == title }
            menu = found?.submenu
        }
        return found
    }

    /// The Bookmarks menu of the menu bar, filled for `window` as it is when it opens.
    private func bookmarksMenu(for window: BrowserWindow) throws -> NSMenu {
        let main = MenuCommands.mainMenu().main
        let menu = try #require(main.items.first { $0.title == "Bookmarks" }?.submenu)
        #expect(menu.delegate === BookmarksMenu.shared)
        BookmarksMenu.shared.fill(menu, from: window.bookmarks)
        return menu
    }

    // MARK: Star

    /// One launch that saves a page with the command and ends by closing its window.
    private func saveThePage(inAProfileAt directory: URL) async throws {
        let first = browser(profile: UserProfile(location: .directory(directory)))
        let tab = first.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        await load("/start", in: tab)
        #expect(window.bookmarks.bar.items.isEmpty)
        window.bookmarkThisPage(nil)
        #expect(barTitles(of: first) == ["First"])
        #expect(window.bookmarks.bar.items.map(\.view.title) == ["First"])
        // Closing the last window writes the profile.
        tab.close()
    }

    @Test func aBookmarkAddedWithTheCommandIsStillThereAfterARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "bookmarks-" + UUID().uuidString,
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        try await saveThePage(inAProfileAt: directory)
        // The first launch lets go of the profile once its window is released, which AppKit does a
        // turn of the main loop after the close.
        var profile = UserProfile(location: .directory(directory))
        for _ in 0..<100 where profile.bookmarks.failure == .locked {
            await Task.yield()
            profile = UserProfile(location: .directory(directory))
        }

        let second = browser(profile: profile)
        defer { for tab in second.tabs { tab.close() } }
        #expect(second.profileProblem == nil)
        let tab = second.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let saved = try #require(
            second.profile.bookmarks.value.children(of: second.profile.bookmarks.value.bar).first
        )
        #expect(saved.title == "First")
        #expect(saved.url?.absoluteString == "https://example.test/start")
        #expect(window.bookmarks.bar.items.map(\.view.title) == ["First"])
        #expect(!window.address.star.isOn)
        await load("/start", in: tab)
        #expect(window.address.star.isOn)
    }

    @Test func theStarFollowsThePageAndIsOffForPagesTheShellDraws() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let star = window.address.star
        let command = #selector(BrowserWindow.bookmarkThisPage(_:))
        func commandIsEnabled() -> Bool {
            window.validateMenuItem(NSMenuItem(title: "", action: command, keyEquivalent: ""))
        }
        // The start page is drawn by the shell.
        #expect(!star.isEnabled && !star.isOn)
        #expect(!commandIsEnabled())
        window.bookmarkThisPage(nil)
        #expect(barTitles(of: browser).isEmpty)

        await load("/start", in: tab)
        #expect(star.isEnabled && !star.isOn)
        #expect(star.accessibilityValue() as? Int == 0)
        #expect(star.accessibilityLabel() == "Bookmark This Page")
        #expect(commandIsEnabled())
        #expect(star.accessibilityPerformPress())
        #expect(barTitles(of: browser) == ["First"])
        #expect(star.isOn)
        #expect(star.accessibilityValue() as? Int == 1)
        #expect(star.accessibilityLabel() == "Edit Bookmark")
        // The tooltip names what a press does now, with the key.
        #expect(star.accessibilityHelp() == "Edit Bookmark, ⌘D")

        await load("/control", in: tab)
        #expect(star.isEnabled && !star.isOn)
        tab.previous()
        await settle(tab)
        #expect(tab.current?.path == "/start")
        #expect(star.isOn)

        // Another tab on another page has its own answer, and so does a settings tab.
        let other = window.openTab(beside: tab)
        #expect(!star.isEnabled && !star.isOn)
        window.select(tab)
        #expect(star.isOn)
        window.showSettings()
        #expect(!star.isEnabled && !star.isOn)
        #expect(!commandIsEnabled())
        other.close()

        // Removing the bookmark anywhere turns the star off.
        window.select(tab)
        browser.profile.bookmarks.update { tree in
            for child in tree.children(of: tree.bar) { tree.remove(child.id) }
        }
        #expect(star.isEnabled && !star.isOn)
    }

    @Test func theCommandOnABookmarkedPageOpensAPanelThatEditsOrRemovesIt() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        await load("/start", in: tab)
        window.bookmarkThisPage(nil)
        #expect(window.bookmarks.editor == nil)
        let id = try #require(
            browser.profile.bookmarks.value.children(of: browser.profile.bookmarks.value.bar).first?.id
        )

        window.bookmarkThisPage(nil)
        var editor = try #require(window.bookmarks.editor)
        #expect(editor.panel.isShown && editor.panel.mode == .interactive)
        #expect(
            editor.subject == browser.profile.bookmarks.value.node(id).map(BookmarkEditor.Subject.bookmark)
        )
        #expect(editor.title.text == "First")
        #expect(editor.url.text == "https://example.test/start")
        #expect(editor.panel.window.firstResponder === editor.title.editor.currentEditor())

        // An address that is not on the web is refused where it was typed.
        editor.title.text = "Renamed"
        editor.url.text = "not an address"
        #expect(!editor.commit())
        #expect(editor.url.invalidMessage != nil)
        #expect(editor.url.state.isInvalid)
        #expect(editor.panel.isShown)
        #expect(barTitles(of: browser) == ["First"])

        editor.url.text = "example.test/control"
        editor.url.onChange?(editor.url.text)
        #expect(editor.url.invalidMessage == nil)
        #expect(editor.commit())
        #expect(!editor.panel.isShown)
        let edited = try #require(browser.profile.bookmarks.value.node(id))
        #expect(edited.title == "Renamed")
        #expect(edited.url?.absoluteString == "https://example.test/control")
        // The page is no longer the bookmarked one.
        #expect(!window.address.star.isOn)

        // Return in a field commits, and Remove deletes the bookmark.
        window.bookmarks.edit(id)
        editor = try #require(window.bookmarks.editor)
        editor.title.text = "Again"
        #expect(editor.title.onCommand?(.commit) == true)
        #expect(barTitles(of: browser) == ["Again"])
        window.bookmarks.edit(id)
        editor = try #require(window.bookmarks.editor)
        #expect(editor.remove.accessibilityPerformPress())
        #expect(!editor.panel.isShown)
        #expect(barTitles(of: browser).isEmpty)
    }

    // MARK: Commands

    @Test func bookmarkCommandsUseActionsThatOnlyTheShellAnswersAndCommandDSavesThePage() {
        _ = NSApplication.shared
        for command in BrowserWindow.bookmarkCommands {
            guard let action = command.action else { continue }
            #expect(MenuCommands.all.contains { $0.action == action && $0.menu == .bookmarks })
            #expect(BrowserWindow.instancesRespond(to: action), "\(action)")
            #expect(!NSWindow.instancesRespond(to: action), "\(action)")
            #expect(!NSTextView.instancesRespond(to: action), "\(action)")
        }
        let menu = MenuCommands.mainMenu().main.items.first { $0.title == "Bookmarks" }?.submenu
        #expect(
            menu?.items.map(\.title) == [
                "Bookmark This Page", "New Folder…", "Import Bookmarks…", "", "Show Bookmarks Bar",
                "Bookmarks Panel", "",
                "Pin to Favorites", "Unpin from Favorites",
            ]
        )
        let save = menu?.items.first
        #expect(save?.keyEquivalent == "d" && save?.keyEquivalentModifierMask == .command)
        #expect(save?.action == #selector(BrowserWindow.bookmarkThisPage(_:)))
    }

    @Test func everyManagementCommandIsInTheBookmarksMenuAndChangesTheTree() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab, ids) = try windowWithBookmarks(in: browser)
        let reading = ids["Reading"]
        let manage = ["Manage Bookmarks", "Bookmarks Bar"]
        func menu() throws -> NSMenu { try bookmarksMenu(for: window) }

        // The tree is listed to open from, then again with each bookmark's commands.
        #expect(
            try menu().items.map(\.title) == [
                "Bookmark This Page", "New Folder…", "Import Bookmarks…", "", "Show Bookmarks Bar",
                "Bookmarks Panel", "",
                "Pin to Favorites", "Unpin from Favorites",
                "", "Alpha", "Beta", "Reading", "", "Manage Bookmarks",
            ]
        )
        #expect(item(["Reading"], in: try menu())?.submenu?.items.map(\.title) == ["Gamma", "Delta", "Work"])
        #expect(
            item(manage + ["Alpha"], in: try menu())?.submenu?.items.map(\.title) == [
                "Open", "Open in New Tab", "", "Edit…", "Delete", "", "Move Up", "Move Down", "Move to", "",
                "New Folder…",
            ]
        )
        #expect(
            item(manage + ["Reading"], in: try menu())?.submenu?.items.map(\.title) == [
                "Open All in a Tab Group", "", "Rename…", "Delete", "", "Move Up", "Move Down", "Move to", "",
                "New Folder…", "", "Gamma", "Delta", "Work",
            ]
        )

        // An open menu is filled again only when the tree changed, and then shows the new tree.
        let kept = try menu()
        let before = kept.items
        BookmarksMenu.shared.fill(kept, from: window.bookmarks)
        #expect(kept.items == before)
        let extra = try link("Zeta", "/tab")
        try browser.profile.bookmarks.update { try $0.add(extra, to: $0.bar, at: 0) }
        BookmarksMenu.shared.fill(kept, from: window.bookmarks)
        #expect(
            kept.items.map(\.title).dropFirst(9) == [
                "", "Zeta", "Alpha", "Beta", "Reading", "", "Manage Bookmarks",
            ]
        )
        browser.profile.bookmarks.update { $0.remove(extra.id) }
        // Without a browser window in front, only the menu's own commands remain.
        BookmarksMenu.shared.fill(kept, from: nil)
        #expect(
            kept.items.map(\.title) == [
                "Bookmark This Page", "New Folder…", "Import Bookmarks…", "", "Show Bookmarks Bar",
                "Bookmarks Panel", "",
                "Pin to Favorites", "Unpin from Favorites",
            ]
        )

        // Move Up and Move Down step among siblings and stop at the ends.
        #expect(item(manage + ["Alpha", "Move Up"], in: try menu()).map(isEnabled) == false)
        #expect(item(manage + ["Alpha", "Move Down"], in: try menu()).map(isEnabled) == true)
        #expect(item(manage + ["Reading", "Move Down"], in: try menu()).map(isEnabled) == false)
        try choose(manage + ["Alpha", "Move Down"], in: try menu(), of: window)
        #expect(barTitles(of: browser) == ["Beta", "Alpha", "Reading"])
        try choose(manage + ["Reading", "Move Up"], in: try menu(), of: window)
        #expect(barTitles(of: browser) == ["Beta", "Reading", "Alpha"])
        try choose(manage + ["Reading", "Delta", "Move Up"], in: try menu(), of: window)
        #expect(titles(in: reading, of: browser) == ["Delta", "Gamma", "Work"])
        #expect(window.bookmarks.bar.items.map(\.view.title) == ["Beta", "Reading", "Alpha"])

        // Open uses the selected tab and Open in New Tab adds one beside it.
        try choose(["Alpha"], in: try menu(), of: window)
        await settle(tab)
        #expect(tab.current?.path == "/start")
        try choose(manage + ["Beta", "Open"], in: try menu(), of: window)
        await settle(tab)
        #expect(tab.current?.path == "/control")
        #expect(browser.tabs.count == 1)
        try choose(manage + ["Reading", "Gamma", "Open in New Tab"], in: try menu(), of: window)
        #expect(browser.tabs.count == 2)
        let opened = try #require(window.selectedTab)
        #expect(opened !== tab)
        await settle(opened)
        #expect(opened.current?.path == "/next")
        opened.close()

        // Edit and Rename open the panel on the bookmark; committing writes the tree.
        try choose(manage + ["Beta", "Edit…"], in: try menu(), of: window)
        var editor = try #require(window.bookmarks.editor)
        #expect(
            editor.subject
                == browser.profile.bookmarks.value.node(ids["Beta"]).map(BookmarkEditor.Subject.bookmark)
        )
        #expect(!editor.url.isHidden)
        editor.title.text = "Second"
        #expect(editor.commit())
        #expect(barTitles(of: browser) == ["Second", "Reading", "Alpha"])
        try choose(manage + ["Reading", "Rename…"], in: try menu(), of: window)
        editor = try #require(window.bookmarks.editor)
        #expect(editor.url.isHidden && !editor.remove.isHidden)
        editor.title.text = "  "
        #expect(!editor.commit())
        #expect(editor.title.invalidMessage != nil)
        editor.title.text = "Library"
        #expect(editor.commit())
        #expect(barTitles(of: browser) == ["Second", "Library", "Alpha"])

        // New Folder goes after a link, inside a folder, and at the end of the bar from the menu's own item.
        try choose(manage + ["Second", "New Folder…"], in: try menu(), of: window)
        editor = try #require(window.bookmarks.editor)
        #expect(editor.subject == .newFolder(parent: browser.profile.bookmarks.value.bar, index: 1))
        #expect(editor.title.text == "New Folder" && editor.remove.isHidden && editor.url.isHidden)
        editor.title.text = "Work in progress"
        #expect(editor.commit())
        #expect(barTitles(of: browser) == ["Second", "Work in progress", "Library", "Alpha"])
        try choose(manage + ["Library", "New Folder…"], in: try menu(), of: window)
        editor = try #require(window.bookmarks.editor)
        editor.title.text = "Later"
        #expect(editor.commit())
        #expect(titles(in: reading, of: browser) == ["Delta", "Gamma", "Work", "Later"])
        try choose(["New Folder…"], in: try menu(), of: window)
        editor = try #require(window.bookmarks.editor)
        #expect(editor.commit())
        #expect(barTitles(of: browser).last == "New Folder")
        // Cancel leaves the tree alone.
        try choose(["Manage Bookmarks", "Other Bookmarks", "New Folder…"], in: try menu(), of: window)
        editor = try #require(window.bookmarks.editor)
        #expect(editor.cancel.accessibilityPerformPress())
        #expect(!editor.panel.isShown)
        #expect(titles(in: browser.profile.bookmarks.value.other, of: browser).isEmpty)

        // Delete removes a link at once and a folder with content only after the user agrees.
        try choose(manage + ["Alpha", "Delete"], in: try menu(), of: window)
        #expect(barTitles(of: browser) == ["Second", "Work in progress", "Library", "New Folder"])
        var asked: [(String, Int)] = []
        var answer = false
        window.bookmarks.confirmRemoval = { folder, count, _, done in
            asked.append((folder, count))
            done(answer)
        }
        try choose(manage + ["Library", "Delete"], in: try menu(), of: window)
        #expect(asked.map(\.0) == ["Library"] && asked.map(\.1) == [5])
        #expect(barTitles(of: browser).contains("Library"))
        answer = true
        try choose(manage + ["Library", "Delete"], in: try menu(), of: window)
        #expect(barTitles(of: browser) == ["Second", "Work in progress", "New Folder"])
        #expect(browser.profile.bookmarks.value.node(ids["Epsilon"]) == nil)
        // An empty folder needs no question.
        try choose(manage + ["New Folder", "Delete"], in: try menu(), of: window)
        #expect(asked.count == 2)
        #expect(barTitles(of: browser) == ["Second", "Work in progress"])
    }

    @Test func folderRemovalRequiresConfirmationOfTheCurrentContents() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithBookmarks(in: browser)
        let other = browser.openWindow().bookmarks.store
        let folder = ids["Reading"]
        func confirmAfter(_ edit: (inout BookmarkTree) throws -> Void) throws {
            var answer: BookmarkController.Answer?
            window.bookmarks.confirmRemoval = { _, _, _, done in answer = done }
            window.bookmarks.delete(folder)
            let confirm = try #require(answer)
            try other.update(edit)
            confirm(true)
        }

        let extra = try link("Extra", "/extra")
        try confirmAfter { try $0.add(extra, to: ids["Work"], at: nil) }
        try #require(other.value.node(extra.id) == extra)

        // A nested replacement keeps the count, and an edit can even keep every ID.
        let replacement = try link("Replacement", "/replacement")
        try confirmAfter {
            $0.remove(extra.id)
            try $0.add(replacement, to: ids["Work"], at: nil)
        }
        try #require(other.value.node(replacement.id) == replacement)
        try confirmAfter { $0.rename(replacement.id, "Revised") }
        try #require(other.value.node(replacement.id)?.title == "Revised")

        // An unrelated edit survives and leaves the fresh confirmation valid.
        try confirmAfter { $0.rename(ids["Alpha"], "First") }
        #expect(barTitles(of: browser) == ["First", "Beta"])
        #expect(other.value.node(replacement.id) == nil)
    }

    @Test func aRightClickOffersTheSameCommandsForTheBookmarkUnderIt() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithBookmarks(in: browser)
        let bookmarks = window.bookmarks
        #expect(
            bookmarks.menu(for: ids["Alpha"]).items.map(\.title) == [
                "Open", "Open in New Tab", "", "Edit…", "Delete", "", "Move Up", "Move Down", "Move to", "",
                "New Folder…",
            ]
        )
        #expect(
            bookmarks.menu(for: ids["Reading"]).items.map(\.title) == [
                "Open All in a Tab Group", "", "Rename…", "Delete", "", "Move Up", "Move Down", "Move to", "",
                "New Folder…",
            ]
        )
        #expect(bookmarks.menu(for: nil).items.map(\.title) == ["New Folder…", "Import Bookmarks…"])

        // The bar asks for the menu of the item under the pointer, and of no item on empty bar.
        var asked: [BookmarkID?] = []
        bookmarks.bar.onContextMenu = { id, _ in asked.append(id) }
        func rightClick(at point: NSPoint) throws {
            let event = try #require(
                NSEvent.mouseEvent(
                    with: .rightMouseDown,
                    location: bookmarks.bar.convert(point, to: nil),
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: bookmarks.bar.window?.windowNumber ?? 0,
                    context: nil,
                    eventNumber: 1,
                    clickCount: 1,
                    pressure: 1
                )
            )
            bookmarks.bar.rightMouseDown(with: event)
        }
        let second = try #require(bookmarks.bar.item(for: ids["Beta"]))
        try rightClick(at: NSPoint(x: second.frame.midX, y: second.frame.midY))
        try rightClick(at: NSPoint(x: bookmarks.bar.bounds.maxX - 40, y: second.frame.midY))
        #expect(asked == [ids["Beta"], nil])

        // A row of a folder's list answers with its own bookmark's menu.
        let folder = try #require(bookmarks.bar.item(for: ids["Reading"]))
        #expect(folder.accessibilityPerformPress())
        let level = try #require(bookmarks.bar.folders.levels.first)
        let row = try #require(level.list.frame(ofRow: ids["Delta"]))
        #expect(level.bookmark(at: NSPoint(x: row.midX, y: row.midY)) == ids["Delta"])
        #expect(level.bookmark(at: NSPoint(x: row.midX, y: -10)) == nil)
        // The list reports the click itself; AppKit is given no menu to show.
        #expect(level.list.menu == nil && level.list.onContextMenu != nil)
        #expect(bookmarks.bar.menuForRow(ids["Delta"])?.items.first?.title == "Open")
    }

    // MARK: Bar

    @Test func theBarFollowsTheStoreAndShowsTheHintWhileItIsEmpty() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let bar = window.bookmarks.bar
        let store = browser.profile.bookmarks
        func shown() -> [String] { children(of: bar).map { seen($0).identifier } }

        #expect(bar.items.isEmpty && !bar.empty.isHidden && bar.other.isHidden && bar.overflow.isHidden)
        #expect(shown() == ["bookmarks-empty"])
        #expect(bar.empty.message.text == "No bookmarks yet. Press ⌘D to save this page, or drag a tab here.")
        #expect(bar.empty.action.title == "Import bookmarks")
        var imports = 0
        bar.onImport = { imports += 1 }
        #expect(bar.empty.action.accessibilityPerformPress())
        #expect(imports == 1)

        let first = try link("Alpha", "/start")
        let second = try link("Beta", "/control")
        try store.update { tree in
            try tree.add(first, to: tree.bar, at: nil)
            try tree.add(second, to: tree.bar, at: nil)
        }
        #expect(bar.empty.isHidden)
        #expect(shown() == ["bookmark-1", "bookmark-2"])
        #expect(bar.visibleItems.map(\.title) == ["Alpha", "Beta"])
        // Items are 24 high, two points apart, starting ten points in.
        let frames = bar.visibleItems.map(\.frame)
        #expect(frames[0].minX == 10 && frames[0].height == 24 && frames[0].minY == 2)
        #expect(frames[1].minX == frames[0].maxX + 2)
        #expect(frames[0].width == bar.visibleItems[0].button.intrinsicContentSize.width)

        // The other root shows at the trailing edge once it holds something.
        try store.update { try $0.add(Bookmark(folder: "Later"), to: $0.other, at: nil) }
        #expect(shown() == ["bookmark-1", "bookmark-2", "bookmarks-other"])
        #expect(bar.other.frame.maxX == bar.bounds.width - 10)
        #expect(bar.other.title == "Other bookmarks")

        store.update { $0.rename(second.id, "Second") }
        store.update { _ = $0.moveWithinParent(second.id, by: -1) }
        #expect(bar.visibleItems.map(\.title) == ["Second", "Alpha"])
        store.update { tree in
            tree.remove(first.id)
            tree.remove(second.id)
        }
        // An empty bar keeps the other root beside the hint.
        #expect(shown() == ["bookmarks-empty", "bookmarks-other"])
    }

    @Test func itemsThatDoNotFitOpenFromTheOverflowButton() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let bar = window.bookmarks.bar
        let all = try (1...40).map { try link("Bookmark number \($0)", "/page\($0)") }
        try browser.profile.bookmarks.update { tree in
            for bookmark in all { try tree.add(bookmark, to: tree.bar, at: nil) }
        }
        let shown = bar.visibleCount
        #expect(shown > 0 && shown < all.count)
        #expect(!bar.overflow.isHidden)
        #expect(bar.items.map(\.view.isHidden) == all.indices.map { $0 >= shown })
        let last = try #require(bar.visibleItems.last)
        #expect(bar.overflow.frame.minX == last.frame.maxX + 2)
        #expect(bar.overflow.frame.maxX <= bar.bounds.width - 10)
        // One more would not fit beside the button.
        #expect(bar.overflow.frame.maxX + 2 + bar.items[shown].view.fittingWidth > bar.bounds.width - 10)
        #expect(
            children(of: bar).map { seen($0).identifier }
                == (1...shown).map { "bookmark-\($0)" } + ["bookmarks-overflow"]
        )

        #expect(bar.overflow.accessibilityPerformPress())
        let level = try #require(bar.folders.levels.first)
        #expect(bar.folders.source == .items(all.dropFirst(shown).map(\.id)))
        #expect(level.list.rows.map(\.title) == all.dropFirst(shown).map(\.title))
        #expect(bar.overflow.isOn)
        // A row opens its link and closes the list; a second press on the button closes it too.
        let row = try #require(children(of: level.list).first as? NSAccessibilityProtocol)
        #expect(row.accessibilityPerformPress())
        await settle(tab)
        #expect(tab.current?.path == "/page\(shown + 1)")
        #expect(!bar.folders.isOpen && !bar.overflow.isOn)
        #expect(bar.overflow.accessibilityPerformPress())
        #expect(bar.folders.isOpen)
        #expect(bar.overflow.accessibilityPerformPress())
        #expect(!bar.folders.isOpen)
    }

    @Test func theSettingMovesTheBarAndGivesThePageWhatIsLeft() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let controller = try #require(tab.host as? BrowserWindow)
        let window = try #require(controller.window as? ChromeWindow)
        let content = try #require(window.contentView)
        let bar = controller.bookmarks.bar
        let pages = try #require(tab.viewport.superview)
        func expected(_ position: ChromeLayout.Position) -> ChromeLayout {
            ChromeLayout.frames(
                size: content.bounds.size,
                stripHeight: window.stripHeight,
                leadingInset: window.leadingInset,
                position: position,
                fullScreen: false
            )
        }
        func regions() -> [String] {
            NSAccessibility.unignoredChildren(from: [content]).compactMap {
                ($0 as? NSObject).map(seen)?.identifier
            }
        }
        let size = content.bounds.size
        let top = window.stripHeight + ChromeLayout.toolbarHeight

        // The default is the bar above the page: 32 high, with the rule under it.
        #expect(controller.bookmarksPosition == .top)
        #expect(bar.frame == CGRect(x: 0, y: top, width: size.width, height: 32))
        #expect(pages.frame == CGRect(x: 0, y: top + 33, width: size.width, height: size.height - top - 33))
        #expect(pages.frame == expected(.top).page)
        #expect(bar.edge == .top)
        #expect(regions() == ["tab-strip", "toolbar", "bookmarks-bar", "page-container"])

        browser.profile.settings.update { $0.bookmarksPosition = .bottom }
        #expect(controller.bookmarksPosition == .bottom)
        #expect(bar.frame == CGRect(x: 0, y: size.height - 34, width: size.width, height: 34))
        #expect(pages.frame == CGRect(x: 0, y: top + 1, width: size.width, height: size.height - top - 35))
        #expect(pages.frame == expected(.bottom).page)
        #expect(tab.viewport.frame.size == pages.frame.size)
        #expect(bar.edge == .bottom)
        #expect(regions() == ["tab-strip", "toolbar", "page-container", "bookmarks-bar"])

        browser.profile.settings.update { $0.bookmarksPosition = .hidden }
        #expect(bar.superview == nil)
        #expect(pages.frame == expected(.hidden).page)
        #expect(regions() == ["tab-strip", "toolbar", "page-container"])

        // The side panel takes the bar's place, and the bar comes back with the top position.
        browser.profile.settings.update { $0.bookmarksPosition = .side }
        #expect(bar.superview == nil)
        #expect(regions() == ["tab-strip", "toolbar", "bookmarks-panel", "page-container"])
        browser.profile.settings.update { $0.bookmarksPosition = .top }
        #expect(bar.frame == expected(.top).topBar)
        #expect(pages.frame == expected(.top).page)
        #expect(regions() == ["tab-strip", "toolbar", "bookmarks-bar", "page-container"])
    }

    // MARK: Folders

    @Test func aFolderOpensAListOfWhatItHoldsAndAFolderInsideOpensBesideIt() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab, ids) = try windowWithBookmarks(in: browser)
        let bar = window.bookmarks.bar
        let menu = bar.folders
        let folder = try #require(bar.item(for: ids["Reading"]))
        #expect(!folder.isOpen && !menu.isOpen)

        #expect(folder.accessibilityPerformShowMenu())
        #expect(folder.isOpen && folder.button.isOpen)
        #expect(ItemButtonStyle.resolve(folder.button.state, folder.interfaceTheme).fill != .clear)
        #expect(menu.source == .folder(ids["Reading"]))
        let first = try #require(menu.levels.first)
        #expect(menu.levels.count == 1)
        #expect(first.panel.mode == .passive && first.panel.isShown)
        #expect(first.list.highlight == .hover)
        #expect(first.list.rows.map(\.title) == ["Gamma", "Delta", "Work", "Open all in a tab group"])
        #expect(first.list.rows.map(\.isEnabled) == [true, true, true, true])
        #expect(first.list.rows.map(\.showsDisclosure) == [false, false, true, false])
        #expect(first.list.rows.map(\.leading)[2] == .icon(.folder))
        // The list is 248 wide with 28 point rows, and opens under the bar, level with the item.
        #expect(first.panel.surface.frame.width == 248)
        #expect(first.list.frame(ofRow: ids["Gamma"])?.height == 28)
        #expect(first.panel.edge == .below)
        let host = try #require(window.window)
        let surface = first.panel.window.convertToScreen(first.panel.surface.frame)
        let barOnScreen = host.convertToScreen(bar.convert(bar.bounds, to: nil))
        let itemOnScreen = host.convertToScreen(folder.convert(folder.bounds, to: nil))
        #expect(surface.maxY == barOnScreen.minY - 3)
        #expect(surface.minX == itemOnScreen.minX)
        #expect(first.panel.window.parent === host)

        // A folder row opens its own list beside it, from the pointer or a press.
        first.list.highlightedID = ids["Work"]
        #expect(menu.levels.count == 2)
        let second = try #require(menu.levels.last)
        #expect(second.folder == ids["Work"])
        #expect(second.list.rows.map(\.title) == ["Epsilon", "Open all in a tab group"])
        #expect(second.panel.window.parent === first.panel.window)
        let nested = second.panel.window.convertToScreen(second.panel.surface.frame)
        #expect(nested.minX == surface.maxX + 2)
        // Moving on to a link closes the nested list, and leaving the list keeps what is open.
        first.list.highlightedID = ids["Gamma"]
        #expect(menu.levels.count == 1 && !second.panel.isShown)
        let work = try #require(children(of: first.list)[2] as? NSAccessibilityProtocol)
        #expect(work.accessibilityPerformPress())
        #expect(menu.levels.count == 2)
        first.list.highlightedID = nil
        #expect(menu.levels.count == 2)

        // A link in the nested list opens in the selected tab and closes every list.
        let nestedLevel = try #require(menu.levels.last)
        let epsilon = try #require(children(of: nestedLevel.list).first as? NSAccessibilityProtocol)
        #expect(epsilon.accessibilityPerformPress())
        #expect(menu.levels.isEmpty && !first.panel.isShown && !nestedLevel.panel.isShown)
        #expect(!folder.isOpen && menu.source == nil)
        await settle(tab)
        #expect(tab.current?.path == "/actions")

        // A second press on the folder closes its list, and a change to the tree closes it too.
        #expect(folder.accessibilityPerformPress())
        #expect(menu.isOpen)
        #expect(folder.accessibilityPerformPress())
        #expect(!menu.isOpen)
        #expect(folder.accessibilityPerformPress())
        browser.profile.bookmarks.update { $0.rename(ids["Gamma"], "Third") }
        #expect(!menu.isOpen)
        // A folder with nothing in it says so.
        try browser.profile.bookmarks.update { try $0.add(Bookmark(folder: "Blank"), to: $0.bar, at: nil) }
        #expect(bar.visibleItems.last?.accessibilityPerformPress() == true)
        #expect(menu.levels.first?.list.rows.map(\.title) == ["Empty", "Open all in a tab group"])
        #expect(menu.levels.first?.list.rows.map(\.isEnabled) == [false, false])
    }

    @Test func aFolderTakesTheArrowsReturnAndEscapeFromItsWindow() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithBookmarks(in: browser)
        let bar = window.bookmarks.bar
        let folder = try #require(bar.item(for: ids["Reading"]))
        let host = try #require(window.window)
        var opened: String?
        bar.onOpen = { url, _ in opened = url.path }
        func press(_ code: UInt16, _ text: String) throws {
            let key = try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: host.windowNumber,
                    context: nil,
                    characters: text,
                    charactersIgnoringModifiers: text,
                    isARepeat: false,
                    keyCode: code
                )
            )
            NSApp.sendEvent(key)
        }
        #expect(folder.accessibilityPerformPress())
        // Moving over a nested folder keeps the keys in the current list until Return.
        for _ in 0..<3 { try press(125, "\u{F701}") }
        #expect(bar.folders.levels.last?.list.highlightedID == AnyHashable(ids["Work"]))
        try press(126, "\u{F700}")
        try press(36, "\r")
        #expect(opened == "/links" && !folder.isOpen)

        #expect(folder.accessibilityPerformShowMenu())
        NSApp.sendEvent(try escapeKeyDown(in: host))
        #expect(!folder.isOpen)
    }

    @Test func aFolderOfABarUnderThePageOpensUpward() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithBookmarks(in: browser)
        browser.profile.settings.update { $0.bookmarksPosition = .bottom }
        let bar = window.bookmarks.bar
        let folder = try #require(bar.item(for: ids["Reading"]))
        #expect(folder.frame.minY == 6)
        #expect(folder.accessibilityPerformPress())
        let level = try #require(bar.folders.levels.first)
        #expect(level.panel.edge == .above)
        let host = try #require(window.window)
        let surface = level.panel.window.convertToScreen(level.panel.surface.frame)
        let barOnScreen = host.convertToScreen(bar.convert(bar.bounds, to: nil))
        #expect(surface.minY == barOnScreen.maxY + 6)
        // Moving the bar closes what was open from it.
        browser.profile.settings.update { $0.bookmarksPosition = .top }
        #expect(!bar.folders.isOpen && !folder.isOpen)
    }

    // MARK: Import

    private static let exported = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">Toolbar</H3>
            <DL><p>
                <DT><A HREF="https://example.org/one">One</A>
                <DT><H3>Reading</H3>
                <DL><p>
                    <DT><A HREF="https://example.org/two">Two &amp; a half</A>
                </DL><p>
            </DL><p>
            <DT><A HREF="https://example.org/three">Three</A>
            <DT><A HREF="file:///private/notes.html">Local notes</A>
            <DT><H3>Work</H3>
            <DL><p>
                <DT><A HREF="https://example.org/four">Four</A>
            </DL><p>
        </DL><p>
        """

    /// An event source that hands over `events` one at a time and then runs out, as a followed
    /// press reads them. Before each event `observe` is called with the number handed over so far.
    func handing(_ events: [NSEvent], observe: @escaping (Int) -> Void = { _ in }) -> () -> NSEvent? {
        var index = 0
        return {
            observe(index)
            defer { index += 1 }
            return index < events.count ? events[index] : nil
        }
    }

    func escapeKeyDown(in window: NSWindow?) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window?.windowNumber ?? 0,
                context: nil,
                characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false,
                keyCode: 53
            )
        )
    }

    @Test func aBarItemDraggedPastTheThresholdIsDroppedWhereTheRulesSay() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithBookmarks(in: browser)
        let bar = window.bookmarks.bar
        let store = browser.profile.bookmarks
        var opened = 0
        bar.onOpen = { _, _ in opened += 1 }
        var drops: [BookmarkDrop.Target] = []
        let forward = bar.onDrop
        bar.onDrop = { id, target in
            drops.append(target)
            forward(id, target)
        }
        let alpha = try #require(bar.item(for: ids["Alpha"]))
        let beta = try #require(bar.item(for: ids["Beta"])).frame
        let reading = try #require(bar.item(for: ids["Reading"])).frame
        let start = CGPoint(x: alpha.frame.midX, y: alpha.frame.midY)
        // Past the middle of the second item, and on the middle of the folder.
        let afterBeta = CGPoint(x: beta.maxX - 2, y: start.y)
        let onReading = CGPoint(x: reading.midX, y: start.y)
        let before = store.value
        let expected = try #require(
            BookmarkDrop.target(at: afterBeta.x, in: bar.dropGeometry, dragging: ids["Alpha"], tree: before)
        )
        let listed = children(of: bar).map { seen($0).identifier }

        var dragged: [Int: BookmarkID?] = [:]
        var marks: [Int: NSRect?] = [:]
        var shapes: [Int: BookmarkDropIndicator.Shape] = [:]
        var pressed: [Int: Bool] = [:]
        var dimmed: [Int: CGFloat] = [:]
        bar.nextPointerEvent = handing([
            try press(.leftMouseDragged, in: bar, at: CGPoint(x: start.x + 3, y: start.y)),
            try press(.leftMouseDragged, in: bar, at: afterBeta),
            try press(.leftMouseDragged, in: bar, at: onReading),
            try press(.leftMouseDragged, in: bar, at: afterBeta),
            try press(.leftMouseUp, in: bar, at: afterBeta),
        ]) { handed in
            dragged[handed] = bar.dragged
            marks[handed] = bar.dropIndicator.isHidden ? nil : bar.dropIndicator.frame
            shapes[handed] = bar.dropIndicator.shape
            pressed[handed] = alpha.button.interaction.contains(.pressed)
            dimmed[handed] = alpha.alphaValue
            // The mark is not one of the bar's elements.
            #expect(self.children(of: bar).map { self.seen($0).identifier } == listed)
        }
        bar.mouseDown(with: try press(.leftMouseDown, in: bar, at: start))

        // Three points is a press, which the item shows; past that the item is dragged.
        #expect(dragged == [0: nil, 1: nil, 2: ids["Alpha"], 3: ids["Alpha"], 4: ids["Alpha"]])
        #expect(pressed == [0: true, 1: true, 2: false, 3: false, 4: false])
        #expect(dimmed[1] == 1 && dimmed[2] == BookmarksBar.draggedAlpha)
        // A line two points wide in the middle of the space after the second item, as high as
        // the items; then a frame on the folder; then the line again.
        let line = NSRect(x: beta.maxX, y: beta.minY, width: 2, height: beta.height)
        #expect(reading.minX - beta.maxX == 2)
        #expect(marks == [0: nil, 1: nil, 2: line, 3: reading, 4: line])
        #expect(shapes[2] == .line && shapes[3] == .frame(radius: ItemButtonStyle.radius))

        // The release made exactly the move the rules gave for where the piece was held.
        #expect(drops == [expected])
        var moved = before
        try moved.move(ids["Alpha"], to: expected.folder, at: expected.index)
        #expect(store.value == moved)
        #expect(barTitles(of: browser) == ["Beta", "Alpha", "Reading"])
        #expect(opened == 0 && !bar.folders.isOpen)
        #expect(bar.dropIndicator.isHidden && bar.dropTarget == nil)
        #expect(bar.item(for: ids["Alpha"])?.alphaValue == 1)
        #expect(children(of: bar).map { seen($0).label } == ["Beta", "Alpha", "Reading"])

        // Dropped on the folder, the item goes to the folder's end.
        let item = try #require(bar.item(for: ids["Beta"]))
        let folder = try #require(bar.item(for: ids["Reading"])).frame
        let onFolder = CGPoint(x: folder.midX, y: folder.midY)
        bar.nextPointerEvent = handing([
            try press(.leftMouseDragged, in: bar, at: onFolder),
            try press(.leftMouseUp, in: bar, at: onFolder),
        ])
        bar.mouseDown(
            with: try press(.leftMouseDown, in: bar, at: CGPoint(x: item.frame.midX, y: item.frame.midY))
        )
        #expect(barTitles(of: browser) == ["Alpha", "Reading"])
        #expect(titles(in: ids["Reading"], of: browser) == ["Gamma", "Delta", "Work", "Beta"])
    }

    @Test func aPressOnABarItemThatStaysWithinTheThresholdOpensItAndEscapeGivesADragUp() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithBookmarks(in: browser)
        let bar = window.bookmarks.bar
        let store = browser.profile.bookmarks
        var opened: [String] = []
        bar.onOpen = { url, inNewTab in opened.append("\(url.path)\(inNewTab ? " in a new tab" : "")") }
        var drops = 0
        bar.onDrop = { _, _ in drops += 1 }
        let before = store.value
        func center(_ title: String) throws -> CGPoint {
            let frame = try #require(bar.item(for: ids[title])).frame
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        func follow(_ title: String, _ later: [NSEvent], observe: @escaping (Int) -> Void = { _ in }) throws {
            bar.nextPointerEvent = handing(later, observe: observe)
            bar.mouseDown(with: try press(.leftMouseDown, in: bar, at: try center(title)))
        }

        let alpha = try center("Alpha")
        let near = CGPoint(x: alpha.x + 3, y: alpha.y + 2)
        try follow(
            "Alpha",
            [try press(.leftMouseDragged, in: bar, at: near), try press(.leftMouseUp, in: bar, at: near)]
        )
        #expect(opened == ["/start"])
        // The release decides between this tab and a new one.
        try follow("Beta", [try press(.leftMouseUp, in: bar, at: try center("Beta"), modifiers: .command)])
        #expect(opened == ["/start", "/control in a new tab"])
        // A folder opens its list, and a second press closes it.
        let reading = try center("Reading")
        try follow("Reading", [try press(.leftMouseUp, in: bar, at: reading)])
        #expect(bar.folders.source == .folder(ids["Reading"]))
        try follow("Reading", [try press(.leftMouseUp, in: bar, at: reading)])
        #expect(!bar.folders.isOpen)
        #expect(opened.count == 2 && drops == 0 && store.value == before)

        // Escape ends the drag: nothing is shown, and the release that follows drops nothing.
        var marked: [Int: Bool] = [:]
        try follow(
            "Alpha",
            [
                try press(.leftMouseDragged, in: bar, at: reading),
                try escapeKeyDown(in: bar.window),
                try press(.leftMouseDragged, in: bar, at: reading),
                try press(.leftMouseUp, in: bar, at: reading),
            ]
        ) { marked[$0] = !bar.dropIndicator.isHidden && bar.dragged != nil }
        #expect(marked == [0: false, 1: true, 2: false, 3: false])
        #expect(opened.count == 2 && drops == 0 && store.value == before)
        #expect(bar.item(for: ids["Alpha"])?.alphaValue == 1)
        // The events running out before a release drops nothing either.
        try follow("Alpha", [try press(.leftMouseDragged, in: bar, at: reading)])
        #expect(drops == 0 && store.value == before && bar.dropIndicator.isHidden && bar.dragged == nil)
    }

    @Test func aTabDraggedOntoTheBarLeavesOneLinkThereAndStaysInTheStrip() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab, ids) = try windowWithBookmarks(in: browser)
        await load("/next", in: tab)
        // The second tab shows the start page, which the shell draws.
        let drawn = window.openTab(beside: tab, selected: false)
        let strip = window.tabStrip
        let bar = window.bookmarks.bar
        let store = browser.profile.bookmarks
        var moves = 0
        strip.onMove = { _ in moves += 1 }
        let order = window.strip.tabs.map(\.id)
        let beta = try #require(bar.item(for: ids["Beta"])).frame
        // Before the middle of the second item.
        let held = CGPoint(x: beta.minX + 2, y: bar.bounds.midY)
        let before = store.value
        let expected = try #require(
            BookmarkDrop.target(at: held.x, in: bar.dropGeometry, dragging: nil, tree: before)
        )
        #expect(expected.folder == before.bar && expected.index == 1)

        func drag(_ id: TabID, then later: (CGPoint) throws -> [NSEvent]) throws -> [Int: NSRect?] {
            let frame = try #require(strip.frame(of: id))
            let start = CGPoint(x: frame.midX, y: frame.midY)
            var marks: [Int: NSRect?] = [:]
            strip.nextPointerEvent = handing(
                [try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + 8, y: start.y))]
                    + (try later(start))
            ) { marks[$0] = bar.dropIndicator.isHidden ? nil : bar.dropIndicator.frame }
            strip.mouseDown(with: try press(.leftMouseDown, in: strip, at: start))
            #expect(!strip.isDragging)
            return marks
        }

        // Held over the bar, the line shows where the link would go; the release puts it there.
        // The tab had been dragged past the other tab first, and still ends where it began.
        var marks = try drag(tab.id) { start in
            [
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + 4000, y: start.y)),
                try press(.leftMouseDragged, in: bar, at: held),
                try press(.leftMouseUp, in: bar, at: held),
            ]
        }
        let line = NSRect(x: beta.minX - 2, y: beta.minY, width: 2, height: beta.height)
        #expect(marks == [0: nil, 1: nil, 2: nil, 3: line])
        var added = before
        let link = try #require(store.value.children(of: before.bar).first { before.node($0.id) == nil })
        #expect(link.url == tab.current && link.title == tab.title && link.url?.path == "/next")
        try added.add(link, to: expected.folder, at: expected.index)
        #expect(store.value == added)
        #expect(barTitles(of: browser) == ["Alpha", tab.title, "Beta", "Reading"])
        #expect(window.strip.tabs.map(\.id) == order && moves == 0)
        #expect(bar.dropIndicator.isHidden)

        // Brought back into the strip, the tab is the strip's again and no link is made.
        marks = try drag(tab.id) { start in
            [
                try press(.leftMouseDragged, in: bar, at: held),
                try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + 8, y: start.y)),
                try press(.leftMouseUp, in: strip, at: CGPoint(x: start.x + 8, y: start.y)),
            ]
        }
        #expect(marks == [0: nil, 1: nil, 2: line, 3: nil])
        // Escape over the bar gives the drag up.
        marks = try drag(tab.id) { _ in
            [
                try press(.leftMouseDragged, in: bar, at: held),
                try escapeKeyDown(in: bar.window),
                try press(.leftMouseUp, in: bar, at: held),
            ]
        }
        #expect(marks == [0: nil, 1: nil, 2: line, 3: nil])
        // A page the shell draws has no bookmark, so the bar does not take its tab. Released there
        // the tab leaves for a window of its own, as it does below any other part of the window.
        marks = try drag(drawn.id) { start in
            let below = CGPoint(x: bar.convert(start, from: strip).x, y: held.y)
            return [
                try press(.leftMouseDragged, in: bar, at: below), try press(.leftMouseUp, in: bar, at: below),
            ]
        }
        #expect(marks == [0: nil, 1: nil, 2: nil])
        #expect(store.value == added && moves == 0)
        #expect(window.strip.tabs.map(\.id) == [tab.id] && drawn.host !== window && drawn.host != nil)
    }

    private func temporaryFile(_ text: String) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(path: "export-\(UUID().uuidString).html")
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    @Test func importingAnExportedFileFillsTheEmptyBarAndFilesTheRestUnderTheDate() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let file = try temporaryFile(Self.exported)
        defer { try? FileManager.default.removeItem(at: file) }
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let folderTitle = BookmarkController.importFolderTitle(on: day)
        #expect(folderTitle.hasPrefix("Imported ") && folderTitle.contains("2027"))
        var asked = 0
        var alerts: [String] = []
        window.bookmarks.now = { day }
        window.bookmarks.chooseImportFile = { _, done in
            asked += 1
            done(file)
        }
        window.bookmarks.showAlert = { title, _, _ in alerts.append(title) }
        var changes = 0
        let observation = browser.profile.bookmarks.observe { _, _ in changes += 1 }
        defer { observation.cancel() }

        // The empty bar's action starts the same import as the menu command.
        #expect(window.bookmarks.bar.empty.action.accessibilityPerformPress())
        await window.bookmarks.importing?.value
        #expect(asked == 1 && alerts.isEmpty)
        // One change, so one write and one redraw.
        #expect(changes == 1)
        let tree = browser.profile.bookmarks.value
        #expect(tree.children(of: tree.bar).map(\.title) == ["One", "Reading"])
        let reading = try #require(tree.children(of: tree.bar).last)
        #expect(tree.children(of: reading.id).map(\.title) == ["Two & a half"])
        let imported = try #require(tree.children(of: tree.other).first)
        #expect(tree.children(of: tree.other).count == 1)
        #expect(imported.title == folderTitle && imported.added == day)
        #expect(tree.children(of: imported.id).map(\.title) == ["Three", "Work"])
        #expect(tree.children(of: imported.id).first?.url?.absoluteString == "https://example.org/three")
        #expect(window.bookmarks.bar.visibleItems.map(\.title) == ["One", "Reading"])
        #expect(!window.bookmarks.bar.other.isHidden)

        // The same file again finds a bar that is in use: its bar folder joins the day's folder,
        // and nothing that is already there is added twice.
        window.importBookmarks(nil)
        await window.bookmarks.importing?.value
        let again = browser.profile.bookmarks.value
        #expect(again.children(of: again.bar).map(\.title) == ["One", "Reading"])
        #expect(again.children(of: again.other).map(\.title) == [folderTitle])
        #expect(again.children(of: imported.id).map(\.title) == ["Three", "Work", "Toolbar"])
        window.importBookmarks(nil)
        await window.bookmarks.importing?.value
        #expect(browser.profile.bookmarks.value == again)
        #expect(asked == 3 && alerts.isEmpty)

        // A cancelled choice does nothing.
        window.bookmarks.chooseImportFile = { _, done in done(nil) }
        window.importBookmarks(nil)
        #expect(browser.profile.bookmarks.value == again)
    }

    @Test func anImportThatOnlyFillsTheBarLeavesNoEmptyFolderBehind() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let file = try temporaryFile(
            """
            <DL><p>
                <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">Toolbar</H3>
                <DL><p>
                    <DT><A HREF="https://example.org/one">One</A>
                </DL><p>
            </DL><p>
            """
        )
        defer { try? FileManager.default.removeItem(at: file) }
        window.bookmarks.chooseImportFile = { _, done in done(file) }
        window.importBookmarks(nil)
        await window.bookmarks.importing?.value
        let tree = browser.profile.bookmarks.value
        #expect(tree.children(of: tree.bar).map(\.title) == ["One"])
        #expect(tree.children(of: tree.other).isEmpty)
        #expect(window.bookmarks.bar.other.isHidden)
    }

    @Test func anImportThatCannotBeUsedShowsOneAlertAndLeavesTheTreeAlone() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        var alerts: [String] = []
        window.bookmarks.showAlert = { title, _, _ in alerts.append(title) }
        func runImport(of file: URL) async {
            window.bookmarks.chooseImportFile = { _, done in done(file) }
            window.importBookmarks(nil)
            await window.bookmarks.importing?.value
        }

        let missing = FileManager.default.temporaryDirectory.appending(
            path: "missing-\(UUID().uuidString).html"
        )
        await runImport(of: missing)
        #expect(alerts == [BookmarkController.importFailureText(.unreadable).title])

        // A file over the limit is refused by its size, before it is read.
        let large = try temporaryFile("")
        defer { try? FileManager.default.removeItem(at: large) }
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(BookmarkImport.maximumSize) + 1)
        try handle.close()
        await runImport(of: large)
        #expect(alerts.last == BookmarkController.importFailureText(.tooLarge).title)

        let empty = try temporaryFile("<p>Nothing to keep</p>")
        defer { try? FileManager.default.removeItem(at: empty) }
        await runImport(of: empty)
        #expect(alerts.last == BookmarkController.importFailureText(.empty).title)
        #expect(alerts.count == 3 && Set(alerts).count == 3)
        #expect(browser.profile.bookmarks.value == BookmarkTree())
    }

    // MARK: Accessibility

    @Test func theAccessibilityTreeNamesTheBarItsItemsItsListsAndTheEditPanel() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab, ids) = try windowWithBookmarks(in: browser)
        try browser.profile.bookmarks.update { try $0.add(Bookmark(folder: "Later"), to: $0.other, at: nil) }
        await load("/start", in: tab)
        let root = try #require(window.window?.contentView)
        let regions = NSAccessibility.unignoredChildren(from: [root]).compactMap { $0 as? NSObject }
        let bar = try #require(regions.first { seen($0).identifier == "bookmarks-bar" })

        let items = children(of: bar)
        #expect(
            items.map(seen) == [
                Seen(identifier: "bookmark-1", role: .button, label: "Alpha"),
                Seen(identifier: "bookmark-2", role: .button, label: "Beta"),
                Seen(identifier: "bookmark-3", role: .menuButton, label: "Reading"),
                Seen(identifier: "bookmarks-other", role: .menuButton, label: "Other bookmarks"),
            ]
        )
        let controls = items.compactMap { $0 as? NSAccessibilityProtocol }
        #expect(
            controls.map { $0.accessibilityValue() as? String } == [
                "https://example.test/start", "https://example.test/control", nil, nil,
            ]
        )
        // An item speaks for its button and title.
        #expect(items.allSatisfy { children(of: $0).isEmpty })
        #expect(controls.allSatisfy { $0.isAccessibilityEnabled() })
        #expect(controls.map { $0.isAccessibilityExpanded() } == [false, false, false, false])
        // A link shows the menu of a right click on it; pressing it opens it.
        #expect(controls[0].accessibilityPerformShowMenu())
        for _ in 0..<10 where KitMenu.shown == nil { await Task.yield() }
        #expect(KitMenu.shown?.automationIdentifier == KitMenu.Name.bookmark.identifier)
        KitMenu.dismiss()
        #expect(controls[1].accessibilityPerformPress())
        await settle(tab)
        #expect(tab.current?.path == "/control")

        // The star says whether the page is bookmarked.
        let star = try #require(descendants(of: root).first { seen($0).identifier == "bookmark-star" })
        #expect((star as? NSAccessibilityProtocol)?.accessibilityValue() as? Int == 1)
        #expect((star as? NSAccessibilityProtocol)?.isAccessibilityEnabled() == true)

        // A folder shows its menu, named after its button: a list of rows named by their places,
        // as in the panel, with the group action last.
        #expect(controls[2].accessibilityPerformShowMenu())
        #expect(controls.map { $0.isAccessibilityExpanded() } == [false, false, true, false])
        let level = try #require(window.bookmarks.bar.folders.levels.first)
        let panel = try #require(level.panel.window.contentView)
        let surface = try #require(NSAccessibility.unignoredChildren(from: [panel]).first as? NSObject)
        #expect(seen(surface) == Seen(identifier: "bookmark-3.menu", role: .group, label: "Reading"))
        let list = try #require(children(of: surface).first)
        #expect(seen(list) == Seen(identifier: "bookmark-3.menu.list", role: .menu, label: "Reading"))
        #expect(
            children(of: list).map(seen) == [
                Seen(identifier: "bookmark-row-3-1", role: .menuItem, label: "Gamma"),
                Seen(identifier: "bookmark-row-3-2", role: .menuItem, label: "Delta"),
                Seen(identifier: "bookmark-row-3-3", role: .menuItem, label: "Work"),
                Seen(identifier: "bookmark-3.open-all", role: .menuItem, label: "Open all in a tab group"),
            ]
        )
        let rows = children(of: list).compactMap { $0 as? NSAccessibilityProtocol }
        #expect(rows.map { $0.isAccessibilityEnabled() } == [true, true, true, true])
        // A folder inside opens a list named after its row, so the two lists share no name.
        #expect(rows[2].accessibilityPerformPress())
        let nested = try #require(window.bookmarks.bar.folders.levels.last)
        #expect(nested.panel.automationIdentifier == "bookmark-row-3-3.menu")
        #expect(
            seen(nested.list)
                == Seen(identifier: "bookmark-row-3-3.menu.list", role: .menu, label: "Work")
        )
        #expect(
            children(of: nested.list).map { seen($0).identifier } == [
                "bookmark-row-3-3-1", "bookmark-row-3-3.open-all",
            ]
        )
        let manage = try #require(
            controls[2].accessibilityCustomActions()?.first { $0.name == "Manage Folder" }
        )
        #expect(manage.handler?() == true)
        for _ in 0..<10 where KitMenu.shown == nil { await Task.yield() }
        #expect(!window.bookmarks.bar.folders.isOpen)
        #expect(KitMenu.shown?.levels.first?.view.items.contains { $0.title == "Rename…" } == true)
        KitMenu.dismiss()

        // The other root is a folder like any other.
        #expect(controls[3].accessibilityPerformPress())
        #expect(controls.map { $0.isAccessibilityExpanded() } == [false, false, false, true])
        #expect(window.bookmarks.bar.folders.levels.first?.list.rows.first?.title == "Later")

        // The edit panel is one group holding its fields and buttons in reading order.
        window.bookmarks.edit(ids["Alpha"])
        let editor = try #require(window.bookmarks.editor)
        #expect(!window.bookmarks.bar.folders.isOpen)
        let editorRoot = try #require(editor.panel.window.contentView)
        let group = try #require(NSAccessibility.unignoredChildren(from: [editorRoot]).first as? NSObject)
        #expect(
            seen(group) == Seen(identifier: "bookmark-editor", role: .group, label: "Edit Bookmark")
        )
        let parts = children(of: group)
        #expect(
            parts.map(seen) == [
                Seen(identifier: "bookmark-title-field", role: .textField, label: "Title"),
                Seen(identifier: "bookmark-url-field", role: .textField, label: "Address"),
                Seen(identifier: "bookmark-remove", role: .button, label: "Remove"),
                Seen(identifier: "bookmark-cancel", role: .button, label: "Cancel"),
                Seen(identifier: "bookmark-done", role: .button, label: "Done"),
            ]
        )
        let fields = parts.prefix(2).compactMap { $0 as? NSAccessibilityProtocol }
        #expect(fields.map { $0.accessibilityValue() as? String } == ["Alpha", "https://example.test/start"])
        // Done commits what the fields hold.
        editor.title.text = "First of all"
        #expect((parts[4] as? NSAccessibilityProtocol)?.accessibilityPerformPress() == true)
        #expect(!editor.panel.isShown)
        #expect(barTitles(of: browser).first == "First of all")
        #expect(children(of: bar).first.map(seen)?.label == "First of all")
    }
}
