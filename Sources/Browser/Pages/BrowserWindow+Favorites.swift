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

    /// The favorite of the selected tab's page, when that page is pinned.
    var pinnedFavorite: Favorite? {
        guard let url = selectedTab?.committedWebPage?.url else { return nil }
        return profile.favorites.value.pinned.first { $0.url == url }
    }

    private var canPinPage: Bool { selectedTab?.committedWebPage != nil && pinnedFavorite == nil }

    /// Add the selected tab's page after the other favorites, under the page's title.
    @objc func pinToFavorites(_ sender: Any?) {
        guard let page = selectedTab?.committedWebPage, pinnedFavorite == nil else { return }
        profile.favorites.update { $0.pinned.append(Favorite(title: page.title, url: page.url)) }
    }

    @objc func unpinFromFavorites(_ sender: Any?) {
        if let favorite = pinnedFavorite { unpinFavorite(favorite.id) }
    }

    func unpinFavorite(_ id: Favorite.ID) {
        profile.favorites.update { $0.pinned.removeAll { $0.id == id } }
    }
}
