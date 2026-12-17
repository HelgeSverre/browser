import AppKit

/// One menu item, declared once by the file that owns its action.
@MainActor
struct MenuCommand {
    enum Menu: String, CaseIterable {
        case app = "Browser"
        case file = "File"
        case edit = "Edit"
        case view = "View"
        case go = "Go"
        case history = "History"
        case bookmarks = "Bookmarks"
        case tab = "Tab"
        case window = "Window"
    }

    var menu: Menu
    var title: String
    /// Nil makes a separator.
    var action: Selector?
    var key = ""
    var modifiers = NSEvent.ModifierFlags.command
    var tag = 0
    /// A second key equivalent for the item above it, kept out of the visible menu.
    var isHiddenAlternate = false
    /// Whether the window can run the command now. Nil means always.
    var isEnabled: ((BrowserWindow) -> Bool)?

    static func separator(in menu: Menu) -> MenuCommand {
        MenuCommand(menu: menu, title: "", action: nil)
    }
}

/// The command table and the menu bar built from it. Each feature lists its own commands in
/// its own file; this file names the lists and holds the items that only AppKit answers.
@MainActor
enum MenuCommands {
    private static let shared =
        about + Browser.commands + BrowserWindow.commands + BrowserWindow.developerCommands
        + BrowserWindow.bookmarkCommands
        + BrowserWindow.favoriteCommands
        + BrowserWindow.tabCommands
        + BrowserWindow.historyCommands
        + BrowserWindow.findCommands
        + BrowserWindow.tabGroupCommands + BrowserWindow.tabSearchCommands
        + BrowserWindow.downloadCommands + standard

    // Zoom belongs to View in the menu bar. The toolbar groups it with the slider instead.
    static let all = shared + BrowserWindow.zoomCommands

    private static let about = [
        MenuCommand(
            menu: .app,
            title: "About Browser",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:))
        ),
        .separator(in: .app),
    ]

    private static let standard = [
        MenuCommand(
            menu: .app,
            title: "Quit Browser",
            action: #selector(NSApplication.terminate(_:)),
            key: "q"
        ),
        MenuCommand(menu: .edit, title: "Cut", action: #selector(NSText.cut(_:)), key: "x"),
        MenuCommand(menu: .edit, title: "Copy", action: #selector(NSText.copy(_:)), key: "c"),
        MenuCommand(menu: .edit, title: "Paste", action: #selector(NSText.paste(_:)), key: "v"),
        MenuCommand(menu: .edit, title: "Select All", action: #selector(NSText.selectAll(_:)), key: "a"),
    ]

    static func isEnabled(_ action: Selector?, in window: BrowserWindow) -> Bool {
        guard let command = all.first(where: { $0.action == action && $0.action != nil }) else { return true }
        return command.isEnabled?(window) ?? true
    }

    /// The window's own commands as one menu, for the toolbar's menu button. A rule stands only
    /// between two commands: one that would open or close the menu, or follow another, is left out.
    static func actionsMenu(in window: BrowserWindow) -> NSMenu {
        let menu = NSMenu()
        func addSeparator() {
            if let last = menu.items.last, !last.isSeparatorItem { menu.addItem(.separator()) }
        }
        defer {
            if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
        }
        for group in [MenuCommand.Menu.file, .view, .go, .history, .tab, .window] {
            addSeparator()
            for command in shared where command.menu == group && !command.isHiddenAlternate {
                guard let action = command.action else {
                    addSeparator()
                    continue
                }
                // The keys are shown beside the title. Only the menu bar's items answer to them.
                let item = menu.addItem(withTitle: command.title, action: action, keyEquivalent: command.key)
                item.keyEquivalentModifierMask = command.modifiers
                item.tag = command.tag
            }
        }
        addSeparator()
        window.addZoomMenu(to: menu)
        return menu
    }

    /// The menu bar, with the menus in `Menu` order and each menu's items in table order.
    static func mainMenu() -> (main: NSMenu, window: NSMenu?) {
        let main = NSMenu()
        var windowMenu: NSMenu?
        for menu in MenuCommand.Menu.allCases {
            let submenu = NSMenu(title: menu.rawValue)
            main.addItem(withTitle: menu.rawValue, action: nil, keyEquivalent: "").submenu = submenu
            if menu == .window { windowMenu = submenu }
            if menu == .bookmarks { submenu.delegate = BookmarksMenu.shared }
            if menu == .history { submenu.delegate = HistoryMenu.shared }
            if menu == .tab { submenu.delegate = TabGroupsMenu.shared }
            for command in all where command.menu == menu {
                guard let action = command.action else {
                    submenu.addItem(.separator())
                    continue
                }
                let item = submenu.addItem(
                    withTitle: command.title,
                    action: action,
                    keyEquivalent: command.key
                )
                item.keyEquivalentModifierMask = command.modifiers
                item.tag = command.tag
                if command.isHiddenAlternate {
                    item.isHidden = true
                    item.allowsKeyEquivalentWhenHidden = true
                }
            }
        }
        return (main, windowMenu)
    }
}
