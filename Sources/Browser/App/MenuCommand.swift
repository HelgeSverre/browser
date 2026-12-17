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
