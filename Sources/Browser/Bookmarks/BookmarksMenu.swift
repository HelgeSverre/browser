import AppKit
import Interface
import Profile
import UniformTypeIdentifiers
import Web
import Workspace

/// Fills the Bookmarks menu of the menu bar from the front window's bookmarks each time it opens.
/// The system also asks before it looks for a key equivalent, so the tree is rebuilt only when it
/// or the front window changed.
@MainActor
final class BookmarksMenu: NSObject, NSMenuDelegate {
    static let shared = BookmarksMenu()
    private static let builtItem = NSUserInterfaceItemIdentifier("bookmark-tree")

    private weak var builder: BookmarkController?
    private var tree: BookmarkTree?

    func menuNeedsUpdate(_ menu: NSMenu) {
        let front = (NSApp.mainWindow ?? NSApp.keyWindow)?.windowController as? BrowserWindow
        fill(menu, from: front?.bookmarks)
    }

    /// Replace the tree's items after the menu's own commands with those of one window.
    func fill(_ menu: NSMenu, from controller: BookmarkController?) {
        let current = controller?.store.value
        let isFilled = menu.items.contains { $0.identifier == Self.builtItem }
        if builder === controller, tree == current, isFilled == (controller != nil) { return }
        builder = controller
        tree = current
        for item in menu.items where item.identifier == Self.builtItem { menu.removeItem(item) }
        for item in controller?.treeItems() ?? [] {
            item.identifier = Self.builtItem
            menu.addItem(item)
        }
    }
}
