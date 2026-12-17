import AppKit
import Interface
import Workspace

/// Searching the window's tabs: the command, the button at the end of the strip and what the panel
/// lists.
extension BrowserWindow {
    static let tabSearchCommands = [
        MenuCommand(
            menu: .tab,
            title: "Search Tabs",
            action: #selector(searchTabs(_:)),
            key: "a",
            modifiers: [.command, .shift]
        )
    ]

    func configureTabSearch() {
        tabStrip.search.target = self
        tabSearch.onChoose = { [weak self] id in self?.update { $0.select(id) } }
    }

    /// Every tab of this window in strip order, including those of collapsed groups.
    private var tabSearchEntries: [TabSearch.Entry] {
        strip.tabs.compactMap { entry in
            guard let tab = tabs[entry.id] else { return nil }
            let url = tab.page == nil ? tab.current : nil
            let group = strip.groups.first { $0.id == entry.group }?.name
            return TabSearch.Entry(
                id: entry.id,
                title: tab.title,
                address: url?.absoluteString ?? "",
                host: url?.host,
                group: group.flatMap { $0.isEmpty ? nil : $0 },
                icon: tab.icon
            )
        }
    }

    /// Opens the list of this window's tabs under the button at the end of the strip, or closes it.
    @objc func searchTabs(_ sender: Any?) {
        tabSearch.toggle(tabSearchEntries, selected: strip.selected, relativeTo: tabStrip.search)
    }
}
