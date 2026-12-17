import AppKit
import Interface
import Profile
import Workspace

extension BrowserWindow {
    /// Feed the address field from the tabs of `windows`, bookmarks and history,
    /// and open the one the user chooses.
    func connectSuggestions(among windows: @escaping @MainActor () -> [BrowserWindow], profile: UserProfile) {
        address.suggestions.icons = icons
        address.suggestions.sources = { [weak self] in
            guard let self else { return AddressSuggestions.Sources() }
            // This window's tabs come first, each window's in strip order.
            let tabs = ([self] + windows().filter { $0 !== self }).flatMap { window in
                window.strip.tabs.compactMap { window.tabs[$0.id] }
            }
            return AddressSuggestions.Sources(
                openTabs: tabs.compactMap { tab in
                    guard tab !== self.selectedTab, let url = tab.current, tab.page != .start else {
                        return nil
                    }
                    return Suggestions.TabCandidate(id: tab.id, title: tab.title, url: url)
                },
                bookmarks: Self.links(in: profile.bookmarks.value),
                history: profile.history.value.visits.filter { $0.url != self.selectedTab?.current },
                searchTemplate: profile.settings.value.searchTemplate
            )
        }
        address.suggestions.onActivate = { [weak self] suggestion in
            self?.open(suggestion, among: windows())
        }
        address.onRevert = { [weak self] in self?.selectedTab?.revertAddress() }
    }

    /// An open tab is selected where it is and this window's tab keeps its page; anything else opens
    /// in this window's tab.
    private func open(_ suggestion: Suggestion, among windows: [BrowserWindow]) {
        guard let current = selectedTab else { return }
        switch suggestion.target {
        case .url(let url): current.open(url)
        case .tab(let id, _):
            guard let owner = ([self] + windows).first(where: { $0.tabs[id] != nil }),
                let tab = owner.tabs[id]
            else { return }
            current.revertAddress()
            owner.select(tab)
            if owner !== self { owner.window?.makeKeyAndOrderFront(nil) }
        }
    }

    /// Every bookmarked link: the bar's before the other folder's, each folder in display order.
    private static func links(in tree: BookmarkTree) -> [Suggestions.BookmarkCandidate] {
        func links(below folder: BookmarkID) -> [Suggestions.BookmarkCandidate] {
            tree.children(of: folder).flatMap { node in
                node.url.map { [Suggestions.BookmarkCandidate(title: node.title, url: $0)] }
                    ?? links(below: node.id)
            }
        }
        return links(below: tree.bar) + links(below: tree.other)
    }
}
