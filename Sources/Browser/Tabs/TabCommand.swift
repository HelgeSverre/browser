import AppKit
import Workspace

/// A command on one tab. A tab's menu and its accessibility actions run it on that tab; the Tab
/// menu runs it on the selected tab.
enum TabCommand: CaseIterable {
    case reload, duplicate
    /// Pins a tab, or unpins a pinned one.
    case pin
    case closeOthers

    /// The title in a tab's menu and in the Tab menu, for a tab that is not pinned.
    var title: String { title(pinned: false) }

    /// The title in a tab's menu and in the Tab menu, for a tab that is pinned or not.
    func title(pinned: Bool) -> String {
        switch self {
        case .reload: "Reload Tab"
        case .duplicate: "Duplicate Tab"
        case .pin: pinned ? "Unpin Tab" : "Pin Tab"
        case .closeOthers: "Close Other Tabs"
        }
    }

    /// The name of the tab's accessibility action, for a tab that is pinned or not. The tab is what
    /// the action belongs to, so the name leaves it out.
    func actionName(pinned: Bool) -> String {
        switch self {
        case .reload: "Reload"
        case .duplicate: "Duplicate"
        case .pin: pinned ? "Unpin" : "Pin"
        case .closeOthers: "Close Others"
        }
    }

    /// The window's action, shared by both menus.
    var action: Selector {
        switch self {
        case .reload: #selector(BrowserWindow.reloadTab(_:))
        case .duplicate: #selector(BrowserWindow.duplicateTab(_:))
        case .pin: #selector(BrowserWindow.togglePinnedTab(_:))
        case .closeOthers: #selector(BrowserWindow.closeOtherTabs(_:))
        }
    }

    init?(action: Selector?) {
        guard let command = Self.allCases.first(where: { $0.action == action }) else { return nil }
        self = command
    }
}
