import AppKit
import Interface
import Profile

/// Where the panel's parts go, and how its rows are named, as pure functions.
enum BookmarksPanelLayout {
    static let paddingX = Space.x8
    static let paddingY = Space.x12
    /// How far the heading, its button and the hint stand in from the rows' edges.
    static let inset = Space.x8
    static let headerHeight = Height.chip
    /// Space between the heading and the first row.
    static let headerGap = Space.x8 + TreeViewStyle.spacing
    /// Space between the hint's text and its button.
    static let hintGap = Space.x10

    /// The top of the rows, or of the hint's block, below the heading.
    static var contentTop: CGFloat { paddingY + headerHeight + headerGap }

    /// The frame of the row at `index` in a tree of `height`, whose origin is at its bottom left.
    static func rowFrame(index: Int, width: CGFloat, height: CGFloat) -> CGRect {
        let step = TreeViewStyle.rowHeight + TreeViewStyle.spacing
        return CGRect(
            x: 0,
            y: height - CGFloat(index) * step - TreeViewStyle.rowHeight,
            width: width,
            height: TreeViewStyle.rowHeight
        )
    }

    /// The index of the row under a height measured down from the top of the tree. Nil in the
    /// space between two rows and outside them.
    static func rowIndex(atDepth depth: CGFloat, count: Int) -> Int? {
        let step = TreeViewStyle.rowHeight + TreeViewStyle.spacing
        guard depth >= 0 else { return nil }
        let index = Int(depth / step)
        guard index < count, depth - CGFloat(index) * step < TreeViewStyle.rowHeight else { return nil }
        return index
    }

    /// The tree's nodes for a bookmark tree: what the bar root holds, then the other root as a
    /// folder when it holds anything. A row is named by its place, as `BookmarkLook` names it.
    static func nodes(of tree: BookmarkTree, icon: (URL) -> NSImage? = { _ in nil }) -> [TreeNode] {
        func nodes(in folder: BookmarkID, path: String) -> [TreeNode] {
            tree.children(of: folder).enumerated().map { index, bookmark in
                let place = BookmarkLook.place(index, in: path)
                return TreeNode(
                    id: bookmark.id,
                    title: BookmarkLook.title(of: bookmark),
                    url: bookmark.url,
                    leading: BookmarkLook.leading(of: bookmark, image: bookmark.url.flatMap(icon)),
                    children: bookmark.isFolder ? nodes(in: bookmark.id, path: place) : nil,
                    identifier: place
                )
            }
        }
        var top = nodes(in: tree.bar, path: BookmarkLook.barPlace)
        let others = nodes(in: tree.other, path: BookmarkLook.otherPlace)
        if !others.isEmpty {
            top.append(
                .folder(
                    id: tree.other,
                    title: "Other bookmarks",
                    children: others,
                    identifier: BookmarkLook.otherPlace
                )
            )
        }
        return top
    }
}
