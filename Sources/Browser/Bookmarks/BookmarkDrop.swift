import AppKit
import Interface
import Profile
import Workspace

/// Where a bookmark dragged over the bar or the side panel lands, as pure functions of the tree,
/// what the view shows and the place the pointer holds the piece at.
///
/// The piece goes into the space between two items, or into a folder it is held on. A folder takes
/// the piece at its end. The same rules place a link that is not in the tree yet, such as one made
/// from a dragged tab.
enum BookmarkDrop {
    /// How a view shows where the piece would land.
    enum Mark: Equatable {
        /// A line in the space between two items. `at` is its centre along the items: across the
        /// bar, or down from the top of the tree. `depth` is the level it is at in the tree.
        case line(at: CGFloat, depth: Int)
        /// The folder that takes the piece is marked itself. In the bar the bar root stands for the
        /// button that holds the items that did not fit.
        case folder(BookmarkID)
    }

    /// A place the piece can be dropped.
    struct Target: Equatable {
        let folder: BookmarkID
        /// The place among the folder's children the piece ends at, as
        /// `BookmarkTree.move(_:to:at:)` and `BookmarkTree.add(_:to:at:)` take it.
        let index: Int
        let mark: Mark
    }

    /// What the bar shows, across its width.
    struct Bar: Equatable {
        struct Item: Equatable {
            let id: BookmarkID
            let span: ClosedRange<CGFloat>
        }

        /// The items shown, from the leading edge. They are the first children of the bar root.
        var items: [Item] = []
        /// The button holding the items that did not fit, when there are any.
        var overflow: ClosedRange<CGFloat>?
        /// The "Other bookmarks" button, when it is shown.
        var other: ClosedRange<CGFloat>?
    }

    /// One row of the panel's tree.
    struct Row: Equatable {
        let id: BookmarkID
        let depth: Int
        /// Whether a folder shows what it holds.
        let isOpen: Bool
    }

    /// The part of a folder's item, at each end, that belongs to the space beside it. The rest of
    /// the item takes the piece into the folder.
    private static let folderEdge = 0.25

    // MARK: The bar

    /// Where a piece held at `x` in the bar lands.
    ///
    /// Before the middle of an item it goes before that item and after the middle it goes after
    /// it. The middle half of a folder takes it into the folder. The overflow button takes it at
    /// the end of the bar and "Other bookmarks" at the end of the other root.
    ///
    /// - Parameter dragging: The bookmark that is moved, or nil for a link that is new to the tree.
    /// - Returns: Nil where the piece cannot go: a folder into itself or into a folder it holds,
    ///   and a place that would leave the tree as it is.
    static func target(
        at x: CGFloat,
        in bar: Bar,
        dragging: BookmarkID?,
        tree: BookmarkTree
    ) -> Target? {
        if let other = bar.other, x >= other.lowerBound {
            return target(into: tree.other, dragging: dragging, tree: tree)
        }
        if let overflow = bar.overflow, x >= overflow.lowerBound {
            return target(into: tree.bar, dragging: dragging, tree: tree)
        }
        for item in bar.items where tree.node(item.id)?.isFolder == true {
            let edge = (item.span.upperBound - item.span.lowerBound) * folderEdge
            if x >= item.span.lowerBound + edge, x <= item.span.upperBound - edge {
                return target(into: item.id, dragging: dragging, tree: tree)
            }
        }
        let gap = bar.items.count { ($0.span.lowerBound + $0.span.upperBound) / 2 < x }
        let half = BookmarksBarLayout.gap / 2
        let line: CGFloat =
            if bar.items.isEmpty {
                BookmarksBarLayout.inset
            } else if gap == bar.items.count {
                bar.items[gap - 1].span.upperBound + half
            } else {
                bar.items[gap].span.lowerBound - half
            }
        return target(
            in: tree.bar,
            before: gap,
            mark: .line(at: line, depth: 0),
            dragging: dragging,
            tree: tree
        )
    }

    // MARK: The tree

    /// The distance from the top of one row to the top of the next.
    static var rowStep: CGFloat { TreeViewStyle.rowHeight + TreeViewStyle.spacing }

    /// Where a piece held at `point` in the panel's tree lands. The point is measured from the
    /// tree's leading edge and down from its top.
    ///
    /// In the upper half of a row the piece goes above it and in the lower half below it. The
    /// middle half of a folder's row takes it into the folder. Where the space between two rows
    /// could belong to more than one level, as under the last row of an open folder, the piece
    /// takes the deepest level whose marks start at or before the pointer.
    ///
    /// The other root's row is not in the bar, so the space under it and under what it holds
    /// belongs to the other root.
    ///
    /// - Parameter dragging: The bookmark that is moved, or nil for a link that is new to the tree.
    /// - Returns: Nil where the piece cannot go: a folder into itself or into a folder it holds,
    ///   and a place that would leave the tree as it is.
    static func target(
        at point: CGPoint,
        in rows: [Row],
        dragging: BookmarkID?,
        tree: BookmarkTree
    ) -> Target? {
        var gap = 0
        if point.y >= 0 {
            let index = Int(point.y / rowStep)
            if index >= rows.count {
                gap = rows.count
            } else {
                let offset = point.y - CGFloat(index) * rowStep
                let height = TreeViewStyle.rowHeight
                let row = rows[index]
                if tree.node(row.id)?.isFolder == true, offset >= height * folderEdge,
                    offset <= height * (1 - folderEdge)
                {
                    return target(into: row.id, dragging: dragging, tree: tree)
                }
                gap = offset < height / 2 ? index : index + 1
            }
        }
        let above = rows.prefix(gap)
        // Everything under the other root's row is the other root's.
        let underOther = above.contains { $0.id == tree.other }
        var deepest = 0
        if let last = above.last {
            let holds = last.isOpen && tree.node(last.id)?.isFolder == true
            deepest = holds ? last.depth + 1 : last.depth
        }
        let shallowest = max(gap < rows.count ? rows[gap].depth : 0, underOther ? 1 : 0)
        guard shallowest <= deepest else {
            // The other root is closed, so its row stands for what it holds.
            return target(into: tree.other, dragging: dragging, tree: tree)
        }
        let pointed = Int(((point.x - TreeViewStyle.markX(depth: 0)) / TreeViewStyle.indent).rounded(.down))
        let depth = min(max(pointed, shallowest), deepest)
        let mark = Mark.line(at: CGFloat(gap) * rowStep - TreeViewStyle.spacing / 2, depth: depth)
        guard depth > 0 else {
            return target(
                in: tree.bar,
                before: above.count { $0.depth == 0 },
                mark: mark,
                dragging: dragging,
                tree: tree
            )
        }
        guard let parent = above.lastIndex(where: { $0.depth == depth - 1 }) else { return nil }
        return target(
            in: rows[parent].id,
            before: above[(parent + 1)...].count { $0.depth == depth },
            mark: mark,
            dragging: dragging,
            tree: tree
        )
    }

    // MARK: Destinations

    /// The end of a folder, marked on the folder itself.
    private static func target(into folder: BookmarkID, dragging: BookmarkID?, tree: BookmarkTree) -> Target?
    {
        target(
            in: folder,
            before: tree.children(of: folder).count,
            mark: .folder(folder),
            dragging: dragging,
            tree: tree
        )
    }

    /// The place before the child at `gap` of a folder as it is now. Moving a bookmark that is in
    /// the folder already, from before that place, takes one from the index it ends at.
    private static func target(
        in folder: BookmarkID,
        before gap: Int,
        mark: Mark,
        dragging: BookmarkID?,
        tree: BookmarkTree
    ) -> Target? {
        guard tree.node(folder)?.isFolder == true else { return nil }
        guard let dragging else { return Target(folder: folder, index: gap, mark: mark) }
        var ancestor: BookmarkID? = folder
        while let current = ancestor {
            guard current != dragging else { return nil }
            ancestor = tree.parent(of: current)
        }
        var index = gap
        if tree.parent(of: dragging) == folder,
            let from = tree.children(of: folder).firstIndex(where: { $0.id == dragging })
        {
            if from < gap { index -= 1 }
            guard index != from else { return nil }
        }
        return Target(folder: folder, index: index, mark: mark)
    }
}
