import AppKit
import Interface
import Profile
import Testing
import Workspace

@testable import Browser

@Suite("Bookmarks panel layout")
struct BookmarksPanelLayoutTests {
    @Test func rowsAreFoundByTheirHeightBelowTheTopOfTheTree() {
        // Rows are 28 high with 2 between them, so the second starts 30 down.
        let layout = BookmarksPanelLayout.self
        #expect(
            layout.rowFrame(index: 0, width: 219, height: 88) == CGRect(x: 0, y: 60, width: 219, height: 28)
        )
        #expect(
            layout.rowFrame(index: 2, width: 219, height: 88) == CGRect(x: 0, y: 0, width: 219, height: 28)
        )
        let cases: [(CGFloat, Int?)] = [
            (-1, nil), (0, 0), (27.5, 0), (28, nil), (29.5, nil), (30, 1), (60, 2), (87.5, 2), (88, nil),
            (90, nil),
        ]
        for (depth, index) in cases {
            #expect(layout.rowIndex(atDepth: depth, count: 3) == index, "\(depth)")
        }
        #expect(layout.rowIndex(atDepth: 0, count: 0) == nil)
        // The rows start 44 below the top of the panel: 12, the 22 point heading, 8 and 2.
        #expect(layout.contentTop == 44)
    }

    @Test func theTreeListsTheBarThenTheOtherRootAndNamesRowsByTheirPlace() throws {
        var tree = BookmarkTree()
        #expect(BookmarksPanelLayout.nodes(of: tree).isEmpty)
        let link = Bookmark(title: "", url: try #require(URL(string: "https://example.org/a")))
        let folder = Bookmark(folder: "Work")
        let inner = Bookmark(title: "Notes", url: try #require(URL(string: "https://example.org/b")))
        let later = Bookmark(title: "Later", url: try #require(URL(string: "https://example.org/c")))
        try tree.add(link, to: tree.bar, at: nil)
        try tree.add(folder, to: tree.bar, at: nil)
        try tree.add(inner, to: folder.id, at: nil)
        var nodes = BookmarksPanelLayout.nodes(of: tree)
        #expect(nodes.map(\.title) == ["example.org", "Work"])
        #expect(nodes.map(\.identifier) == ["bookmark-row-1", "bookmark-row-2"])
        #expect(nodes.map(\.isFolder) == [false, true])
        #expect(nodes[0].leading == BookmarkLook.leading(of: link) && nodes[1].leading == .icon(.folder))
        #expect(nodes[1].children?.map(\.identifier) == ["bookmark-row-2-1"])
        #expect(nodes[1].children?.first?.id == AnyHashable(inner.id))

        try tree.add(later, to: tree.other, at: nil)
        nodes = BookmarksPanelLayout.nodes(of: tree)
        #expect(nodes.map(\.title) == ["example.org", "Work", "Other bookmarks"])
        #expect(nodes[2].id == AnyHashable(tree.other) && nodes[2].identifier == "bookmark-row-other")
        #expect(nodes[2].children?.map(\.identifier) == ["bookmark-row-other-1"])
        // An empty folder is still a folder, with nothing in it.
        tree.remove(inner.id)
        #expect(BookmarksPanelLayout.nodes(of: tree)[1].children?.isEmpty == true)
    }
}

@Suite("Bookmark drops on the panel's tree")
struct BookmarkTreeDropTests {
    /// Every folder open but the other root: rows of 28 every 30 points, a level every 20 from 28.
    private func rows(_ made: DropTree, otherIsOpen: Bool = false) -> [BookmarkDrop.Row] {
        var rows = [
            ("First", 0, false), ("Folder", 0, true), ("Inner", 1, false), ("Nested", 1, true),
            ("Deep", 2, false), ("Last", 0, false), ("other", 0, otherIsOpen),
        ]
        if otherIsOpen { rows.append(("Later", 1, false)) }
        return rows.map { BookmarkDrop.Row(id: made[$0.0], depth: $0.1, isOpen: $0.2) }
    }

    @Test(arguments: [
        // A new link goes above a row in its upper half and below it in its lower half.
        Landing(y: -5, folder: "bar", index: 0, line: -1),
        Landing(y: 13, folder: "bar", index: 0, line: -1),
        Landing(y: 15, folder: "bar", index: 1, line: 29),
        // The folder's row is 30 to 58. Its first and last quarter belong to the spaces beside it,
        // and under an open folder the space is the start of what it holds.
        Landing(y: 36, folder: "bar", index: 1, line: 29),
        Landing(y: 37, folder: "Folder", index: 2),
        Landing(y: 51, folder: "Folder", index: 2),
        Landing(y: 52, folder: "Folder", index: 0, line: 59, depth: 1),
        Landing(y: 75, folder: "Folder", index: 1, line: 89, depth: 1),
        Landing(y: 97, folder: "Nested", index: 1),
        Landing(y: 112, folder: "Nested", index: 0, line: 119, depth: 2),
        // Under the last row of two open folders the space belongs to three levels. The piece takes
        // the deepest whose marks start at or before the pointer: 68, 48 and 28.
        Landing(y: 135, folder: "Nested", index: 1, line: 149, depth: 2),
        Landing(x: 68, y: 135, folder: "Nested", index: 1, line: 149, depth: 2),
        Landing(x: 67, y: 135, folder: "Folder", index: 2, line: 149, depth: 1),
        Landing(x: 48, y: 135, folder: "Folder", index: 2, line: 149, depth: 1),
        Landing(x: 47, y: 135, folder: "bar", index: 2, line: 149),
        Landing(x: 0, y: 148.5, folder: "bar", index: 2, line: 149),
        Landing(y: 170, folder: "bar", index: 3, line: 179),
        // The other root's row is not in the bar: above it is the end of the bar, and on it and
        // under it is the other root.
        Landing(y: 181, folder: "bar", index: 3, line: 179),
        Landing(y: 195, folder: "other", index: 1),
        Landing(y: 205, folder: "other", index: 1),
        Landing(y: 500, folder: "other", index: 1),
        // A bookmark that moves toward the end of its folder leaves its place first.
        Landing(y: 170, dragging: "Folder", folder: "bar", index: 2, line: 179),
        Landing(x: 48, y: 135, dragging: "Inner", folder: "Folder", index: 1, line: 149, depth: 1),
        Landing(y: 52, dragging: "Deep", folder: "Folder", index: 0, line: 59, depth: 1),
        Landing(x: 0, y: 135, dragging: "Nested", folder: "bar", index: 2, line: 149),
        Landing(y: 195, dragging: "Folder", folder: "other", index: 1),
        Landing(y: 205, dragging: "Last", folder: "other", index: 1),
        // A folder goes neither into itself nor into a folder it holds, at any level.
        Landing(y: 45, dragging: "Folder"),
        Landing(y: 52, dragging: "Folder"),
        Landing(y: 97, dragging: "Folder"),
        Landing(y: 112, dragging: "Folder"),
        Landing(x: 48, y: 135, dragging: "Folder"),
        Landing(y: 135, dragging: "Nested"),
        // The spaces on either side of a bookmark, and the end of the folder it is last in, would
        // leave it where it is.
        Landing(y: 13, dragging: "First"),
        Landing(y: 15, dragging: "First"),
        Landing(x: 0, y: 135, dragging: "Folder"),
        Landing(y: 37, dragging: "Nested"),
        Landing(y: 195, dragging: "Later"),
    ])
    func aPieceHeldOverTheTreeLandsBetweenRowsAtALevelOrInTheFolderUnderIt(_ held: Landing) throws {
        let made = try DropTree()
        let target = BookmarkDrop.target(
            at: CGPoint(x: held.x, y: held.y),
            in: rows(made),
            dragging: held.dragging.map { made[$0] },
            tree: made.tree
        )
        #expect(target == held.expected(in: made))
    }

    @Test func theSpaceUnderWhatTheOtherRootHoldsIsItsEndAndAnEmptyTreeTakesALinkAtTheStartOfTheBar() throws {
        let made = try DropTree()
        // The other root's link is the eighth row, so the space under it is 240 down.
        for x in [CGFloat(0), 200] {
            #expect(
                BookmarkDrop.target(
                    at: CGPoint(x: x, y: 230),
                    in: rows(made, otherIsOpen: true),
                    dragging: nil,
                    tree: made.tree
                ) == BookmarkDrop.Target(folder: made["other"], index: 1, mark: .line(at: 239, depth: 1))
            )
        }
        let empty = BookmarkTree()
        #expect(
            BookmarkDrop.target(at: CGPoint(x: 90, y: 10), in: [], dragging: nil, tree: empty)
                == BookmarkDrop.Target(folder: empty.bar, index: 0, mark: .line(at: -1, depth: 0))
        )
    }

    @Test func everyPlaceTheRulesGiveIsAMoveTheTreeAccepts() throws {
        let made = try DropTree()
        for name in ["First", "Folder", "Inner", "Nested", "Deep", "Last", "Later"] {
            for y in stride(from: CGFloat(-10), through: 260, by: 3.5) {
                for x in [CGFloat(0), 50, 70, 200] {
                    guard
                        let target = BookmarkDrop.target(
                            at: CGPoint(x: x, y: y),
                            in: rows(made, otherIsOpen: true),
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
                    #expect(moved != made.tree, "\(name) at \(x), \(y)")
                }
            }
        }
    }
}

/// Delays that end when a test says so.
@MainActor
final class ManualDelays: DelayScheduler {
    private var waiting: [(id: Int, delay: TimeInterval, work: @MainActor () -> Void)] = []
    private var made = 0

    var delays: [TimeInterval] { waiting.map(\.delay) }

    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> DelayedWork {
        made += 1
        let id = made
        waiting.append((id, delay, work))
        return DelayedWork { [weak self] in self?.waiting.removeAll { $0.id == id } }
    }

    func end() {
        let ended = waiting
        waiting = []
        for item in ended { item.work() }
    }
}

/// The bookmarks a test made, by title.
private struct Made {
    var ids: [String: BookmarkID] = [:]

    subscript(title: String) -> BookmarkID { ids[title]! }
}

/// The bookmarks panel in a window, in the same series as the other AppKit cases.
extension ViewportTests {
    private func settle(_ tab: BrowserTab) async {
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.loading?.value
        await tab.viewport.pageTasks?.value
        await tab.viewport.drawing?.value
    }

    private func link(_ title: String, _ path: String) throws -> Bookmark {
        Bookmark(title: title, url: try #require(URL(string: "https://example.test\(path)")))
    }

    /// A window with the panel open over a bar of two links and then a folder with two links and a
    /// folder of one.
    private func windowWithPanel(
        in browser: Browser
    ) throws -> (window: BrowserWindow, tab: BrowserTab, ids: Made) {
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
            try add(link("Epsilon", "/actions"), to: try #require(ids["Work"]))
        }
        browser.profile.settings.update { $0.bookmarksPosition = .side }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        return (window, tab, Made(ids: ids))
    }

    private func titles(in folder: BookmarkID, of browser: Browser) -> [String] {
        browser.profile.bookmarks.value.children(of: folder).map(\.title)
    }

    private func barTitles(of browser: Browser) -> [String] {
        titles(in: browser.profile.bookmarks.value.bar, of: browser)
    }

    private func shownTitles(in panel: BookmarksPanel) -> [String] { panel.tree.rows.map(\.node.title) }

    /// The row of the tree with a title, as assistive technology meets it.
    private func row(_ title: String, in panel: BookmarksPanel) throws -> NSAccessibilityProtocol {
        let found = children(of: panel.tree).first { seen($0).label == title }
        return try #require(found as? NSAccessibilityProtocol, "no row \(title)")
    }

    /// Send a key to the tree, as the window does while the tree has the keyboard.
    private func press(
        _ key: UInt16,
        _ modifiers: NSEvent.ModifierFlags = [],
        in panel: BookmarksPanel
    ) throws {
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: panel.window?.windowNumber ?? 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: key
            )
        )
        panel.currentEvent = { event }
        defer { panel.currentEvent = { nil } }
        panel.tree.keyDown(with: event)
    }

    private func pointerEvent(
        _ type: NSEvent.EventType,
        at point: NSPoint,
        in view: NSView,
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type,
                location: view.convert(point, to: nil),
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: view.window?.windowNumber ?? 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
    }

    /// Whether a bookmark's menu has a command and would run it. Nil when the menu lacks it.
    private func offers(_ title: String, for id: BookmarkID?, in window: BrowserWindow) -> Bool? {
        window.bookmarks.menu(for: id).items.first { $0.title == title }.map { item in
            (item.target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
        }
    }

    /// Choose a command of a bookmark's menu. It fails when the item is missing or disabled.
    private func choose(_ title: String, for id: BookmarkID?, in window: BrowserWindow) throws {
        try #require(offers(title, for: id, in: window) == true, "\(title) is missing or disabled")
        let item = try #require(window.bookmarks.menu(for: id).items.first { $0.title == title })
        #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
    }

    private var down: UInt16 { 125 }
    private var up: UInt16 { 126 }
    private var left: UInt16 { 123 }
    private var right: UInt16 { 124 }
    private var returnKey: UInt16 { 36 }
    private var deleteKey: UInt16 { 51 }
    private var forwardDelete: UInt16 { 117 }

    // MARK: Layout and the toggle

    @Test func theSidePositionPutsThePanelBesideThePageAtTheStoredWidth() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let controller = try #require(tab.host as? BrowserWindow)
        let window = try #require(controller.window as? ChromeWindow)
        let content = try #require(window.contentView)
        let panel = controller.bookmarks.panel
        let pages = try #require(tab.viewport.superview)
        func regions() -> [String] {
            NSAccessibility.unignoredChildren(from: [content]).compactMap {
                ($0 as? NSObject).map(seen)?.identifier
            }
        }
        let size = content.bounds.size
        let top = window.stripHeight + ChromeLayout.toolbarHeight + 1
        // The host's screen decides how wide the window is, so the page's share is what is left.
        try #require(size.width > 600)
        #expect(panel.superview == nil)

        browser.profile.settings.update { $0.bookmarksPosition = .side }
        #expect(controller.bookmarksPosition == .side)
        #expect(regions() == ["tab-strip", "toolbar", "bookmarks-panel", "page-container"])
        #expect(controller.bookmarks.bar.superview == nil)
        // The panel is 236 wide under the rule, and the page takes the rest beside it.
        #expect(panel.frame == CGRect(x: 0, y: top, width: 236, height: size.height - top))
        #expect(pages.frame == CGRect(x: 236, y: top, width: size.width - 236, height: size.height - top))
        #expect(tab.viewport.frame.size == pages.frame.size)

        // The heading starts 16 in and 12 down, with its 22 point button at the other end; the
        // rows are 8 from the panel's edge and from its rule, which is the last point of the panel.
        #expect(panel.heading.frame.minX == 14 && panel.heading.text == "Bookmarks")
        #expect(panel.addFolder.frame == CGRect(x: 197, y: 12, width: 22, height: 22))
        #expect(abs(panel.heading.frame.midY - panel.addFolder.frame.midY) <= 0.5)
        #expect(panel.empty.frame.origin == CGPoint(x: 16, y: 52) && panel.empty.frame.width == 203)
        let rule = try #require(panel.subviews.last as? Separator)
        #expect(rule.axis == .vertical)
        #expect(rule.frame == CGRect(x: 235, y: 0, width: 1, height: panel.bounds.height))

        // The stored width moves the page at once, inside the range the window allows.
        browser.profile.settings.update { $0.sidePanelWidth = 300 }
        #expect(panel.frame.width == 300 && pages.frame.minX == 300 && pages.frame.width == size.width - 300)
        browser.profile.settings.update { $0.sidePanelWidth = 20 }
        #expect(panel.frame.width == 180 && pages.frame.width == size.width - 180)
        browser.profile.settings.update { $0.sidePanelWidth = 4000 }
        #expect(panel.frame.width == 480 && pages.frame.width == size.width - 480)
        browser.profile.settings.update { $0.sidePanelWidth = 236 }

        // Leaving the side gives the bar its place again and the page its width.
        browser.profile.settings.update { $0.bookmarksPosition = .bottom }
        #expect(panel.superview == nil)
        #expect(regions() == ["tab-strip", "toolbar", "page-container", "bookmarks-bar"])
        #expect(pages.frame.minX == 0 && pages.frame.width == size.width)
    }

    @Test func theToolbarToggleAndTheSettingAgreeAndTheToggleReturnsToThePositionBefore() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let settings = browser.profile.settings
        let toggle = window.toolbar.bookmarksPanel
        func state() -> [String] {
            [
                "\(settings.value.bookmarksPosition)", "\(window.bookmarksPosition)",
                toggle.isOn ? "on" : "off",
            ]
        }
        #expect(toggle.isEnabled && toggle.accessibilityIdentifier() == "bookmarks-panel-toggle")
        #expect(state() == ["top", "top", "off"])
        #expect(toggle.accessibilityValue() as? Int == 0)

        // The button writes the setting, and shows as on while the panel is open.
        #expect(toggle.accessibilityPerformPress())
        #expect(state() == ["side", "side", "on"])
        #expect(toggle.accessibilityValue() as? Int == 1)
        #expect(
            IconButtonStyle.resolve(toggle.state, toggle.interfaceTheme).ink
                == toggle.interfaceTheme.palette.accent
        )
        #expect(window.bookmarks.panel.superview != nil)
        #expect(toggle.accessibilityPerformPress())
        #expect(state() == ["top", "top", "off"])

        // The setting moves the button, and the button goes back to where the bookmarks were.
        for position in [Settings.BookmarksPosition.bottom, .hidden, .top] {
            settings.update { $0.bookmarksPosition = position }
            #expect(state() == ["\(position)", "\(position)", "off"])
            settings.update { $0.bookmarksPosition = .side }
            #expect(state() == ["side", "side", "on"])
            #expect(window.positionWithoutPanel == position)
            window.toggleBookmarksPanel(nil)
            #expect(state() == ["\(position)", "\(position)", "off"])
            window.toggleBookmarksPanel(nil)
            #expect(state() == ["side", "side", "on"])
        }

        // The command is Option-Command-B, checked while the panel is open.
        let menu = try #require(MenuCommands.mainMenu().main.items.first { $0.title == "Bookmarks" }?.submenu)
        let item = try #require(menu.items.first { $0.title == "Bookmarks Panel" })
        #expect(item.action == #selector(BrowserWindow.toggleBookmarksPanel(_:)))
        #expect(item.keyEquivalent == "b" && item.keyEquivalentModifierMask == [.command, .option])
        #expect(window.validateMenuItem(item) && item.state == .on)
        window.toggleBookmarksPanel(item)
        #expect(window.validateMenuItem(item) && item.state == .off)
        #expect(state() == ["top", "top", "off"])

        // Shift-Command-B hides the bookmarks from wherever they show and puts them back there.
        let show = try #require(menu.items.first { $0.title == "Show Bookmarks Bar" })
        #expect(show.action == #selector(BrowserWindow.toggleBookmarksBar(_:)))
        #expect(show.keyEquivalent == "b" && show.keyEquivalentModifierMask == [.command, .shift])
        for position in [Settings.BookmarksPosition.top, .bottom, .side] {
            settings.update { $0.bookmarksPosition = position }
            #expect(window.validateMenuItem(show) && show.state == .on)
            window.toggleBookmarksBar(show)
            #expect(settings.value.bookmarksPosition == .hidden)
            #expect(window.validateMenuItem(show) && show.state == .off)
            window.toggleBookmarksBar(show)
            #expect(settings.value.bookmarksPosition == position)
        }
        // Hiding and showing the panel this way keeps where it returns to when it closes.
        settings.update { $0.bookmarksPosition = .bottom }
        settings.update { $0.bookmarksPosition = .side }
        window.toggleBookmarksBar(show)
        window.toggleBookmarksBar(show)
        #expect(settings.value.bookmarksPosition == .side)
        window.toggleBookmarksPanel(nil)
        #expect(settings.value.bookmarksPosition == .bottom)
        settings.update { $0.bookmarksPosition = .top }

        // A window opened while the panel shows has no earlier position, so it returns to the top.
        settings.update { $0.bookmarksPosition = .bottom }
        settings.update { $0.bookmarksPosition = .side }
        let second = browser.openWindow()
        #expect(second.bookmarksPosition == .side && second.toolbar.bookmarksPanel.isOn)
        #expect(second.positionWithoutPanel == .top && window.positionWithoutPanel == .bottom)
        second.toggleBookmarksPanel(nil)
        #expect(state() == ["top", "top", "off"])
        #expect(!second.toolbar.bookmarksPanel.isOn && second.bookmarks.panel.superview == nil)
    }

    // MARK: Tree

    @Test func thePanelMirrorsTheBookmarkTreeAndKeepsItsOpenFoldersThroughChanges() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithPanel(in: browser)
        let panel = window.bookmarks.panel
        let store = browser.profile.bookmarks
        let reading = ids["Reading"]
        let work = ids["Work"]
        func depths() -> [Int] { panel.tree.rows.map(\.depth) }

        #expect(shownTitles(in: panel) == ["Alpha", "Beta", "Reading"])
        #expect(panel.expanded.isEmpty && panel.selected == nil)
        #expect(panel.empty.isHidden)
        #expect(panel.tree.rows.map(\.node.leading)[2] == .icon(.folder))
        #expect(
            panel.tree.rows.map(\.node.leading)[0] == BookmarkLook.leading(of: try link("Alpha", "/start"))
        )

        // A press opens a folder, and the folder inside it opens the same way.
        #expect(try row("Reading", in: panel).accessibilityPerformPress())
        #expect(shownTitles(in: panel) == ["Alpha", "Beta", "Reading", "Gamma", "Delta", "Work"])
        #expect(depths() == [0, 0, 0, 1, 1, 1])
        #expect(panel.selected == reading && panel.expanded == [reading])
        #expect(try row("Work", in: panel).accessibilityPerformPress())
        #expect(shownTitles(in: panel).last == "Epsilon" && depths().last == 2)
        #expect(panel.expanded == [reading, work])
        // Rows are 28 high and 2 apart, as wide as the panel leaves, and the panel finds them
        // where the tree put them.
        let views = children(of: panel.tree).compactMap { $0 as? NSView }
        #expect(views.count == 7)
        let found = panel.tree.rows.map { row in (row.node.id.base as? BookmarkID).flatMap(panel.rowFrame) }
        #expect(views.map(\.frame) == found)
        #expect(views[0].frame.size == CGSize(width: 219, height: 28))
        #expect(views[0].frame.minY - views[1].frame.minY == 30)
        #expect(panel.tree.convert(views[0].frame, to: panel).origin == CGPoint(x: 8, y: 44))
        let fourth = panel.tree.convert(NSPoint(x: views[3].frame.midX, y: views[3].frame.midY), to: panel)
        #expect(panel.bookmark(at: fourth) == ids["Gamma"])
        #expect(panel.bookmark(at: NSPoint(x: fourth.x, y: fourth.y + 15)) == nil)
        #expect(panel.bookmark(at: NSPoint(x: 100, y: 20)) == nil)

        // The store's changes show at once: a rename, a move, a new link and the other root.
        let (gamma, beta, delta) = (ids["Gamma"], ids["Beta"], ids["Delta"])
        store.update { $0.rename(gamma, "Third") }
        store.update { _ = $0.moveWithinParent(beta, by: -1) }
        try store.update { try $0.add(try link("Zeta", "/tab"), to: reading, at: 0) }
        #expect(
            shownTitles(in: panel) == [
                "Beta", "Alpha", "Reading", "Zeta", "Third", "Delta", "Work", "Epsilon",
            ]
        )
        #expect(panel.expanded == [reading, work] && panel.selected == work)
        let later = Bookmark(folder: "Later")
        try store.update { tree in
            try tree.add(later, to: tree.other, at: nil)
            try tree.add(try link("Eta", "/page"), to: later.id, at: nil)
        }
        #expect(shownTitles(in: panel).suffix(2) == ["Epsilon", "Other bookmarks"])
        let other = store.value.other
        #expect(try row("Other bookmarks", in: panel).accessibilityPerformPress())
        #expect(shownTitles(in: panel).suffix(2) == ["Other bookmarks", "Later"])
        #expect(depths().suffix(2) == [0, 1])

        // The open folders outlive the panel's time out of the window.
        browser.profile.settings.update { $0.bookmarksPosition = .top }
        #expect(panel.superview == nil)
        store.update { $0.rename(delta, "Fourth") }
        browser.profile.settings.update { $0.bookmarksPosition = .side }
        #expect(panel.expanded == [reading, work, other])
        #expect(shownTitles(in: panel).contains("Fourth") && shownTitles(in: panel).contains("Epsilon"))

        // A folder that is removed is forgotten, with the folders inside it, and the other root
        // leaves with its last bookmark.
        store.update { tree in
            tree.remove(reading)
            tree.remove(later.id)
        }
        #expect(shownTitles(in: panel) == ["Beta", "Alpha"])
        #expect(panel.expanded == [other])
        // The selected row went, so the last row left is selected.
        #expect(panel.selected == ids["Alpha"])
    }

    @Test func rowsAreSelectedOpenedAndActivatedWithThePointerAndTheKeyboard() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab, ids) = try windowWithPanel(in: browser)
        let panel = window.bookmarks.panel
        let tree = panel.tree
        func selected() -> String? {
            panel.selected.flatMap { browser.profile.bookmarks.value.node($0)?.title }
        }
        func click(_ title: String, _ modifiers: NSEvent.ModifierFlags = []) throws {
            let id = try #require(tree.rows.first { $0.node.title == title }?.node.id.base as? BookmarkID)
            let frame = try #require(panel.rowFrame(for: id))
            let point = NSPoint(x: frame.midX, y: frame.midY)
            let press = try pointerEvent(.leftMouseDown, at: point, in: tree, modifiers: modifiers)
            let release = try pointerEvent(.leftMouseUp, at: point, in: tree, modifiers: modifiers)
            panel.currentEvent = { release }
            defer { panel.currentEvent = { nil } }
            tree.mouseDown(with: press)
            tree.mouseUp(with: release)
        }

        // A click on a link selects it and opens it in the selected tab.
        try click("Beta")
        await settle(tab)
        #expect(selected() == "Beta")
        #expect(tab.current?.path == "/control" && browser.tabs.count == 1)
        #expect(
            TreeViewStyle.resolve(tree.state(of: tree.selectedID!), tree.interfaceTheme).fill
                == tree.interfaceTheme.palette.hover
        )
        // With Command held it opens in a new tab beside it, which is selected.
        try click("Alpha", .command)
        #expect(browser.tabs.count == 2 && window.selectedTab !== tab)
        let second = try #require(window.selectedTab)
        await settle(second)
        #expect(second.current?.path == "/start" && tab.current?.path == "/control")
        // A click on a folder opens it and opens no page.
        try click("Reading")
        #expect(selected() == "Reading" && panel.expanded == [ids["Reading"]])
        #expect(browser.tabs.count == 2)
        try click("Reading")
        #expect(panel.expanded.isEmpty)

        // Down and Up move through the rows shown and stop at the ends.
        tree.selectedID = nil
        try press(down, in: panel)
        #expect(selected() == "Alpha")
        try press(down, in: panel)
        try press(down, in: panel)
        try press(down, in: panel)
        #expect(selected() == "Reading")
        try press(up, in: panel)
        #expect(selected() == "Beta")
        try press(up, in: panel)
        try press(up, in: panel)
        #expect(selected() == "Alpha")

        // Right opens the selected folder and Left closes it; neither does anything to a link.
        try press(right, in: panel)
        #expect(panel.expanded.isEmpty)
        try press(down, in: panel)
        try press(down, in: panel)
        try press(right, in: panel)
        #expect(panel.expanded == [ids["Reading"]])
        #expect(shownTitles(in: panel) == ["Alpha", "Beta", "Reading", "Gamma", "Delta", "Work"])
        try press(right, in: panel)
        #expect(shownTitles(in: panel).count == 6)
        try press(left, in: panel)
        #expect(panel.expanded.isEmpty && selected() == "Reading")
        try press(left, in: panel)
        #expect(panel.expanded.isEmpty)

        // Return opens the selected link in the selected tab, and in a new tab with Command.
        try press(right, in: panel)
        try press(down, in: panel)
        #expect(selected() == "Gamma")
        try press(returnKey, in: panel)
        await settle(second)
        #expect(second.current?.path == "/next" && browser.tabs.count == 2)
        try press(down, in: panel)
        try press(returnKey, .command, in: panel)
        #expect(browser.tabs.count == 3)
        let third = try #require(window.selectedTab)
        await settle(third)
        #expect(third.current?.path == "/links" && second.current?.path == "/next")
        // Return on a folder opens and closes it.
        try press(down, in: panel)
        #expect(selected() == "Work")
        try press(returnKey, in: panel)
        #expect(shownTitles(in: panel).last == "Epsilon")
        try press(returnKey, in: panel)
        #expect(shownTitles(in: panel).last == "Work")
        #expect(browser.tabs.count == 3)
    }

    /// A point on a shown row, a part of the row's height down from its top, in the tree's coordinates.
    private func point(on id: BookmarkID, _ part: CGFloat, in panel: BookmarksPanel) throws -> NSPoint {
        let frame = try #require(panel.rowFrame(for: id))
        return NSPoint(x: frame.minX + 90, y: frame.maxY - part * frame.height)
    }

    @Test func aRowDraggedOverTheTreeIsDroppedWhereTheRulesSayAndAFolderItIsHeldOnOpens() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithPanel(in: browser)
        let panel = window.bookmarks.panel
        let tree = panel.tree
        let store = browser.profile.bookmarks
        let delays = ManualDelays()
        panel.scheduler = delays
        var opened = 0
        panel.onOpen = { _, _ in opened += 1 }
        var drops: [BookmarkDrop.Target] = []
        let forward = panel.onDrop
        panel.onDrop = { id, target in
            drops.append(target)
            forward(id, target)
        }
        #expect(shownTitles(in: panel) == ["Alpha", "Beta", "Reading"])
        let start = try point(on: ids["Alpha"], 0.5, in: panel)
        // In the lower half of the second row, and on the middle of the closed folder's row.
        let underBeta = try point(on: ids["Beta"], 0.8, in: panel)
        let onReading = try point(on: ids["Reading"], 0.5, in: panel)
        let before = store.value
        // The folder's row stays where it is in the window when the folder opens.
        let heldOnReading = tree.convert(onReading, to: nil)
        func rules(at point: NSPoint) -> BookmarkDrop.Target? {
            BookmarkDrop.target(
                at: panel.dropPoint(at: panel.convert(point, from: nil)),
                in: panel.dropRows,
                dragging: ids["Alpha"],
                tree: before
            )
        }
        let between = try #require(rules(at: tree.convert(underBeta, to: nil)))
        #expect(between.folder == before.bar && between.index == 1)

        var targets: [Int: BookmarkDrop.Target?] = [:]
        var marks: [Int: NSRect?] = [:]
        var waits: [Int: [TimeInterval]] = [:]
        var shown: [Int: [String]] = [:]
        var expected: BookmarkDrop.Target?
        panel.nextPointerEvent = handing([
            try press(.leftMouseDragged, in: tree, at: NSPoint(x: start.x + 3, y: start.y)),
            try press(.leftMouseDragged, in: tree, at: underBeta),
            try press(.leftMouseDragged, in: tree, at: onReading),
            try press(.leftMouseDragged, in: tree, at: underBeta),
            try press(.leftMouseDragged, in: tree, at: onReading),
            try press(.leftMouseUp, in: tree, at: onReading),
        ]) { handed in
            targets[handed] = panel.dropTarget
            marks[handed] = panel.dropIndicator.isHidden ? nil : panel.dropIndicator.frame
            waits[handed] = delays.delays
            if handed == 5 {
                // The piece has stayed on the folder for the whole wait.
                delays.end()
                expected = rules(at: heldOnReading)
            }
            shown[handed] = self.shownTitles(in: panel)
            // The mark is not one of the panel's elements.
            #expect(!self.descendants(of: panel).contains { self.seen($0).identifier == "bookmark-drop" })
        }
        panel.mouseDown(with: try press(.leftMouseDown, in: tree, at: start))

        let into = BookmarkDrop.Target(folder: ids["Reading"], index: 3, mark: .folder(ids["Reading"]))
        #expect(targets == [0: nil, 1: nil, 2: between, 3: into, 4: between, 5: into])
        // A line two points high in the space under the second row, from where a row's mark
        // starts; and a frame on the folder's row, the third.
        let width = tree.bounds.width
        let line = NSRect(x: 28, y: 58, width: width - 28, height: 2)
        let row = NSRect(x: 0, y: 60, width: width, height: 28)
        #expect(marks == [0: nil, 1: nil, 2: line, 3: row, 4: line, 5: row])
        // The wait starts on the closed folder and is dropped when the piece leaves it.
        #expect(waits == [0: [], 1: [], 2: [], 3: [0.6], 4: [], 5: [0.6]])
        let closed = ["Alpha", "Beta", "Reading"]
        #expect(shown[4] == closed)
        #expect(shown[5] == closed + ["Gamma", "Delta", "Work"])

        // The release made exactly the move the rules gave for where the piece was held.
        #expect(expected == into && drops == [into])
        var moved = before
        try moved.move(ids["Alpha"], to: into.folder, at: into.index)
        #expect(store.value == moved)
        #expect(barTitles(of: browser) == ["Beta", "Reading"])
        #expect(titles(in: ids["Reading"], of: browser) == ["Gamma", "Delta", "Work", "Alpha"])
        #expect(shownTitles(in: panel) == ["Beta", "Reading", "Gamma", "Delta", "Work", "Alpha"])
        #expect(panel.selected == ids["Alpha"] && opened == 0)
        #expect(panel.dropIndicator.isHidden)
    }

    @Test func aPressOnARowThatStaysWithinTheThresholdIsTheTreesAndADragIsRefusedOrGivenUp() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab, ids) = try windowWithPanel(in: browser)
        let panel = window.bookmarks.panel
        let tree = panel.tree
        let strip = window.tabStrip
        let store = browser.profile.bookmarks
        let delays = ManualDelays()
        panel.scheduler = delays
        var opened: [String] = []
        panel.onOpen = { url, _ in opened.append(url.path) }
        var drops = 0
        panel.onDrop = { _, _ in drops += 1 }
        let before = store.value
        func follow(_ title: String, _ later: [NSEvent], observe: @escaping (Int) -> Void = { _ in }) throws {
            panel.nextPointerEvent = handing(later, observe: observe)
            panel.mouseDown(
                with: try press(.leftMouseDown, in: tree, at: try point(on: ids[title], 0.5, in: panel))
            )
        }

        // The window gives a press on a row to the panel, which follows it.
        let beta = try point(on: ids["Beta"], 0.5, in: panel)
        #expect(window.window?.contentView?.hitTest(tree.convert(beta, to: nil)) === panel)
        let near = NSPoint(x: beta.x + 3, y: beta.y - 2)
        try follow(
            "Beta",
            [try press(.leftMouseDragged, in: tree, at: near), try press(.leftMouseUp, in: tree, at: near)]
        )
        #expect(opened == ["/control"] && panel.selected == ids["Beta"])
        try follow(
            "Reading",
            [try press(.leftMouseUp, in: tree, at: try point(on: ids["Reading"], 0.5, in: panel))]
        )
        #expect(panel.expanded == [ids["Reading"]] && panel.selected == ids["Reading"])
        #expect(opened.count == 1 && drops == 0 && store.value == before)

        // A folder is not taken by a folder it holds: nothing is marked there, and nothing waits.
        let onWork = try point(on: ids["Work"], 0.5, in: panel)
        var marked: [Int: Bool] = [:]
        try follow(
            "Reading",
            [
                try press(.leftMouseDragged, in: tree, at: onWork),
                try press(.leftMouseUp, in: tree, at: onWork),
            ]
        ) { marked[$0] = panel.dropTarget != nil || !panel.dropIndicator.isHidden || !delays.delays.isEmpty }
        #expect(marked == [0: false, 1: false])
        #expect(drops == 0 && store.value == before)

        // Escape ends the drag: nothing is shown, and the release that follows drops nothing.
        let underGamma = try point(on: ids["Gamma"], 0.8, in: panel)
        try follow(
            "Alpha",
            [
                try press(.leftMouseDragged, in: tree, at: underGamma),
                try escapeKeyDown(in: panel.window),
                try press(.leftMouseDragged, in: tree, at: underGamma),
                try press(.leftMouseUp, in: tree, at: underGamma),
            ]
        ) { marked[$0] = panel.dropTarget != nil && !panel.dropIndicator.isHidden && panel.dragged != nil }
        #expect(marked == [0: false, 1: true, 2: false, 3: false])
        #expect(opened.count == 1 && drops == 0 && store.value == before)

        // A tab dragged from the strip leaves one link where it is held, and stays in the strip.
        tab.addressText = "https://example.test/next"
        tab.go()
        await settle(tab)
        let order = window.strip.tabs.map(\.id)
        let frame = try #require(strip.frame(of: tab.id))
        let start = CGPoint(x: frame.midX, y: frame.midY)
        let target = try #require(
            BookmarkDrop.target(
                at: panel.dropPoint(at: panel.convert(underGamma, from: tree)),
                in: panel.dropRows,
                dragging: nil,
                tree: before
            )
        )
        #expect(target.folder == ids["Reading"] && target.index == 1)
        marked = [:]
        strip.nextPointerEvent = handing([
            try press(.leftMouseDragged, in: strip, at: CGPoint(x: start.x + 8, y: start.y)),
            try press(.leftMouseDragged, in: tree, at: underGamma),
            try press(.leftMouseUp, in: tree, at: underGamma),
        ]) { marked[$0] = panel.dropTarget == target && !panel.dropIndicator.isHidden }
        strip.mouseDown(with: try press(.leftMouseDown, in: strip, at: start))
        #expect(marked == [0: false, 1: false, 2: true])
        let link = try #require(store.value.children(of: ids["Reading"]).first { before.node($0.id) == nil })
        var added = before
        try added.add(link, to: target.folder, at: target.index)
        #expect(store.value == added && link.url == tab.current && link.url?.path == "/next")
        #expect(titles(in: ids["Reading"], of: browser) == ["Gamma", tab.title, "Delta", "Work"])
        #expect(window.strip.tabs.map(\.id) == order && panel.dropIndicator.isHidden)
    }

    @Test func deleteRemovesTheSelectedBookmarkAndAsksBeforeAFolderThatHoldsAny() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithPanel(in: browser)
        let panel = window.bookmarks.panel
        let store = browser.profile.bookmarks
        try store.update { try $0.add(try link("Eta", "/page"), to: $0.other, at: nil) }
        var asked: [String] = []
        var answer = false
        window.bookmarks.confirmRemoval = { folder, count, _, done in
            asked.append("\(folder) \(count)")
            done(answer)
        }
        func selected() -> String? { panel.selected.flatMap { store.value.node($0)?.title } }

        // Without a selection the key does nothing.
        try press(deleteKey, in: panel)
        #expect(shownTitles(in: panel) == ["Alpha", "Beta", "Reading", "Other bookmarks"])

        // A link goes at once, and the row that takes its place is selected.
        panel.tree.selectedID = AnyHashable(ids["Alpha"])
        try press(deleteKey, in: panel)
        #expect(shownTitles(in: panel) == ["Beta", "Reading", "Other bookmarks"])
        #expect(selected() == "Beta" && asked.isEmpty)
        try press(forwardDelete, in: panel)
        #expect(barTitles(of: browser) == ["Reading"])
        #expect(selected() == "Reading")

        // A folder that holds bookmarks goes only after the user agrees.
        try press(deleteKey, in: panel)
        #expect(asked == ["Reading 4"] && barTitles(of: browser) == ["Reading"])
        answer = true
        try press(deleteKey, in: panel)
        #expect(asked == ["Reading 4", "Reading 4"] && barTitles(of: browser).isEmpty)

        // The other root stays, and what it holds is deleted like anything else.
        #expect(shownTitles(in: panel) == ["Other bookmarks"])
        #expect(panel.selected == store.value.other)
        try press(deleteKey, in: panel)
        #expect(shownTitles(in: panel) == ["Other bookmarks"] && asked.count == 2)
        #expect(try row("Other bookmarks", in: panel).accessibilityPerformPress())
        try press(down, in: panel)
        #expect(selected() == "Eta")
        try press(deleteKey, in: panel)
        #expect(store.value.children(of: store.value.other).isEmpty)
        // Nothing is left, so the hint stands in for the tree.
        #expect(panel.tree.rows.isEmpty && !panel.empty.isHidden && panel.selected == nil)
    }

    // MARK: Management

    @Test func aRightClickAndTheHeadingButtonOfferTheBarsCommandsForThePanelsRows() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, _, ids) = try windowWithPanel(in: browser)
        let bookmarks = window.bookmarks
        let panel = bookmarks.panel
        let store = browser.profile.bookmarks
        let reading = ids["Reading"]
        #expect(try row("Reading", in: panel).accessibilityPerformPress())

        // The panel asks for the menu of the row under the pointer, selecting that row, and of
        // no row on its empty space.
        var asked: [BookmarkID?] = []
        let popUp = panel.onContextMenu
        panel.onContextMenu = { id, _ in asked.append(id) }
        func rightClick(_ point: NSPoint) throws {
            panel.rightMouseDown(with: try pointerEvent(.rightMouseDown, at: point, in: panel))
        }
        let delta = try #require(panel.rowFrame(for: ids["Delta"]))
        try rightClick(panel.tree.convert(NSPoint(x: delta.midX, y: delta.midY), to: panel))
        #expect(panel.selected == ids["Delta"])
        try rightClick(NSPoint(x: 100, y: panel.bounds.height - 40))
        try rightClick(NSPoint(x: 100, y: 20))
        #expect(asked == [ids["Delta"], nil, nil])
        #expect(panel.selected == ids["Delta"])
        panel.onContextMenu = popUp
        #expect(
            bookmarks.menu(for: ids["Delta"]).items.map(\.title) == [
                "Open", "Open in New Tab", "", "Edit…", "Delete", "", "Move Up", "Move Down", "Move to", "",
                "New Folder…",
            ]
        )
        #expect(
            bookmarks.menu(for: reading).items.map(\.title) == [
                "Open All in a Tab Group", "", "Rename…", "Delete", "", "Move Up", "Move Down", "Move to", "",
                "New Folder…",
            ]
        )
        #expect(bookmarks.menu(for: store.value.other).items.map(\.title) == ["New Folder…"])

        // Move Up and Move Down step among siblings, and are refused at the ends.
        try choose("Move Up", for: ids["Delta"], in: window)
        #expect(titles(in: reading, of: browser) == ["Delta", "Gamma", "Work"])
        #expect(shownTitles(in: panel) == ["Alpha", "Beta", "Reading", "Delta", "Gamma", "Work"])
        #expect(offers("Move Up", for: ids["Delta"], in: window) == false)
        try choose("Move Down", for: ids["Delta"], in: window)
        try choose("Move Down", for: ids["Delta"], in: window)
        #expect(titles(in: reading, of: browser) == ["Gamma", "Work", "Delta"])
        #expect(offers("Move Down", for: ids["Delta"], in: window) == false)

        // Edit opens the panel at the row and writes the title and the address.
        try choose("Edit…", for: ids["Gamma"], in: window)
        var editor = try #require(bookmarks.editor)
        let edited = try #require(store.value.node(ids["Gamma"]))
        #expect(editor.panel.isShown && editor.subject == .bookmark(edited))
        let host = try #require(window.window)
        let gamma = try #require(panel.rowFrame(for: ids["Gamma"]))
        let rowOnScreen = host.convertToScreen(panel.tree.convert(gamma, to: nil))
        let surface = editor.panel.window.convertToScreen(editor.panel.surface.frame)
        #expect(surface.minX == rowOnScreen.minX && surface.maxY == rowOnScreen.minY - 4)
        editor.title.text = "Third"
        editor.url.text = "https://example.test/tab"
        #expect(editor.commit())
        #expect(store.value.node(ids["Gamma"])?.url?.path == "/tab")
        #expect(shownTitles(in: panel) == ["Alpha", "Beta", "Reading", "Third", "Work", "Delta"])
        // Rename does the same for a folder.
        try choose("Rename…", for: ids["Work"], in: window)
        editor = try #require(bookmarks.editor)
        editor.title.text = "Office"
        #expect(editor.commit())
        #expect(titles(in: reading, of: browser) == ["Third", "Office", "Delta"])

        // Delete removes a link at once.
        try choose("Delete", for: ids["Delta"], in: window)
        #expect(shownTitles(in: panel) == ["Alpha", "Beta", "Reading", "Third", "Office"])

        // The heading's button names a new folder after the selected link, opening at its row.
        panel.tree.selectedID = AnyHashable(ids["Gamma"])
        #expect(panel.addFolder.accessibilityPerformPress())
        editor = try #require(bookmarks.editor)
        #expect(editor.subject == .newFolder(parent: reading, index: 1))
        editor.title.text = "Drafts"
        #expect(editor.commit())
        #expect(titles(in: reading, of: browser) == ["Third", "Drafts", "Office"])
        // Inside the selected folder, which opens to show it, with the folders around it.
        panel.tree.selectedID = AnyHashable(ids["Work"])
        #expect(!panel.expanded.contains(ids["Work"]))
        #expect(panel.addFolder.accessibilityPerformPress())
        editor = try #require(bookmarks.editor)
        #expect(editor.subject == .newFolder(parent: ids["Work"], index: nil))
        editor.title.text = "Old"
        #expect(editor.commit())
        #expect(titles(in: ids["Work"], of: browser) == ["Epsilon", "Old"])
        #expect(panel.expanded == [reading, ids["Work"]])
        #expect(shownTitles(in: panel).suffix(3) == ["Office", "Epsilon", "Old"])
        // And at the end of the bar without a selection, opening from the button itself.
        panel.tree.selectedID = nil
        #expect(panel.addFolder.accessibilityPerformPress())
        editor = try #require(bookmarks.editor)
        #expect(editor.subject == .newFolder(parent: store.value.bar, index: nil))
        let button = host.convertToScreen(panel.addFolder.convert(panel.addFolder.bounds, to: nil))
        #expect(editor.panel.window.convertToScreen(editor.panel.surface.frame).minX == button.minX)
        editor.title.text = "  "
        #expect(!editor.commit() && editor.panel.isShown)
        editor.title.text = "Last"
        #expect(editor.commit())
        #expect(barTitles(of: browser) == ["Alpha", "Beta", "Reading", "Last"])
        #expect(shownTitles(in: panel).last == "Last")
    }

    // MARK: Tab groups

    @Test func openingAFolderAsAGroupOpensItsOwnLinksUnderItsNameAndSelectsTheFirst() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab, ids) = try windowWithPanel(in: browser)
        let bookmarks = window.bookmarks
        let store = browser.profile.bookmarks
        let reading = ids["Reading"]
        let work = ids["Work"]
        func paths() -> [String?] { window.strip.tabs.map { window.tabs[$0.id]?.current?.path } }

        // From a folder's menu: one group named after the folder, in the first colour not in use,
        // holding its two links in order after the tabs that were open. The folder inside stays shut.
        try choose("Open All in a Tab Group", for: reading, in: window)
        #expect(window.strip.tabs.count == 3)
        for id in window.strip.tabs.map(\.id) { await settle(try #require(window.tabs[id])) }
        #expect(paths().dropFirst() == ["/next", "/links"])
        let group = try #require(window.strip.groups.first)
        #expect(window.strip.groups.count == 1)
        #expect(group.name == "Reading" && group.color == .blue && !group.isCollapsed)
        #expect(window.strip.tabs.map(\.group) == [nil, group.id, group.id])
        #expect(window.strip.selected == window.strip.tabs[1].id)
        #expect(window.strip.tabs[0].id == tab.id)

        // From the last row of the folder's list under the bar: the next colour, and one tab.
        browser.profile.settings.update { $0.bookmarksPosition = .top }
        let folder = try #require(bookmarks.bar.item(for: reading))
        #expect(folder.accessibilityPerformPress())
        let first = try #require(bookmarks.bar.folders.levels.first)
        #expect(
            try #require(children(of: first.list)[2] as? NSAccessibilityProtocol).accessibilityPerformPress()
        )
        let nested = try #require(bookmarks.bar.folders.levels.last)
        #expect(nested.folder == work)
        let openAll = try #require(children(of: nested.list).last as? NSAccessibilityProtocol)
        #expect(
            openAll.accessibilityIdentifier() == "bookmark-row-3-3.open-all"
                && openAll.isAccessibilityEnabled()
        )
        #expect(openAll.accessibilityPerformPress())
        #expect(!bookmarks.bar.folders.isOpen)
        #expect(window.strip.groups.map(\.name) == ["Reading", "Work"])
        #expect(window.strip.groups.map(\.color) == [.blue, .orange])
        let last = try #require(window.strip.tabs.last)
        #expect(window.strip.tabs.count == 4 && last.group == window.strip.groups[1].id)
        #expect(window.strip.selected == last.id)
        await settle(try #require(window.tabs[last.id]))
        #expect(paths().last == "/actions")

        // A folder without a link of its own opens nothing: its row and its command are off.
        let blank = Bookmark(folder: "Blank")
        let outer = Bookmark(folder: "Outer")
        try store.update { tree in
            try tree.add(blank, to: tree.bar, at: nil)
            try tree.add(outer, to: tree.bar, at: nil)
            try tree.move(reading, to: outer.id, at: 0)
        }
        for empty in [blank, outer] {
            #expect(bookmarks.openAll(in: empty.id) == nil)
            #expect(offers("Open All in a Tab Group", for: empty.id, in: window) == false)
            let item = try #require(bookmarks.bar.item(for: empty.id))
            #expect(item.accessibilityPerformPress())
            let row = try #require(bookmarks.bar.folders.levels.first?.list.rows.last)
            #expect(row.title == "Open all in a tab group" && !row.isEnabled)
            bookmarks.bar.folders.close()
        }
        // A link is not a folder, and an unknown bookmark is nothing.
        #expect(bookmarks.openAll(in: ids["Alpha"]) == nil)
        #expect(bookmarks.openAll(in: BookmarkID()) == nil)
        #expect(window.strip.tabs.count == 4 && window.strip.groups.count == 2)
        #expect(window.strip.selected == last.id)
    }

    // MARK: Empty state and accessibility

    @Test func thePanelShowsTheHintAndTheImportActionWhileThereAreNoBookmarks() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        browser.profile.settings.update { $0.bookmarksPosition = .side }
        let tab = browser.openTab()
        let window = try #require(tab.host as? BrowserWindow)
        let panel = window.bookmarks.panel
        let store = browser.profile.bookmarks
        func shown() -> [Seen] { children(of: panel).map(seen) }
        let button = Seen(identifier: "bookmarks-add-folder", role: .button, label: "New Folder")
        let hint = Seen(
            identifier: "bookmarks-empty",
            role: .group,
            label: "No bookmarks yet. Press ⌘D to save this page, or drag a tab here."
        )
        let outline = Seen(identifier: "bookmarks-tree", role: .outline, label: "Bookmarks")

        #expect(shown() == [button, hint])
        #expect(panel.empty.text == hint.label)
        #expect(
            children(of: panel.empty).map(seen) == [
                Seen(identifier: "bookmarks-import", role: .button, label: "Import bookmarks")
            ]
        )
        // The text wraps inside the panel, with the 28 point button 10 under it.
        panel.layoutSubtreeIfNeeded()
        panel.empty.layoutSubtreeIfNeeded()
        let action = panel.empty.action
        #expect(action.kind == .secondary && action.frame.height == 28 && action.frame.minX == 0)
        #expect(action.frame.maxY == panel.empty.bounds.height)
        #expect(action.frame.minY > 2 * TextStyle.compact.size + 10)
        #expect(panel.empty.frame.maxX <= panel.bounds.width - 16)

        var chosen = 0
        window.bookmarks.chooseImportFile = { _, done in
            chosen += 1
            done(nil)
        }
        #expect(action.accessibilityPerformPress())
        #expect(chosen == 1)

        // The tree takes the hint's place with the first bookmark, in either root, and gives it back.
        let first = try link("Alpha", "/start")
        try store.update { try $0.add(first, to: $0.bar, at: nil) }
        #expect(shown() == [button, outline])
        #expect(panel.empty.isHidden)
        store.update { $0.remove(first.id) }
        #expect(shown() == [button, hint])
        try store.update { try $0.add(first, to: $0.other, at: nil) }
        #expect(shown() == [button, outline])
        #expect(shownTitles(in: panel) == ["Other bookmarks"])
    }

    @Test func theAccessibilityTreeNamesThePanelItsRowsAndTheToggle() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        let (window, tab, ids) = try windowWithPanel(in: browser)
        try browser.profile.bookmarks.update { try $0.add(try link("Eta", "/page"), to: $0.other, at: nil) }
        let root = try #require(window.window?.contentView)
        let regions = NSAccessibility.unignoredChildren(from: [root]).compactMap { $0 as? NSObject }
        #expect(
            regions.map { seen($0).identifier } == [
                "tab-strip", "toolbar", "bookmarks-panel", "page-container",
            ]
        )
        let panel = regions[2]
        #expect(
            children(of: panel).map(seen) == [
                Seen(identifier: "bookmarks-add-folder", role: .button, label: "New Folder"),
                Seen(identifier: "bookmarks-tree", role: .outline, label: "Bookmarks"),
            ]
        )
        let outline = children(of: panel)[1]
        #expect((outline as? NSAccessibilityProtocol)?.accessibilityParent() as? NSObject === panel)
        func rows() -> [NSAccessibilityProtocol] {
            children(of: outline).compactMap { $0 as? NSAccessibilityProtocol }
        }
        func identifiers() -> [String] { rows().map { $0.accessibilityIdentifier() ?? "" } }

        #expect(
            children(of: outline).map(seen) == [
                Seen(identifier: "bookmark-row-1", role: .row, label: "Alpha"),
                Seen(identifier: "bookmark-row-2", role: .row, label: "Beta"),
                Seen(identifier: "bookmark-row-3", role: .row, label: "Reading"),
                Seen(identifier: "bookmark-row-other", role: .row, label: "Other bookmarks"),
            ]
        )
        #expect(rows().allSatisfy { $0.accessibilitySubrole() == .outlineRow })
        #expect(rows().map { $0.accessibilityDisclosureLevel() } == [0, 0, 0, 0])
        #expect(rows().map { $0.isAccessibilityDisclosed() } == [false, false, false, false])
        #expect(rows().map { $0.isAccessibilitySelected() } == [false, false, false, false])
        #expect((outline as? NSAccessibilityProtocol)?.accessibilitySelectedChildren()?.isEmpty == true)

        // Pressing a folder's row discloses its rows one level in, named by their place.
        #expect(rows()[2].accessibilityPerformPress())
        #expect(rows()[5].accessibilityPerformPress())
        #expect(rows()[7].accessibilityPerformPress())
        #expect(
            identifiers() == [
                "bookmark-row-1", "bookmark-row-2", "bookmark-row-3", "bookmark-row-3-1", "bookmark-row-3-2",
                "bookmark-row-3-3", "bookmark-row-3-3-1", "bookmark-row-other", "bookmark-row-other-1",
            ]
        )
        #expect(rows().map { $0.accessibilityLabel() }.suffix(3) == ["Epsilon", "Other bookmarks", "Eta"])
        #expect(rows().map { $0.accessibilityDisclosureLevel() } == [0, 0, 0, 1, 1, 1, 2, 0, 1])
        #expect(
            rows().map { $0.isAccessibilityDisclosed() } == [
                false, false, true, false, false, true, false, true, false,
            ]
        )
        #expect(rows().map { $0.isAccessibilitySelected() }.firstIndex(of: true) == 7)
        let chosen = (outline as? NSAccessibilityProtocol)?.accessibilitySelectedChildren()
        #expect(chosen?.count == 1 && (chosen?.first as? NSObject).map(seen)?.label == "Other bookmarks")

        // Pressing a link's row opens it and selects the row.
        #expect(rows()[4].accessibilityPerformPress())
        await settle(tab)
        #expect(tab.current?.path == "/links")
        #expect(rows().map { $0.isAccessibilitySelected() }.firstIndex(of: true) == 4)
        #expect(window.bookmarks.panel.selected == ids["Delta"])

        // The toggle says whether the panel is open, and pressing it closes the panel.
        let toggle = try #require(
            descendants(of: root).first { seen($0).identifier == "bookmarks-panel-toggle" }
                as? NSAccessibilityProtocol
        )
        #expect(toggle.accessibilityRole() == .button && toggle.accessibilityLabel() == "Bookmarks Panel")
        #expect(toggle.isAccessibilityEnabled() && toggle.accessibilityValue() as? Int == 1)

        // Pressing it swaps the panel for the bar in the tree.
        func names() -> [String] {
            descendants(of: root).map { seen($0).identifier }.filter { !$0.isEmpty }
        }
        #expect(names().contains("bookmark-row-3-3-1") && names().contains("bookmarks-add-folder"))
        #expect(toggle.accessibilityPerformPress())
        #expect(toggle.accessibilityValue() as? Int == 0)
        #expect(names().contains("bookmarks-bar") && !names().contains("bookmarks-panel"))
        #expect(!names().contains("bookmarks-tree"))
    }
}
