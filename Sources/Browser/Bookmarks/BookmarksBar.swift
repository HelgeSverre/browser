import AppKit
import Interface
import Profile

/// The bookmarks bar: the links and folders of the bar root, then "Other bookmarks" for the other
/// root when it holds anything. It follows the stored tree. Items that do not fit move into a list
/// behind a trailing button.
@MainActor
final class BookmarksBar: NSView {
    /// The side of the page the bar is on. It decides the bar's padding and which way folders open.
    enum Edge: Equatable {
        case top, bottom
    }

    var edge = Edge.top {
        didSet {
            guard edge != oldValue else { return }
            folders.close()
            rule.isHidden = edge == .top
            needsLayout = true
        }
    }

    /// The side its folder lists and editing panels open on: towards the page, away from the window edge.
    var popoverEdge: PopoverEdge { edge == .top ? .below : .above }

    /// Open a link. The flag asks for a new tab.
    var onOpen: (URL, _ inNewTab: Bool) -> Void = { _, _ in }
    var onImport: () -> Void = {}
    /// A right click on an item, or on empty bar when there is no id.
    var onContextMenu: (BookmarkID?, NSEvent) -> Void = { _, _ in }
    /// The menu of a bookmark asked for without a pointer, to open at a point of the bar.
    var onShowMenu: (BookmarkID, NSPoint) -> Void = { _, _ in }
    /// The menu for a right click on a row of a folder's list.
    var menuForRow: (BookmarkID) -> NSMenu? = { _ in nil } {
        didSet { folders.menuForRow = menuForRow }
    }
    /// Open a folder's links as a tab group, from the last row of its list.
    var onOpenAll: (BookmarkID) -> Void = { _ in }
    /// An item was dragged and dropped at a place of the tree.
    var onDrop: (BookmarkID, BookmarkDrop.Target) -> Void = { _, _ in }
    /// Where a followed press on an item reads what comes next. Tests supply their own.
    lazy var nextPointerEvent: () -> NSEvent? = { [weak self] in
        self?.window?.nextEvent(matching: BookmarkDrag.events)
    }

    private let store: Store<BookmarkTree>
    private var observation: Profile.Observation?
    /// The children of the bar root, in order, each with its item.
    private(set) var items: [(bookmark: Bookmark, view: BookmarkBarItem)] = []
    /// How many of `items` are shown; the rest are behind the overflow button.
    private(set) var visibleCount = 0
    let other = BookmarkBarItem(title: "Other bookmarks", leading: .icon(.folder), kind: .folder)
    let overflow = IconButton(.chevronRight, label: "More Bookmarks", size: .field)
    let empty = BookmarksEmptyHint()
    let folders: BookmarkFolderMenu
    private let rule = Separator()
    /// Shows where a dragged piece would land.
    let dropIndicator = BookmarkDropIndicator()
    /// The item being dragged along the bar.
    private(set) var dragged: BookmarkID?
    /// Where a release now would put the piece held over the bar.
    private(set) var dropTarget: BookmarkDrop.Target? {
        didSet { if dropTarget != oldValue { needsLayout = true } }
    }

    private let icons: PageIcons

    init(bookmarks store: Store<BookmarkTree>, icons: PageIcons = PageIcons()) {
        self.store = store
        self.icons = icons
        folders = BookmarkFolderMenu(bookmarks: store, icons: icons)
        super.init(frame: .zero)
        rule.isHidden = true
        for view in [rule, empty, overflow, other] { addSubview(view) }
        setAccessibilityIdentifier("bookmarks-bar")
        other.setAccessibilityIdentifier("bookmarks-other")
        overflow.setAccessibilityIdentifier("bookmarks-overflow")
        other.onPress = { [weak self] in
            guard let self else { return }
            toggle(.folder(store.value.other), from: other, alignment: .end)
        }
        overflow.onPress = { [weak self] in
            guard let self else { return }
            let rest = items.dropFirst(visibleCount).map(\.bookmark.id)
            toggle(.items(rest), from: overflow, alignment: .end)
        }
        empty.action.onPress = { [weak self] in self?.onImport() }
        folders.onOpen = { [weak self] url, inNewTab in self?.onOpen(url, inNewTab) }
        folders.onChange = { [weak self] in self?.showOpenFolder() }
        folders.onOpenAll = { [weak self] folder in self?.onOpenAll(folder) }
        observation = store.observe { [weak self] _, _ in self?.reload() }
        reload()
    }

    required init?(coder: NSCoder) { nil }

    /// Stop following the store and close any open list.
    func close() {
        observation?.cancel()
        observation = nil
        folders.close()
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The item of a bookmark that is shown in the bar itself.
    func item(for id: BookmarkID) -> BookmarkBarItem? {
        items.prefix(visibleCount).first { $0.bookmark.id == id }?.view
    }

    var visibleItems: [BookmarkBarItem] { items.prefix(visibleCount).map(\.view) }

    // MARK: Content

    func refreshIcons() {
        for (bookmark, view) in items {
            view.button.leading = BookmarkLook.leading(
                of: bookmark,
                image: bookmark.url.flatMap { icons[$0] }
            )
        }
    }

    private func reload() {
        // A list shows what its folder held when it opened.
        folders.close()
        for item in items { item.view.removeFromSuperview() }
        let tree = store.value
        items = tree.children(of: tree.bar).map { bookmark in
            let view = BookmarkBarItem(bookmark, image: bookmark.url.flatMap { icons[$0] })
            view.onPress = { [weak self, weak view] in
                guard let self, let view else { return }
                press(bookmark, view)
            }
            view.onShowMenu = { [weak self, weak view] in
                guard let self, let view else { return }
                folders.close()
                onShowMenu(bookmark.id, NSPoint(x: view.frame.minX, y: view.frame.maxY))
            }
            addSubview(view)
            return (bookmark, view)
        }
        for (index, item) in items.enumerated() {
            item.view.setAccessibilityIdentifier("bookmark-\(index + 1)")
        }
        empty.isHidden = !items.isEmpty
        other.isHidden = tree.children(of: tree.other).isEmpty
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Open a link, in a new tab when the press ended with Command held, or toggle a folder's list.
    private func press(
        _ bookmark: Bookmark,
        _ view: BookmarkBarItem,
        with event: NSEvent? = NSApp.currentEvent
    ) {
        if let url = bookmark.url {
            folders.close()
            onOpen(url, BookmarkLook.opensNewTab(event))
        } else {
            toggle(.folder(bookmark.id), from: view, alignment: .start)
        }
    }

    // MARK: Folders

    private func toggle(_ source: BookmarkFolderMenu.Source, from anchor: NSView, alignment: PopoverAlignment)
    {
        if folders.source == source {
            folders.close()
            return
        }
        // The list opens from the bar's edge, so it clears the rule between the bar and the page.
        let column = anchor.convert(anchor.bounds, to: self)
        let rect = convert(
            NSRect(x: column.minX, y: 0, width: column.width, height: bounds.height),
            to: anchor
        )
        folders.open(
            source,
            relativeTo: anchor,
            rect: rect,
            edge: popoverEdge,
            alignment: alignment
        )
    }

    /// Keep the hovered look on the button whose list is open.
    private func showOpenFolder() {
        for item in items {
            item.view.isOpen = folders.source == .folder(item.bookmark.id)
        }
        other.isOpen = folders.source == .folder(store.value.other)
        if case .items = folders.source { overflow.isOn = true } else { overflow.isOn = false }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let rules = BookmarksBarLayout.self
        let height = Height.barItem
        let y = rules.itemY(edge: edge, height: bounds.height)
        rule.frame = NSRect(x: 0, y: 0, width: bounds.width, height: SeparatorStyle.thickness)

        var end = bounds.width - rules.inset
        if !other.isHidden {
            let width = other.fittingWidth
            other.frame = NSRect(x: end - width, y: y, width: width, height: height)
            end = other.frame.minX - rules.gap
        }
        let available = max(0, end - rules.inset)
        if items.isEmpty {
            empty.frame = NSRect(
                x: rules.inset,
                y: y,
                width: min(empty.fittingWidth, available),
                height: height
            )
        }
        let widths = items.map(\.view.fittingWidth)
        let side = IconButton.Size.field.side
        let shown = rules.visibleCount(widths: widths, available: available, overflowWidth: side)
        if shown != visibleCount, case .items = folders.source { folders.close() }
        visibleCount = shown
        var x = rules.inset
        for (index, item) in items.enumerated() {
            item.view.isHidden = index >= shown
            guard index < shown else { continue }
            item.view.frame = NSRect(x: x, y: y, width: widths[index], height: height)
            x += widths[index] + rules.gap
        }
        overflow.isHidden = shown == items.count
        overflow.frame = NSRect(x: x, y: y, width: side, height: side)
        placeDropIndicator(y: y, height: height)
    }

    // MARK: Pointer

    /// Presses on an item come to the bar, which follows them to their release: a press that
    /// travels becomes a drag. The items still track the pointer for their hover look.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var view: NSView? = hit
        while let current = view, current !== self {
            if current is BookmarkBarItem, current !== other { return self }
            view = current.superview
        }
        return hit
    }

    private func shownItem(at point: NSPoint) -> (bookmark: Bookmark, view: BookmarkBarItem)? {
        items.prefix(visibleCount).first { $0.view.frame.contains(point) }
    }

    /// A press on an item opens it on release, or drags it once the pointer has travelled.
    override func mouseDown(with event: NSEvent) {
        guard let item = shownItem(at: convert(event.locationInWindow, from: nil)) else {
            super.mouseDown(with: event)
            return
        }
        Tooltip.shared.hide()
        let id = item.bookmark.id
        item.view.button.interactionOverride = [.hovered, .pressed]
        let release = BookmarkDrag.follow(
            event,
            next: nextPointerEvent,
            begin: { [self] in
                guard store.value.node(id) != nil else { return false }
                folders.close()
                self.item(for: id)?.button.interactionOverride = nil
                dragged = id
                needsLayout = true
                return true
            },
            move: { [self] in indicateDrop(at: convert($0.locationInWindow, from: nil), dragging: id) },
            end: { [self] drops in
                let target = dropTarget
                dragged = nil
                indicateDrop(at: nil)
                if drops, let target { onDrop(id, target) }
            }
        )
        item.view.button.interactionOverride = nil
        if let release { press(item.bookmark, item.view, with: release) }
    }

    /// A right click or a control-click, which the window hands here from the items too.
    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        onContextMenu(shownItem(at: point)?.bookmark.id, event)
    }

    // MARK: Drops

    /// What the bar shows now, as the drop rules read it.
    var dropGeometry: BookmarkDrop.Bar {
        layoutSubtreeIfNeeded()
        func span(_ view: NSView) -> ClosedRange<CGFloat> { view.frame.minX...view.frame.maxX }
        return BookmarkDrop.Bar(
            items: items.prefix(visibleCount).map {
                BookmarkDrop.Bar.Item(id: $0.bookmark.id, span: span($0.view))
            },
            overflow: overflow.isHidden ? nil : span(overflow),
            other: other.isHidden ? nil : span(other)
        )
    }

    /// Shows where a piece held at a point of the bar would land, and returns that place. Nil, and
    /// nothing shown, for no point, a point off the bar and a place the piece cannot go.
    ///
    /// - Parameter dragging: The bookmark that is moved, or nil for a link that is new to the tree.
    @discardableResult
    func indicateDrop(at point: NSPoint?, dragging: BookmarkID? = nil) -> BookmarkDrop.Target? {
        if let point, bounds.contains(point) {
            dropTarget = BookmarkDrop.target(
                at: point.x,
                in: dropGeometry,
                dragging: dragging,
                tree: store.value
            )
        } else {
            dropTarget = nil
        }
        layoutSubtreeIfNeeded()
        return dropTarget
    }

    /// The dragged item is dimmed where it was, and the mark shows where it would go: a line in
    /// the space between two items, or a frame around the button that takes it.
    private func placeDropIndicator(y: CGFloat, height: CGFloat) {
        for item in items { item.view.alphaValue = item.bookmark.id == dragged ? Self.draggedAlpha : 1 }
        let tree = store.value
        switch dropTarget?.mark {
        case .line(let x, _):
            let width = BookmarkDropIndicator.lineWidth
            dropIndicator.show(
                .line,
                at: NSRect(x: x - width / 2, y: y, width: width, height: height),
                in: self
            )
        case .folder(let id):
            let button: NSView? =
                switch id {
                case tree.other: other
                case tree.bar: overflow
                default: item(for: id)
                }
            guard let button, !button.isHidden else { return dropIndicator.hide() }
            dropIndicator.show(.frame(radius: ItemButtonStyle.radius), at: button.frame, in: self)
        case nil: dropIndicator.hide()
        }
    }

    /// How much of a dragged item shows where it was.
    static let draggedAlpha: CGFloat = 0.5

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Bookmarks" }
    override func isAccessibilityEnabled() -> Bool { true }

    /// What the bar shows, from the leading edge.
    override func accessibilityChildren() -> [Any]? {
        var children: [NSView] = items.isEmpty ? [empty] : visibleItems
        if !overflow.isHidden { children.append(overflow) }
        if !other.isHidden { children.append(other) }
        return children
    }
}

extension BookmarksBar: ContextMenuHost {}
