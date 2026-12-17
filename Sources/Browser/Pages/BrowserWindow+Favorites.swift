import AppKit
import Profile

/// Favorites: pinning the selected tab's page to the start page and taking it off again. The star
/// stays the bookmark; a page becomes a favorite only through these commands.
extension BrowserWindow {
    static let favoriteCommands: [MenuCommand] = [
        .separator(in: .bookmarks),
        MenuCommand(
            menu: .bookmarks,
            title: "Pin to Favorites",
            action: #selector(pinToFavorites(_:)),
            isEnabled: { $0.canPinPage }
        ),
        MenuCommand(
            menu: .bookmarks,
            title: "Unpin from Favorites",
            action: #selector(unpinFromFavorites(_:)),
            isEnabled: { $0.pinnedFavorite != nil }
        ),
    ]

    /// The selected tab's address when it shows a web page. The pages the shell draws are not pinned.
    private var pinnableURL: URL? {
        guard let url = selectedTab?.current, url.isWebAddress else { return nil }
        return url
    }

    /// The favorite of the selected tab's page, when that page is pinned.
    var pinnedFavorite: Favorite? {
        guard let url = pinnableURL else { return nil }
        return profile.favorites.value.pinned.first { $0.url == url }
    }

    private var canPinPage: Bool { pinnableURL != nil && pinnedFavorite == nil }

    /// Add the selected tab's page after the other favorites, under the page's title.
    @objc func pinToFavorites(_ sender: Any?) {
        guard canPinPage, let tab = selectedTab, let url = pinnableURL else { return }
        // While another page loads, the tab's title is not this page's.
        let title = tab.load == .idle ? tab.title : url.host() ?? url.absoluteString
        profile.favorites.update { $0.pinned.append(Favorite(title: title, url: url)) }
    }

    @objc func unpinFromFavorites(_ sender: Any?) {
        if let favorite = pinnedFavorite { unpinFavorite(favorite.id) }
    }

    func unpinFavorite(_ id: Favorite.ID) {
        profile.favorites.update { $0.pinned.removeAll { $0.id == id } }
    }
}
