import AppKit
import Interface
import Profile

/// A favorite on the start page. A press opens the page in the start page's own tab; its menu takes
/// it off the start page.
@MainActor
final class PinnedFavoriteTile: FavoriteTile {
    let favorite: Favorite
    var onRemove: () -> Void = {}

    init(_ favorite: Favorite) {
        self.favorite = favorite
        let host = favorite.url.host() ?? favorite.url.absoluteString
        super.init(
            favorite.title.isEmpty ? host : favorite.title,
            address: favorite.url.absoluteString,
            hue: BookmarkLook.hue(for: favorite.url)
        )
    }

    /// What a right click on the tile offers.
    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let remove = menu.addItem(
            withTitle: "Remove from Favorites",
            action: #selector(removeFromMenu(_:)),
            keyEquivalent: ""
        )
        remove.target = self
        return menu
    }

    @objc private func removeFromMenu(_ sender: Any?) { onRemove() }

    /// A right click or a control-click, which the window hands here.
    override func rightMouseDown(with event: NSEvent) {
        KitMenu.popUpContextMenu(contextMenu(), named: .favorite, with: event, for: self)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        [
            NSAccessibilityCustomAction(name: "Remove from Favorites") { [weak self] in
                self?.onRemove()
                return true
            }
        ]
    }

    override func accessibilityPerformShowMenu() -> Bool {
        KitMenu.popUp(contextMenu(), named: .favorite, at: NSPoint(x: 0, y: bounds.maxY), in: self)
        return true
    }
}

extension PinnedFavoriteTile: ContextMenuHost {}
