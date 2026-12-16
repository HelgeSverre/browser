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
    /// folder when it holds anything. A row is named by its place, counted from one at each level.
    static func nodes(of tree: BookmarkTree, icon: (URL) -> NSImage? = { _ in nil }) -> [TreeNode] {
        func nodes(in folder: BookmarkID, path: String) -> [TreeNode] {
            tree.children(of: folder).enumerated().map { index, bookmark in
                let place = "\(path)-\(index + 1)"
                return TreeNode(
                    id: bookmark.id,
                    title: BookmarkLook.title(of: bookmark),
                    leading: BookmarkLook.leading(of: bookmark, image: bookmark.url.flatMap(icon)),
                    children: bookmark.isFolder ? nodes(in: bookmark.id, path: place) : nil,
                    identifier: place
                )
            }
        }
        var top = nodes(in: tree.bar, path: "bookmark-row")
        let others = nodes(in: tree.other, path: "bookmark-row-other")
        if !others.isEmpty {
            top.append(
                .folder(
                    id: tree.other,
                    title: "Other bookmarks",
                    children: others,
                    identifier: "bookmark-row-other"
                )
            )
        }
        return top
    }
}

/// What the panel shows while there are no bookmarks: how to add one, over the import action.
@MainActor
final class BookmarksPanelHint: NSView {
    let action = Button("Import bookmarks", kind: .secondary, size: .medium)
    private let message = NSTextField(wrappingLabelWithString: BookmarksEmptyHint.text)

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        message.font = TextStyle.compact.font
        message.isSelectable = false
        message.setAccessibilityElement(false)
        addSubview(message)
        addSubview(action)
        setAccessibilityIdentifier("bookmarks-empty")
        action.setAccessibilityIdentifier("bookmarks-import")
    }

    required init?(coder: NSCoder) { nil }

    var text: String { message.stringValue }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { message.textColor = interfaceTheme.palette.text2.nsColor }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // A text field's cell insets its text by two points on each side.
    private func messageSize(forWidth width: CGFloat) -> NSSize {
        let bounds = NSRect(x: 0, y: 0, width: max(0, width) + 4, height: 10_000)
        let size = message.cell?.cellSize(forBounds: bounds) ?? .zero
        return NSSize(width: bounds.width, height: ceil(size.height))
    }

    /// The height of the text wrapped to a width, the gap and the button.
    func height(forWidth width: CGFloat) -> CGFloat {
        messageSize(forWidth: width).height + BookmarksPanelLayout.hintGap
            + action.intrinsicContentSize.height
    }

    override func layout() {
        super.layout()
        let size = messageSize(forWidth: bounds.width)
        message.frame = NSRect(x: -2, y: 0, width: size.width, height: size.height)
        let button = action.intrinsicContentSize
        action.frame = NSRect(
            x: 0,
            y: size.height + BookmarksPanelLayout.hintGap,
            width: min(button.width, bounds.width),
            height: button.height
        )
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { text }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [action] }
}

/// The bookmarks panel beside the page: the tree of the bar root, then "Other bookmarks" when that
/// root holds anything. It follows the stored tree and keeps its open folders while the window
/// lives. The window's bookmark commands act on what it reports.
@MainActor
final class BookmarksPanel: NSView {
    /// Open a link. The flag asks for a new tab.
    var onOpen: (URL, _ inNewTab: Bool) -> Void = { _, _ in }
    var onImport: () -> Void = {}
    /// Name a new folder: inside the given folder, after the given link, or at the end of the bar.
    var onNewFolder: (BookmarkID?) -> Void = { _ in }
    var onDelete: (BookmarkID) -> Void = { _ in }
    /// A right click on a row, or on empty panel when there is no id.
    var onContextMenu: (BookmarkID?, NSEvent) -> Void = { _, _ in }
    /// The event that is activating a row. Command held then asks for a new tab.
    var currentEvent: () -> NSEvent? = { NSApp.currentEvent }

    let heading = Label("Bookmarks", style: .labelStrong, tone: .tertiary)
    let addFolder = IconButton(.plus, label: "New Folder", size: .small)
    let tree = TreeView(label: "Bookmarks")
    let empty = BookmarksPanelHint()

    private let store: Store<BookmarkTree>
    private var observation: Profile.Observation?
    private let scroller = NSScrollView()
    private let rows = Rows()
    private let rule = Separator(.vertical)

    private let icons: PageIcons

    init(bookmarks store: Store<BookmarkTree>, icons: PageIcons = PageIcons()) {
        self.store = store
        self.icons = icons
        super.init(frame: .zero)
        scroller.drawsBackground = false
        scroller.borderType = .noBorder
        scroller.hasVerticalScroller = true
        scroller.autohidesScrollers = true
        // An overlay scroller takes no room, so the rows keep their width when it shows.
        scroller.scrollerStyle = .overlay
        rows.addSubview(tree)
        scroller.documentView = rows
        heading.setAccessibilityElement(false)
        for view in [heading, addFolder, scroller, empty, rule] { addSubview(view) }

        setAccessibilityIdentifier("bookmarks-panel")
        addFolder.setAccessibilityIdentifier("bookmarks-add-folder")
        tree.setAccessibilityIdentifier("bookmarks-tree")
        // The views that scroll the tree are left out, so the tree is the panel's own child.
        for view in [scroller, scroller.contentView, rows] { view.setAccessibilityElement(false) }

        addFolder.onPress = { [weak self] in
            guard let self else { return }
            onNewFolder(selected)
        }
        empty.action.onPress = { [weak self] in self?.onImport() }
        tree.onSelect = { [weak self] id in
            guard let self, let id = id.base as? BookmarkID, let row = rowFrame(for: id) else { return }
            layoutSubtreeIfNeeded()
            tree.scrollToVisible(row)
        }
        tree.onToggle = { [weak self] _, _ in self?.needsLayout = true }
        tree.onActivate = { [weak self] id in
            guard let self, let id = id.base as? BookmarkID, let url = store.value.node(id)?.url else {
                return
            }
            onOpen(url, BookmarkLook.opensNewTab(currentEvent()))
        }
        observation = store.observe { [weak self] _, _ in self?.reload() }
        reload()
    }

    required init?(coder: NSCoder) { nil }

    /// Stop following the store.
    func close() {
        observation?.cancel()
        observation = nil
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: Content

    /// The bookmark of the selected row.
    var selected: BookmarkID? { tree.selectedID?.base as? BookmarkID }

    /// The folders that show what they hold.
    var expanded: Set<BookmarkID> { Set(tree.expanded.compactMap { $0.base as? BookmarkID }) }

    /// The bookmarks of the rows shown, from the top.
    private var shown: [BookmarkID] { tree.rows.compactMap { $0.node.id.base as? BookmarkID } }

    func refreshIcons(for url: URL) {
        if iconKeys.contains(PageIcons.key(url)) { reload() }
    }

    private var iconKeys = Set<String>()

    private func reload() {
        let bookmarks = store.value
        let before = shown
        iconKeys.removeAll(keepingCapacity: true)
        tree.nodes = BookmarksPanelLayout.nodes(of: bookmarks) {
            iconKeys.insert(PageIcons.key($0))
            return icons[$0]
        }
        // A folder that is gone is forgotten, so a new one never opens by itself.
        tree.expanded = tree.expanded.filter {
            ($0.base as? BookmarkID).flatMap(bookmarks.node)?.isFolder == true
        }
        let after = shown
        // When the selected bookmark is gone the row that took its place is selected, so the
        // keyboard can go on from there.
        if let selected, !after.contains(selected) {
            let index = before.firstIndex(of: selected) ?? 0
            tree.selectedID = after.isEmpty ? nil : AnyHashable(after[min(index, after.count - 1)])
        }
        empty.isHidden = !after.isEmpty
        scroller.isHidden = after.isEmpty
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Open a folder and every folder around it, so what it holds shows.
    func expand(_ id: BookmarkID) {
        let bookmarks = store.value
        var open = tree.expanded
        var next: BookmarkID? = id
        while let folder = next, folder != bookmarks.bar, bookmarks.node(folder)?.isFolder == true {
            open.insert(AnyHashable(folder))
            next = bookmarks.parent(of: folder)
        }
        tree.expanded = open
        needsLayout = true
    }

    /// The frame of a shown bookmark's row, in the tree's coordinates.
    func rowFrame(for id: BookmarkID) -> NSRect? {
        guard let index = shown.firstIndex(of: id) else { return nil }
        layoutSubtreeIfNeeded()
        return BookmarksPanelLayout.rowFrame(
            index: index,
            width: tree.bounds.width,
            height: tree.bounds.height
        )
    }

    /// The bookmark of the row under a point in the panel's coordinates.
    func bookmark(at point: NSPoint) -> BookmarkID? {
        guard !scroller.isHidden, scroller.frame.contains(point) else { return nil }
        let inTree = tree.convert(point, from: self)
        guard inTree.x >= 0, inTree.x < tree.bounds.width else { return nil }
        let rows = shown
        let index = BookmarksPanelLayout.rowIndex(atDepth: tree.bounds.height - inTree.y, count: rows.count)
        return index.map { rows[$0] }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let rules = BookmarksPanelLayout.self
        // The rule is inside the panel, at its trailing edge.
        let width = bounds.width - SeparatorStyle.thickness
        rule.frame = NSRect(x: width, y: 0, width: SeparatorStyle.thickness, height: bounds.height)

        let side = addFolder.size.side
        let start = rules.paddingX + rules.inset
        let end = width - start
        addFolder.frame = NSRect(x: end - side, y: rules.paddingY, width: side, height: side)
        let text = heading.fittingSize
        // The label's cell insets its text by two points.
        heading.frame = NSRect(
            x: start - 2,
            y: rules.paddingY + ((rules.headerHeight - text.height) / 2).rounded(),
            width: max(0, min(text.width, addFolder.frame.minX - Space.x8 - start + 2)),
            height: text.height
        )

        let top = rules.contentTop
        scroller.frame = NSRect(
            x: rules.paddingX,
            y: top,
            width: max(0, width - 2 * rules.paddingX),
            height: max(0, bounds.height - top)
        )
        let height = tree.intrinsicContentSize.height
        rows.frame = NSRect(x: 0, y: 0, width: scroller.frame.width, height: height + rules.paddingY)
        tree.frame = NSRect(x: 0, y: 0, width: rows.frame.width, height: height)

        let room = max(0, end - start)
        empty.frame = NSRect(
            x: start,
            y: top + rules.inset,
            width: room,
            height: empty.height(forWidth: room)
        )
    }

    // MARK: Pointer and keys

    /// A press on empty panel gives the keyboard to the tree. It must not reach the window's
    /// content, which would drag the window.
    override func mouseDown(with event: NSEvent) {
        if !scroller.isHidden { window?.makeFirstResponder(tree) }
    }

    /// A right click or a control-click, which the window hands here from the tree too.
    override func rightMouseDown(with event: NSEvent) {
        let id = bookmark(at: convert(event.locationInWindow, from: nil))
        // The row the menu is about shows as selected while the menu is open.
        if let id { tree.selectedID = AnyHashable(id) }
        onContextMenu(id, event)
    }

    /// The tree passes on the keys it has no use for. Delete and Forward Delete remove the
    /// selected bookmark; the roots stay.
    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 51 || event.keyCode == 117, let selected, selected != store.value.other else {
            super.keyDown(with: event)
            return
        }
        onDelete(selected)
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Bookmarks" }
    override func isAccessibilityEnabled() -> Bool { true }

    /// The heading's button, then the tree or the hint that stands in for it.
    override func accessibilityChildren() -> [Any]? { [addFolder, scroller.isHidden ? empty : tree] }

    /// What the scroll view moves: the tree at the top, with the panel's padding under it.
    private final class Rows: NSView {
        override var isFlipped: Bool { true }
    }
}

extension BookmarksPanel: ContextMenuHost {}
