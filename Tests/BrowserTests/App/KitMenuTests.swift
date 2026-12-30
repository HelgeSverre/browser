import AppKit
import Interface
import Profile
import Testing
import Workspace

@testable import Browser

/// The shell's popup menus, shown as kit menus. Each is opened as the user opens it, compared with
/// the menu description it is read from, and chosen from through the accessibility tree.
extension ViewportTests {
    /// What a menu shows of one item. A separator has no title and cannot be chosen.
    private struct Entry: Equatable, CustomStringConvertible {
        var title: String
        var isEnabled: Bool
        var isChecked = false
        var submenu: [Entry]?

        var description: String {
            "\(isEnabled ? "" : "(off) ")\(isChecked ? "✓ " : "")\(title)\(submenu.map { " \($0)" } ?? "")"
        }
    }

    /// A menu description as AppKit shows it: each item enabled by its target, or by `window` when
    /// it has none, as the responder chain takes it there.
    private func entries(of menu: NSMenu, in window: BrowserWindow) -> [Entry] {
        menu.items.map { item in
            if item.isSeparatorItem { return Entry(title: "", isEnabled: false) }
            if let submenu = item.submenu {
                return Entry(title: item.title, isEnabled: true, submenu: entries(of: submenu, in: window))
            }
            guard item.action != nil else { return Entry(title: item.title, isEnabled: false) }
            let target = item.target ?? window
            let isEnabled = (target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
            return Entry(title: item.title, isEnabled: isEnabled, isChecked: item.state == .on)
        }
    }

    private func entries(of elements: [MenuElement]) -> [Entry] {
        elements.map { element in
            guard case .item(let item) = element else { return Entry(title: "", isEnabled: false) }
            return Entry(
                title: item.title,
                isEnabled: item.isEnabled,
                isChecked: item.isChecked,
                submenu: item.submenu.map(entries)
            )
        }
    }

    /// The open kit menu, which must be the one with this name.
    private func openMenu(_ name: KitMenu.Name) throws -> PopupMenu {
        let menu = try #require(KitMenu.shown)
        #expect(menu.isShown)
        #expect(menu.label == name.label)
        #expect(menu.automationIdentifier == name.identifier)
        return menu
    }

    /// The items of one of the open menus, as assistive technology meets them.
    private func items(of menu: PopupMenu, at depth: Int = 0) throws -> [NSObject] {
        let surface = try #require(
            menu.levels.indices.contains(depth) ? menu.levels[depth].panel.surface : nil
        )
        let list = try #require(children(of: surface).first)
        #expect(seen(list).role == .menu)
        return children(of: list)
    }

    /// Presses the item with a title, as assistive technology does. It returns whether the item
    /// took the press.
    private func press(_ title: String, in menu: PopupMenu, at depth: Int = 0) throws -> Bool {
        let item = try #require(try items(of: menu, at: depth).first { seen($0).label == title })
        #expect(seen(item).role == .menuItem)
        return (item as? NSAccessibilityProtocol)?.accessibilityPerformPress() ?? false
    }

    private func bookmarkedWindow(
        in browser: Browser
    ) throws -> (window: BrowserWindow, ids: [String: BookmarkID]) {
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
            try add(try link("Delta"), to: try #require(ids["Reading"]))
            try add(try link("Beta"), to: tree.bar)
        }
        browser.profile.settings.update { $0.bookmarksPosition = .top }
        let (window, _) = try openWindow(browser)
        return (window, ids)
    }

    // MARK: Reading a menu description

    @Test func aMenuDescriptionBecomesKitItemsWithItsKeysChecksAndNames() throws {
        final class Target: NSObject, NSMenuItemValidation {
            var sent: [String] = []
            @objc func run(_ sender: NSMenuItem) { sent.append(sender.title) }
            @objc func refuse(_ sender: NSMenuItem) { sent.append(sender.title) }

            func validateMenuItem(_ item: NSMenuItem) -> Bool {
                // Validation may set the check, as a command that shows a setting does.
                if item.title == "Show Notes" { item.state = .on }
                return item.action != #selector(refuse(_:))
            }
        }
        let target = Target()
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector?, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = target
            return item
        }
        _ = add("Open Notes…", #selector(Target.run(_:)), key: "o")
        add("Show Notes", #selector(Target.run(_:)), key: "N").keyEquivalentModifierMask = [
            .command, .option,
        ]
        menu.addItem(.separator())
        _ = add("Refused", #selector(Target.refuse(_:)))
        _ = add("No Action", nil)
        add("Hidden", #selector(Target.run(_:))).isHidden = true
        add("Next", #selector(Target.run(_:)), key: "\t").keyEquivalentModifierMask = .control
        let inner = NSMenu(title: "Sort")
        for title in ["By Name", "By Name"] {
            let item = inner.addItem(withTitle: title, action: #selector(Target.run(_:)), keyEquivalent: "")
            item.target = target
            item.indentationLevel = 1
        }
        add("Sort", nil).submenu = inner
        add("Empty", nil).submenu = NSMenu(title: "Empty")
        // Nobody answers to an action without a target here: no window, no application delegate.
        menu.addItem(withTitle: "Unanswered", action: #selector(Target.run(_:)), keyEquivalent: "")

        let elements = KitMenu.elements(of: menu, from: nil, identifier: "notes")
        let items: [MenuItem] = elements.compactMap { if case .item(let item) = $0 { item } else { nil } }
        #expect(
            entries(of: elements) == [
                Entry(title: "Open Notes…", isEnabled: true),
                Entry(title: "Show Notes", isEnabled: true, isChecked: true),
                Entry(title: "", isEnabled: false),
                Entry(title: "Refused", isEnabled: false),
                Entry(title: "No Action", isEnabled: false),
                Entry(title: "Next", isEnabled: true),
                Entry(
                    title: "Sort",
                    isEnabled: true,
                    submenu: [
                        Entry(title: "By Name", isEnabled: true), Entry(title: "By Name", isEnabled: true),
                    ]
                ),
                Entry(title: "Empty", isEnabled: false, submenu: []),
                Entry(title: "Unanswered", isEnabled: false),
            ]
        )
        // The keys are written as the menu bar writes them; a capital letter means Shift.
        #expect(items.map(\.shortcut) == ["⌘O", "⌥⇧⌘N", nil, nil, "⌃⇥", nil, nil, nil])
        #expect(
            items.map(\.identifier) == [
                "notes.open-notes", "notes.show-notes", "notes.refused", "notes.no-action", "notes.next",
                "notes.sort", "notes.empty", "notes.unanswered",
            ]
        )
        let sorted = try #require(items[5].submenu).compactMap {
            if case .item(let item) = $0 { item } else { nil }
        }
        #expect(sorted.map(\.identifier) == ["notes.sort.by-name", "notes.sort.by-name-2"])
        #expect(sorted.map(\.indentation) == [1, 1])

        // Choosing sends the item's action to its target with the item as the sender.
        items[0].action?()
        sorted[1].action?()
        #expect(target.sent == ["Open Notes…", "By Name"])
    }

    // MARK: The tab strip

    @Test func aRightClickOnATabOpensItsMenuAsAKitMenuWithTheSameItemsAndActions() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer { KitMenu.dismiss() }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first, selected: false)
        let third = window.openTab(beside: second, selected: false)
        let reading = try #require(window.groupTabs([first.id], name: "Reading", color: .green))
        let host = try #require(window.window as? ChromeWindow)
        let strip = window.tabStrip
        func rightClick(_ tab: BrowserTab) throws {
            let frame = try #require(strip.frame(of: tab.id))
            host.sendEvent(
                try mouseEvent(.rightMouseDown, in: strip, at: CGPoint(x: frame.midX, y: frame.midY))
            )
        }

        try rightClick(third)
        var menu = try openMenu(.tab)
        // The kit menu shows what the tab's menu description holds, enabled as the window enables it.
        let described = entries(of: window.tabMenu(for: third.id), in: window)
        #expect(entries(of: menu.elements) == described)
        #expect(
            described.map(\.title) == [
                "New Tab", "", "Reload Tab", "Duplicate Tab", "Pin Tab", "", "Add to New Group",
                "Add to Group", "Move Tab to New Window", "", "Split with Current Tab", "Split Right",
                "Split Below", "", "Close Tab", "Close Other Tabs",
            ]
        )
        // No panel took the keyboard from the window.
        #expect(menu.levels.allSatisfy { !$0.panel.window.canBecomeKey })
        #expect(menu.levels[0].panel.window.parent === host)

        // The tree: a group for the panel, the menu, and an item for each command in order.
        let surface = menu.levels[0].panel.surface
        #expect(seen(surface) == Seen(identifier: "tab-menu", role: .group, label: "Tab"))
        let list = try #require(children(of: surface).first)
        #expect(seen(list) == Seen(identifier: "tab-menu.list", role: .menu, label: "Tab"))
        #expect(
            try items(of: menu).map { seen($0) } == [
                Seen(identifier: "tab-menu.new-tab", role: .menuItem, label: "New Tab"),
                Seen(identifier: "tab-menu.reload-tab", role: .menuItem, label: "Reload Tab"),
                Seen(identifier: "tab-menu.duplicate-tab", role: .menuItem, label: "Duplicate Tab"),
                Seen(identifier: "tab-menu.pin-tab", role: .menuItem, label: "Pin Tab"),
                Seen(identifier: "tab-menu.add-to-new-group", role: .menuItem, label: "Add to New Group"),
                Seen(identifier: "tab-menu.add-to-group", role: .menuItem, label: "Add to Group"),
                Seen(
                    identifier: "tab-menu.move-tab-to-new-window",
                    role: .menuItem,
                    label: "Move Tab to New Window"
                ),
                Seen(
                    identifier: "tab-menu.split-with-current-tab",
                    role: .menuItem,
                    label: "Split with Current Tab"
                ),
                Seen(identifier: "tab-menu.split-right", role: .menuItem, label: "Split Right"),
                Seen(identifier: "tab-menu.split-below", role: .menuItem, label: "Split Below"),
                Seen(identifier: "tab-menu.close-tab", role: .menuItem, label: "Close Tab"),
                Seen(identifier: "tab-menu.close-other-tabs", role: .menuItem, label: "Close Other Tabs"),
            ]
        )

        // An item of a submenu runs its action on the tab the menu is about, and closes the menus.
        #expect(try press("Add to Group", in: menu))
        #expect(menu.levels.count == 2)
        #expect(seen(menu.levels[1].panel.surface).identifier == "tab-menu.add-to-group.menu")
        #expect(try items(of: menu, at: 1).map { seen($0).label } == ["Reading"])
        #expect(try press("Reading", in: menu, at: 1))
        #expect(!menu.isShown && KitMenu.shown == nil)
        #expect(window.strip.tabs.first { $0.id == third.id }?.group == reading)

        // "Close Tab" closes the tab under the pointer, not the selected one.
        try rightClick(second)
        menu = try openMenu(.tab)
        #expect(try press("Close Tab", in: menu))
        #expect(KitMenu.shown == nil)
        #expect(window.strip.tabs.map(\.id) == [first.id, third.id])
        #expect(window.strip.selected == first.id)

        // A second right click replaces the open menu. With one tab left the commands that need
        // another are disabled, and a disabled item takes no press.
        try rightClick(third)
        let earlier = try openMenu(.tab)
        #expect(try press("Close Tab", in: earlier))
        try rightClick(first)
        menu = try openMenu(.tab)
        try rightClick(first)
        #expect(!menu.isShown)
        menu = try openMenu(.tab)
        #expect(entries(of: menu.elements) == entries(of: window.tabMenu(for: first.id), in: window))
        let disabled = entries(of: menu.elements).filter { !$0.isEnabled && !$0.title.isEmpty }.map(\.title)
        #expect(disabled == ["Move Tab to New Window", "Close Other Tabs"])
        #expect(try !press("Close Other Tabs", in: menu))
        #expect(menu.isShown && browser.tabs.count == 1)

        // Empty strip offers a new tab alone.
        let empty = CGPoint(x: strip.bounds.maxX - 4, y: strip.bounds.midY)
        host.sendEvent(try mouseEvent(.rightMouseDown, in: strip, at: empty))
        menu = try openMenu(.tab)
        #expect(entries(of: menu.elements) == [Entry(title: "New Tab", isEnabled: true)])
        #expect(try press("New Tab", in: menu))
        #expect(browser.tabs.count == 2)
    }

    @Test func rightClickingAnotherTabCanSplitItWithTheCurrentPage() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer { KitMenu.dismiss() }
        let (window, other) = try openWindow(browser)
        let middle = window.openTab(beside: other)
        let current = window.openTab(beside: middle)
        let host = try #require(window.window as? ChromeWindow)
        let strip = window.tabStrip
        let frame = try #require(strip.frame(of: other.id))
        host.sendEvent(try mouseEvent(.rightMouseDown, in: strip, at: CGPoint(x: frame.midX, y: frame.midY)))
        let menu = try openMenu(.tab)
        #expect(window.shown === current)
        #expect(try press("Split with Current Tab", in: menu))

        let split = try #require(window.strip.split(containing: current.id))
        #expect(split.axis == .sideBySide && split.members == [current.id, other.id])
        #expect(window.shown === current && window.companion === other)
        #expect(window.strip.tabs.map(\.id) == [middle.id, current.id, other.id])
        #expect(window.content(of: current).frame.maxX < window.content(of: other).frame.minX)
        #expect(window.tabMenu(for: middle.id).item(withTitle: "Split with Current Tab") == nil)
        window.select(middle)
        #expect(window.tabMenu(for: other.id).item(withTitle: "Split with Current Tab") == nil)
    }

    @Test func aRightClickOnAGroupChipOpensTheGroupMenuWithTheColourChecked() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer { KitMenu.dismiss() }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let second = window.openTab(beside: first, selected: false)
        let group = try #require(window.groupTabs([second.id], name: "Reading", color: .green))
        let host = try #require(window.window as? ChromeWindow)
        let strip = window.tabStrip
        let chip = try #require(strip.arrangement.groups.first?.chip)

        host.sendEvent(try mouseEvent(.rightMouseDown, in: strip, at: CGPoint(x: chip.midX, y: chip.midY)))
        var menu = try openMenu(.tabGroup)
        #expect(entries(of: menu.elements) == entries(of: window.groupMenu(for: group), in: window))
        #expect(
            entries(of: menu.elements).map(\.title) == ["Rename…", "Colour", "", "Ungroup", "Close Group"]
        )
        // The colour the group has is the checked one, and each colour reports its check as a value.
        let colours = try #require(entries(of: menu.elements)[1].submenu)
        #expect(colours.filter(\.isChecked).map(\.title) == ["Green"])
        #expect(try press("Colour", in: menu))
        let values = try items(of: menu, at: 1).map {
            ($0 as? NSAccessibilityProtocol)?.accessibilityValue() as? Int
        }
        #expect(values == colours.map { $0.isChecked ? 1 : 0 })
        let other = try #require(colours.first { !$0.isChecked }?.title)
        #expect(try press(other, in: menu, at: 1))
        #expect(KitMenu.shown == nil)
        #expect(window.strip.groups.first?.color.rawValue.capitalized == other)

        host.sendEvent(try mouseEvent(.rightMouseDown, in: strip, at: CGPoint(x: chip.midX, y: chip.midY)))
        menu = try openMenu(.tabGroup)
        #expect(try press("Ungroup", in: menu))
        #expect(window.strip.groups.isEmpty && browser.tabs.count == 2)
    }

    // MARK: Bookmarks

    @Test func aRightClickOnABookmarkOpensItsMenuInTheBarTheFolderListAndThePanel() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer { KitMenu.dismiss() }
        let (window, ids) = try bookmarkedWindow(in: browser)
        func id(_ title: String) throws -> BookmarkID { try #require(ids[title]) }
        let host = try #require(window.window as? ChromeWindow)
        let bookmarks = window.bookmarks
        let bar = bookmarks.bar

        // The bar: the menu of the item under the pointer.
        let alpha = try #require(bar.item(for: try id("Alpha")))
        host.sendEvent(
            try mouseEvent(
                .rightMouseDown,
                in: alpha,
                at: NSPoint(x: alpha.bounds.midX, y: alpha.bounds.midY)
            )
        )
        var menu = try openMenu(.bookmark)
        #expect(entries(of: menu.elements) == entries(of: bookmarks.menu(for: ids["Alpha"]), in: window))
        #expect(
            entries(of: menu.elements).map(\.title) == [
                "Open", "Open in New Tab", "", "Edit…", "Delete", "", "Move Up", "Move Down", "Move to", "",
                "New Folder…",
            ]
        )
        // The first bookmark cannot move up. "Move to" lists the folders as a tree, the one the
        // bookmark is in checked and not to be chosen.
        #expect(entries(of: menu.elements).first { $0.title == "Move Up" }?.isEnabled == false)
        let targets = try #require(entries(of: menu.elements).first { $0.title == "Move to" }?.submenu)
        #expect(
            targets == [
                Entry(title: "Bookmarks bar", isEnabled: false, isChecked: true),
                Entry(title: "Reading", isEnabled: true),
                Entry(title: "Other bookmarks", isEnabled: true),
            ]
        )
        let moveTo = menu.elements.compactMap { element -> [MenuElement]? in
            if case .item(let item) = element, item.title == "Move to" { item.submenu } else { nil }
        }.first
        let depths = try #require(moveTo).compactMap { element -> Int? in
            if case .item(let item) = element { item.indentation } else { nil }
        }
        #expect(depths == [0, 1, 0])
        #expect(try press("Move Down", in: menu))
        #expect(KitMenu.shown == nil)
        #expect(barTitles(of: browser) == ["Reading", "Alpha", "Beta"])

        // Empty bar: the bar's own commands.
        let empty = NSPoint(x: bar.bounds.maxX - 200, y: bar.bounds.midY)
        host.sendEvent(try mouseEvent(.rightMouseDown, in: bar, at: empty))
        menu = try openMenu(.bookmark)
        #expect(entries(of: menu.elements).map(\.title) == ["New Folder…", "Import Bookmarks…"])
        KitMenu.dismiss()
        #expect(KitMenu.shown == nil)

        // A folder's list: a right click and a control-click on a row both open that bookmark's
        // menu from the list, and the list stays open under it.
        let folder = try #require(bar.item(for: try id("Reading")))
        #expect(folder.accessibilityPerformPress())
        let level = try #require(bar.folders.levels.first)
        let row = try #require(level.list.frame(ofRow: try id("Gamma")))
        let center = NSPoint(x: row.midX, y: row.midY)
        level.list.mouseDown(
            with: try mouseEvent(.leftMouseDown, in: level.list, at: center, modifiers: .control)
        )
        menu = try openMenu(.bookmark)
        #expect(entries(of: menu.elements) == entries(of: bookmarks.menu(for: ids["Gamma"]), in: window))
        #expect(menu.levels[0].panel.window.parent === level.panel.window)
        // The control-click was no press on the row: the link did not open.
        #expect(browser.tabs.count == 1 && bar.folders.isOpen)
        level.list.rightMouseDown(with: try mouseEvent(.rightMouseDown, in: level.list, at: center))
        #expect(!menu.isShown)
        menu = try openMenu(.bookmark)
        #expect(entries(of: menu.elements) == entries(of: bookmarks.menu(for: ids["Gamma"]), in: window))
        #expect(bar.folders.isOpen)
        #expect(try press("Delete", in: menu))
        #expect(KitMenu.shown == nil)
        #expect(browser.profile.bookmarks.value.node(try id("Gamma")) == nil)
        bar.folders.close()

        // The side panel: the row under the pointer, which it selects.
        browser.profile.settings.update { $0.bookmarksPosition = .side }
        let panel = bookmarks.panel
        try #require(panel.window === host)
        let beta = try #require(panel.rowFrame(for: try id("Beta")))
        host.sendEvent(
            try mouseEvent(.rightMouseDown, in: panel.tree, at: NSPoint(x: beta.midX, y: beta.midY))
        )
        menu = try openMenu(.bookmark)
        #expect(panel.selected == ids["Beta"])
        #expect(entries(of: menu.elements) == entries(of: bookmarks.menu(for: ids["Beta"]), in: window))
        #expect(menu.levels[0].panel.window.parent === host)
        #expect(try press("Delete", in: menu))
        #expect(barTitles(of: browser) == ["Reading", "Alpha"])
    }

    @Test func aBookmarksMenuOpensWithoutAPointerFromTheBarAndThePanel() async throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer { KitMenu.dismiss() }
        let (window, ids) = try bookmarkedWindow(in: browser)
        let bookmarks = window.bookmarks
        /// The menu that opens once a request from assistive technology has returned.
        func shownMenu() async throws -> PopupMenu {
            for _ in 0..<10 where KitMenu.shown == nil { await Task.yield() }
            return try openMenu(.bookmark)
        }

        // The bar: a link shows the menu of a right click on it. A folder shows its list, as a
        // press on it does.
        let folderID = try #require(ids["Reading"])
        #expect(try #require(bookmarks.bar.item(for: folderID)).accessibilityPerformShowMenu())
        #expect(bookmarks.bar.folders.isOpen && KitMenu.shown == nil)
        bookmarks.bar.folders.close()
        let alphaID = try #require(ids["Alpha"])
        let alpha = try #require(bookmarks.bar.item(for: alphaID))
        #expect(alpha.accessibilityPerformShowMenu())
        var menu = try await shownMenu()
        #expect(entries(of: menu.elements) == entries(of: bookmarks.menu(for: alphaID), in: window))
        #expect(try press("Move Down", in: menu))
        #expect(barTitles(of: browser) == ["Reading", "Alpha", "Beta"])

        // The side panel: the row's menu, and the row is selected while it shows.
        browser.profile.settings.update { $0.bookmarksPosition = .side }
        let panel = bookmarks.panel
        let row = try #require(
            children(of: panel.tree).first { seen($0).label == "Beta" } as? NSAccessibilityProtocol
        )
        #expect(row.accessibilityPerformShowMenu())
        menu = try await shownMenu()
        #expect(panel.selected == ids["Beta"])
        #expect(entries(of: menu.elements) == entries(of: bookmarks.menu(for: ids["Beta"]), in: window))
        #expect(try press("Delete", in: menu))
        #expect(barTitles(of: browser) == ["Reading", "Alpha"])
    }

    // MARK: The toolbar

    @Test func theToolbarButtonTogglesTheWindowMenuWithItsKeysAndCommands() throws {
        let browser = makeBrowser()
        defer { for tab in browser.tabs { tab.close() } }
        defer { KitMenu.dismiss() }
        let first = browser.openTab()
        let window = try #require(first.host as? BrowserWindow)
        let more = window.toolbar.more

        #expect(more.accessibilityPerformPress())
        var menu = try openMenu(.window)
        #expect(menu.levels[0].panel.window.parent === window.window)
        // A press on the button is left to the button, which closes its own menu.
        #expect(!menu.levels[0].panel.closesOnAnchorPress)
        // The same commands as the description, each enabled as the window enables it. A command
        // that only the application answers to has nobody to go to here.
        let description = MenuCommands.actionsMenu(in: window)
        let described = entries(of: description, in: window).map { entry in
            var entry = entry
            let item = description.items.first { $0.title == entry.title && !$0.isSeparatorItem }
            if let action = item?.action, !window.responds(to: action) { entry.isEnabled = false }
            return entry
        }
        #expect(entries(of: menu.elements) == described)
        let titles = described.map(\.title)
        #expect(titles.contains("New Tab") && titles.contains("Reload") && titles.contains("Move Tab Left"))
        // An alternate key of a command is not a second item.
        #expect(titles.filter { $0 == "Show Next Tab" }.count == 1)
        #expect(titles.filter { $0 == "Back" }.count == 1)
        #expect(titles.filter { $0 == "Forward" }.count == 1)
        // A rule only stands between two commands: never first, last or beside another rule.
        let rules = titles.map(\.isEmpty)
        #expect(rules.first == false && rules.last == false)
        #expect(!zip(rules, rules.dropFirst()).contains { $0 && $1 })
        // The keys are shown, read as each item's help.
        let shown = try items(of: menu)
        func help(_ title: String) -> String? {
            shown.first { seen($0).label == title }.flatMap {
                ($0 as? NSAccessibilityProtocol)?.accessibilityHelp()
            }
        }
        #expect(help("Back") == "⌘←")
        #expect(help("Forward") == "⌘→")
        #expect(help("New Tab") == "⌘T")
        #expect(help("Close Tab") == "⌘W")
        #expect(help("New Tab Group") == "⌥⌘G")
        #expect(help("Move Tab Left") == nil)
        #expect(
            shown.first { seen($0).label == "New Tab" }.map { seen($0).identifier } == "window-menu.new-tab"
        )
        // The only tab cannot move left and its start page cannot be zoomed.
        #expect(try !press("Move Tab Left", in: menu))
        #expect(try !press("Zoom", in: menu))
        #expect(menu.isShown)

        // A second press on the button closes the menu; the next opens it again.
        #expect(more.accessibilityPerformPress())
        #expect(!menu.isShown && KitMenu.shown == nil)
        #expect(more.accessibilityPerformPress())
        menu = try openMenu(.window)
        #expect(try press("New Tab", in: menu))
        #expect(KitMenu.shown == nil)
        #expect(browser.tabs.count == 2)
    }

    @Test func aMenuWithoutItemsIsNotShown() {
        let menu = NSMenu()
        #expect(KitMenu.elements(of: menu, from: nil, identifier: "empty").isEmpty)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        KitMenu.popUp(menu, named: .favorite, at: .zero, in: view)
        #expect(KitMenu.shown == nil)
    }
}
