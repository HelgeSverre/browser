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

/// Commands on one tab: reloading it, duplicating it, pinning or unpinning it and closing every
/// other tab of the window that is not pinned.
extension BrowserWindow {
    static let tabCommands =
        TabCommand.allCases.map { command in
            MenuCommand(
                menu: .tab,
                title: command.title,
                action: command.action,
                isEnabled: { window in window.selectedTab.map { window.canRun(command, on: $0) } ?? false }
            )
        } + [.separator(in: .tab)]

    func configureTabCommands() {
        tabStrip.onTabCommand = { [weak self] id, command in
            guard let self, let tab = tabs[id] else { return false }
            return run(command, on: tab)
        }
    }

    /// Whether a command can run on a tab of this window now.
    func canRun(_ command: TabCommand, on tab: BrowserTab) -> Bool {
        guard tabs[tab.id] === tab else { return false }
        switch command {
        case .reload: return tab.current != nil
        case .duplicate, .pin: return true
        case .closeOthers: return strip.tabs.contains { $0.id != tab.id && !$0.isPinned }
        }
    }

    /// A command's title in a menu that acts on a tab of this window.
    func title(of command: TabCommand, on tab: TabID?) -> String {
        command.title(pinned: tab.map(strip.isPinned) ?? false)
    }

    /// Runs a command on a tab of this window. Returns false, and changes nothing, when it cannot
    /// run now.
    @discardableResult
    func run(_ command: TabCommand, on tab: BrowserTab) -> Bool {
        guard canRun(command, on: tab) else { return false }
        switch command {
        // A tab in the background loads in the background; an internal page shows itself again.
        case .reload: tab.reload()
        case .duplicate: duplicate(tab)
        case .pin: update { $0.isPinned(tab.id) ? $0.unpin(tab.id) : $0.pin(tab.id) }
        case .closeOthers: closeTabs(except: tab)
        }
        return true
    }

    /// Opens a copy of a tab directly after it, in its group, at the address it shows, and selects
    /// the copy. The copy's history starts at that address. A tab that has shown nothing yet is
    /// copied as a new tab. The copy of a pinned tab is not pinned and opens right after the
    /// pinned tabs.
    @discardableResult
    func duplicate(_ tab: BrowserTab) -> BrowserTab {
        let address = tab.page == nil ? tab.current : nil
        let copy = openTab(beside: tab, showing: address == nil ? tab.page ?? .start : nil)
        // The setting that sends a tab opened from a grouped tab to the end of the strip is about
        // new pages; a copy stays beside its original.
        if let index = strip.tabs.firstIndex(where: { $0.id == tab.id }),
            strip.tabs.firstIndex(where: { $0.id == copy.id }) != index + 1
        {
            let group = strip.tabs[index].group
            update { $0.move(copy.id, to: index + 1, joining: group) }
        }
        if let address { copy.open(address) }
        return copy
    }

    /// Closes every tab of this window but `tab` and the pinned tabs, those in collapsed groups
    /// included. The kept tab is selected first, so no other tab is shown on the way. Groups left
    /// without tabs go.
    func closeTabs(except tab: BrowserTab) {
        guard tabs[tab.id] === tab else { return }
        select(tab)
        for entry in strip.tabs where entry.id != tab.id && !entry.isPinned {
            if let other = tabs[entry.id] { close(other) }
        }
    }

    /// Whether an item for one of these commands can run on the tab it was opened for. Nil for any
    /// other item, and for a Tab menu item, which acts on the selected tab. Either way the item
    /// takes the title for the tab it acts on, so Pin Tab reads Unpin Tab for a pinned tab.
    func validateTabCommand(_ item: NSMenuItem) -> Bool? {
        guard let command = TabCommand(action: item.action) else { return nil }
        let tab = item.representedObject as? BrowserTab
        item.title = title(of: command, on: (tab ?? selectedTab)?.id)
        return tab.map { canRun(command, on: $0) }
    }

    // MARK: - Actions

    @objc func reloadTab(_ sender: Any?) { run(.reload, from: sender) }
    @objc func duplicateTab(_ sender: Any?) { run(.duplicate, from: sender) }
    @objc func togglePinnedTab(_ sender: Any?) { run(.pin, from: sender) }
    @objc func closeOtherTabs(_ sender: Any?) { run(.closeOthers, from: sender) }

    /// An item of a tab's menu carries the tab it was opened for; anything else acts on the
    /// selected tab.
    private func run(_ command: TabCommand, from sender: Any?) {
        let chosen = (sender as? NSMenuItem)?.representedObject as? BrowserTab
        if let tab = chosen ?? selectedTab { run(command, on: tab) }
    }
}
