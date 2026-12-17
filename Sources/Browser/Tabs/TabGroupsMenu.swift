import AppKit
import Interface
import Profile
import Workspace

/// The Tab menu follows the selected tab in the front window. AppKit also asks
/// for an update on each key equivalent, so keep an unchanged strip's items.
@MainActor
final class TabGroupsMenu: NSObject, NSMenuDelegate {
    static let shared = TabGroupsMenu()
    private weak var currentMenu: NSMenu?
    private weak var currentWindow: BrowserWindow?
    private var strip: TabStrip?
    private static let groupItem = NSUserInterfaceItemIdentifier("tab-group-command")

    func menuNeedsUpdate(_ menu: NSMenu) {
        let front = (NSApp.mainWindow ?? NSApp.keyWindow)?.windowController as? BrowserWindow
        fill(menu, from: front)
    }

    func fill(_ menu: NSMenu, from window: BrowserWindow?) {
        guard menu !== currentMenu || window !== currentWindow || strip != window?.strip else { return }
        currentMenu = menu
        currentWindow = window
        strip = window?.strip
        for item in menu.items where item.identifier == Self.groupItem { menu.removeItem(item) }
        let action = #selector(BrowserWindow.newTabGroup(_:))
        guard let window, let tab = window.strip.selected,
            let index = menu.items.firstIndex(where: { $0.action == action })
        else { return }
        for item in window.membershipItems(for: tab, includeGroup: true).reversed() {
            item.identifier = Self.groupItem
            menu.insertItem(item, at: index + 1)
        }
    }
}
