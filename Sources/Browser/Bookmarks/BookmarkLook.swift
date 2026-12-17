import AppKit
import Interface
import Profile

/// How a bookmark is shown wherever it appears: in the bar, in a folder's list and in menus.
enum BookmarkLook {
    /// A bookmark saved without a title is named after its address.
    static func title(of bookmark: Bookmark) -> String {
        if !bookmark.title.isEmpty { return bookmark.title }
        return bookmark.url.map { $0.host() ?? $0.absoluteString } ?? "Untitled"
    }

    /// A link without a page icon shows its first letter on a hue that stays the same for its host
    /// across launches, which the standard hasher does not.
    static func hue(for url: URL) -> Hue {
        var hash: UInt32 = 2_166_136_261
        for byte in (url.host() ?? url.absoluteString).lowercased().utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }
        let hues = Hue.allCases
        return hues[Int(hash % UInt32(hues.count))]
    }

    /// A link chosen with Command held opens in a new tab.
    static func opensNewTab(_ event: NSEvent?) -> Bool {
        event?.modifierFlags.contains(.command) == true
    }

    static func leading(of bookmark: Bookmark, image: NSImage? = nil) -> Leading {
        guard let url = bookmark.url else { return .icon(.folder) }
        if let image { return .image(image) }
        return .letter(title(of: bookmark), hue(for: url))
    }

    /// Automation names a bookmark's row by its place: its position counted from one at each level
    /// below the bar, as `bookmark-row-3-2`, or below the other root, as `bookmark-row-other-1`.
    /// The panel's tree and the lists that open from the bar use the same names.
    static let barPlace = "bookmark-row"
    static let otherPlace = "bookmark-row-other"

    /// The place of the item at `index` of the folder at `place`.
    static func place(_ index: Int, in place: String) -> String { "\(place)-\(index + 1)" }

    /// The place of a bookmark in the tree, or nil for one that is not in it.
    static func place(of id: BookmarkID, in tree: BookmarkTree) -> String? {
        if id == tree.bar { return barPlace }
        if id == tree.other { return otherPlace }
        guard let parent = tree.parent(of: id), let path = place(of: parent, in: tree),
            let index = tree.children(of: parent).firstIndex(where: { $0.id == id })
        else { return nil }
        return place(index, in: path)
    }
}
