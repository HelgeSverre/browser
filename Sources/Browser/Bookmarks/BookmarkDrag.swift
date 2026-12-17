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
    static let folderEdge = 0.25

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

/// The mark of a drop: a thin line in the space between two items, or a frame around the folder
/// that takes the piece. It is decoration: the pointer passes through it and assistive technology
/// does not meet it.
@MainActor
final class BookmarkDropIndicator: NSView {
    enum Shape: Equatable {
        case line
        case frame(radius: CGFloat)
    }

    static let lineWidth: CGFloat = 2
    static let frameWidth: CGFloat = 1.5
    static let frameFillAlpha = 0.12

    private(set) var shape = Shape.line

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        setAccessibilityElement(false)
        setAccessibilityIdentifier("bookmark-drop")
    }

    required init?(coder: NSCoder) { nil }

    /// Shows the mark at `frame` of `parent`, above everything else `parent` holds.
    func show(_ shape: Shape, at frame: NSRect, in parent: NSView) {
        if superview !== parent || parent.subviews.last !== self {
            parent.addSubview(self, positioned: .above, relativeTo: nil)
        }
        self.shape = shape
        self.frame = frame
        isHidden = false
        needsDisplay = true
    }

    func hide() { isHidden = true }

    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        let accent = interfaceTheme.palette.accent
        switch shape {
        case .line:
            layer?.backgroundColor = accent.cgColor
            layer?.cornerRadius = Self.lineWidth / 2
            layer?.borderWidth = 0
        case .frame(let radius):
            layer?.backgroundColor = accent.withAlpha(Self.frameFillAlpha).cgColor
            layer?.cornerRadius = radius
            layer?.borderWidth = Self.frameWidth
            layer?.borderColor = accent.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// Following a press on a bookmark until its release, as the bar and the panel both do.
@MainActor
enum BookmarkDrag {
    private static let escapeKey: UInt16 = 53

    /// What a followed press reads from a window: its drags, its release and the keys, of which
    /// Escape gives a drag up.
    static let events: NSEvent.EventTypeMask = [.leftMouseUp, .leftMouseDragged, .keyDown]

    /// Follows a press. Once the pointer has travelled past the tab strip's threshold the press is
    /// a drag: `begin` is called once, `move` with each drag event from then on, and `end` with
    /// whether the piece is dropped. Escape ends the drag without a drop.
    ///
    /// The events are read here because a release outside the view may never reach `mouseUp`.
    ///
    /// - Parameter begin: Returns false when there is nothing to drag any more.
    /// - Returns: The release, when the press never became a drag, and nil otherwise.
    static func follow(
        _ press: NSEvent,
        next: () -> NSEvent?,
        begin: () -> Bool,
        move: (NSEvent) -> Void,
        end: (_ drops: Bool) -> Void
    ) -> NSEvent? {
        let start = press.locationInWindow
        var isDragging = false
        var isOver = false
        while let event = next() {
            switch event.type {
            case .leftMouseUp:
                if isDragging { end(true) }
                return isDragging || isOver ? nil : event
            case .leftMouseDragged where !isOver:
                if !isDragging {
                    let point = event.locationInWindow
                    guard hypot(point.x - start.x, point.y - start.y) > TabStripView.dragThreshold else {
                        continue
                    }
                    guard begin() else {
                        isOver = true
                        continue
                    }
                    isDragging = true
                }
                move(event)
            case .keyDown where event.keyCode == escapeKey && isDragging:
                end(false)
                isDragging = false
                isOver = true
            default: continue
            }
        }
        // The events ran out before a release: nothing is dropped.
        if isDragging { end(false) }
        return nil
    }
}

/// Drops on the bar and the side panel: a bookmark moved by dragging it, and a tab dragged from
/// the strip, which leaves a link to its page.
extension BookmarkController {
    func configureDrops(in window: BrowserWindow) {
        bar.onDrop = { [weak self] id, target in self?.drop(id, at: target) }
        panel.onDrop = { [weak self] id, target in self?.drop(id, at: target) }
        window.tabStrip.outsideDrop = TabStripView.OutsideDrop(
            hover: { [weak self] tab, point in self?.indicateDrop(ofTab: tab, at: point) != nil },
            drop: { [weak self] tab, point in self?.dropTab(tab, at: point) }
        )
    }

    /// Move a bookmark, with everything a folder holds, to where it was dropped. A folder that
    /// takes it opens in the panel, so the row stays in view.
    func drop(_ id: BookmarkID, at target: BookmarkDrop.Target) {
        if case .folder(let folder) = target.mark { panel.expand(folder) }
        try? store.update { try $0.move(id, to: target.folder, at: target.index) }
    }

    /// The link a dragged tab leaves. The pages the shell draws itself have no bookmark, as with
    /// "Bookmark This Page".
    private func link(forTab id: TabID) -> Bookmark? {
        guard let tab = window?.tabs[id], let url = tab.current, url.isWebAddress else { return nil }
        return Bookmark(title: tab.title, url: url, added: now())
    }

    /// Shows where a tab held at a point of the window would leave its link, in whichever of the
    /// bar and the panel is on screen. Nil, and nothing shown, where neither takes it.
    @discardableResult
    func indicateDrop(ofTab id: TabID, at point: NSPoint?) -> BookmarkDrop.Target? {
        func isShown(_ view: NSView) -> Bool { view.window != nil && !view.isHiddenOrHasHiddenAncestor }
        let held = link(forTab: id) == nil ? nil : point
        let inBar = bar.indicateDrop(at: isShown(bar) ? held.map { bar.convert($0, from: nil) } : nil)
        let inPanel = panel.indicateDrop(
            at: isShown(panel) ? held.map { panel.convert($0, from: nil) } : nil
        )
        return inBar ?? inPanel
    }

    /// Add one link to the tab's page where the tab was dropped. The tab stays in the strip.
    func dropTab(_ id: TabID, at point: NSPoint) {
        let target = indicateDrop(ofTab: id, at: point)
        indicateDrop(ofTab: id, at: nil)
        guard let target, let link = link(forTab: id) else { return }
        if case .folder(let folder) = target.mark { panel.expand(folder) }
        try? store.update { try $0.add(link, to: target.folder, at: target.index) }
    }
}
