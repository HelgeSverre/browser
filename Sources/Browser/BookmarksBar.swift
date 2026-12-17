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

/// Where the bar's items go, as pure functions of their widths.
enum BookmarksBarLayout {
    static let inset = Space.x10
    static let gap = Space.x2
    /// The widest an item may be; a longer title is cut off.
    static let maximumItemWidth: CGFloat = 200
    /// Room under the items of a bar that sits above the page.
    static let topBarPadding = Space.x4

    /// How many of the leading items are shown. All of them when they fit in `available`; otherwise
    /// as many as fit beside the overflow button, which then holds the rest.
    static func visibleCount(widths: [CGFloat], available: CGFloat, overflowWidth: CGFloat) -> Int {
        let total = widths.reduce(0, +) + gap * CGFloat(max(0, widths.count - 1))
        if total <= available { return widths.count }
        let room = available - overflowWidth
        var used: CGFloat = 0
        for (index, width) in widths.enumerated() {
            // Every shown item is followed by a gap, the last one before the overflow button.
            used += width + gap
            if used > room { return index }
        }
        return widths.count
    }

    /// The top of the items in a bar of `height`. A bar above the page keeps its padding under the
    /// items; a bar under the page centres them below its rule.
    static func itemY(edge: BookmarksBar.Edge, height: CGFloat) -> CGFloat {
        switch edge {
        case .top: ((height - topBarPadding - Height.barItem) / 2).rounded()
        case .bottom:
            SeparatorStyle.thickness + ((height - SeparatorStyle.thickness - Height.barItem) / 2).rounded()
        }
    }
}

/// One item of the bar: a kit item button, described to assistive technology as a link with its
/// address or as a folder that opens a menu.
@MainActor
final class BookmarkBarItem: NSView {
    enum Kind: Equatable {
        case link(URL)
        case folder
    }

    let kind: Kind
    let button: ItemButton
    var onPress: () -> Void = {}
    /// Opens a link's menu for assistive technology, which has no pointer to click with. A folder
    /// shows its list instead, as a press on it does.
    var onShowMenu: (() -> Void)?

    /// Whether the folder's list is showing. The button then keeps its hovered look.
    var isOpen: Bool {
        get { button.isOpen }
        set { button.isOpen = newValue }
    }

    init(title: String, leading: Leading, kind: Kind) {
        self.kind = kind
        button = ItemButton(title, leading: leading)
        super.init(frame: .zero)
        button.onPress = { [weak self] in self?.onPress() }
        if case .link(let url) = kind { button.help = "\(title)\n\(url.absoluteString)" }
        addSubview(button)
    }

    convenience init(_ bookmark: Bookmark, image: NSImage? = nil) {
        self.init(
            title: BookmarkLook.title(of: bookmark),
            leading: BookmarkLook.leading(of: bookmark, image: image),
            kind: bookmark.url.map(Kind.link) ?? .folder
        )
    }

    required init?(coder: NSCoder) { nil }

    var title: String { button.title }

    var fittingWidth: CGFloat {
        min(button.intrinsicContentSize.width, BookmarksBarLayout.maximumItemWidth)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        button.frame = bounds
    }

    // The item speaks for its button, so the button is not listed a second time.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { kind == .folder ? .menuButton : .button }
    override func accessibilityLabel() -> String? { title }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [] }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { self }
    override func isAccessibilityExpanded() -> Bool { isOpen }

    override func accessibilityValue() -> Any? {
        if case .link(let url) = kind { url.absoluteString } else { nil }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard kind == .folder else {
            onShowMenu?()
            return onShowMenu != nil
        }
        if !isOpen { onPress() }
        return isOpen
    }
}

/// The action of the empty bar: underlined text that is pressed like a button.
@MainActor
final class BookmarkTextLink: NSView {
    let title: String
    var onPress: () -> Void = {}
    private let label = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }
    private var isPressed = false {
        didSet { if isPressed != oldValue { needsDisplay = true } }
    }

    init(_ title: String) {
        self.title = title
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(label)
    }

    required init?(coder: NSCoder) { nil }

    private var text: NSAttributedString {
        NSAttributedString(
            string: title,
            attributes: [
                .font: TextStyle.label.font,
                .foregroundColor: interfaceTheme.palette.text.nsColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ]
        )
    }

    var fittingWidth: CGFloat { ceil(text.size().width) + 2 * ItemButtonStyle.padding }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func updateLayer() {
        label.attributedStringValue = text
        layer?.cornerRadius = ItemButtonStyle.radius
        layer?.backgroundColor = (isHovered || isPressed ? interfaceTheme.palette.hover : .clear).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let size = text.size()
        // A text field's cell insets its text by two points.
        label.frame = NSRect(
            x: ItemButtonStyle.padding - 2,
            y: ((bounds.height - ceil(size.height)) / 2).rounded(),
            width: ceil(size.width) + 4,
            height: ceil(size.height)
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { isPressed = true }

    override func mouseDragged(with event: NSEvent) {
        isPressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        onPress()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { title }
    override func isAccessibilityEnabled() -> Bool { true }
    // The link speaks for its text, whose cell would otherwise be met below it.
    override func accessibilityChildren() -> [Any]? { [] }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }
}

/// What the bar shows while it has no bookmarks: how to add one, and the import action.
@MainActor
final class BookmarksEmptyHint: NSView {
    static let text = "No bookmarks yet. Press ⌘D to save this page, or drag a tab here."

    let message = Label(BookmarksEmptyHint.text, style: .label, tone: .secondary)
    let action = BookmarkTextLink("Import bookmarks")

    init() {
        super.init(frame: .zero)
        message.setAccessibilityElement(false)
        addSubview(message)
        addSubview(action)
        setAccessibilityIdentifier("bookmarks-empty")
        action.setAccessibilityIdentifier("bookmarks-import")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var fittingWidth: CGFloat {
        2 * ItemButtonStyle.padding + message.textWidth + action.fittingWidth
    }

    override func layout() {
        super.layout()
        let size = message.fittingSize
        // The label's cell insets its text by two points.
        message.frame = NSRect(
            x: ItemButtonStyle.padding - 2,
            y: ((bounds.height - size.height) / 2).rounded(),
            width: size.width,
            height: size.height
        )
        action.frame = NSRect(
            x: 2 * ItemButtonStyle.padding + message.textWidth,
            y: 0,
            width: action.fittingWidth,
            height: bounds.height
        )
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { Self.text }
    override func isAccessibilityEnabled() -> Bool { true }
    override func accessibilityChildren() -> [Any]? { [action] }
}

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

    /// Open a link. The flag asks for a new tab.
    var onOpen: (URL, _ inNewTab: Bool) -> Void = { _, _ in }
    var onImport: () -> Void = {}
    /// A right click on an item, or on empty bar when there is no id.
    var onContextMenu: (BookmarkID?, NSEvent) -> Void = { _, _ in }
    /// The menu of a link asked for without a pointer, to open at a point of the bar.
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
            edge: edge == .top ? .below : .above,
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

/// The lists that open from the bar: a folder's content, or the items that did not fit. A folder
/// inside a list opens beside its row, in a list of its own.
///
/// Automation finds them as it finds the kit's menus. A list opened from the bar button or the row
/// named `X` is the panel `X.menu` holding the list `X.menu.list`, so every open list has names of
/// its own. A bookmark's row is named by its place, as in the panel's tree, and the list's own rows
/// are `X.open-all` and, for an empty folder, `X.empty`.
@MainActor
final class BookmarkFolderMenu {
    /// What the first list holds.
    enum Source: Equatable {
        case folder(BookmarkID)
        /// The bar's items that did not fit.
        case items([BookmarkID])
    }

    /// One open list. It answers the right click on its rows.
    @MainActor
    final class Level {
        /// The folder listed; nil for the bar's overflow.
        let folder: BookmarkID?
        let list: ListPanel
        let panel: PopoverPanel
        fileprivate var menuForRow: (BookmarkID) -> NSMenu? = { _ in nil }

        fileprivate init(folder: BookmarkID?, list: ListPanel) {
            self.folder = folder
            self.list = list
            panel = PopoverPanel(content: list, mode: .passive)
            list.onContextMenu = { [weak self] id, event in
                guard let self, let id = id?.base as? BookmarkID, let menu = menuForRow(id) else { return }
                KitMenu.popUpContextMenu(menu, named: .bookmark, with: event, for: self.list)
            }
        }

        /// The bookmark of the row under a point in the list's coordinates.
        func bookmark(at point: NSPoint) -> BookmarkID? {
            list.rows.lazy.compactMap { $0.id.base as? BookmarkID }.first {
                self.list.frame(ofRow: $0)?.contains(point) == true
            }
        }
    }

    static let width: CGFloat = 248
    static let openAllRow = "open-all"
    private static let emptyRow = "empty"
    /// Space between the bar and a list under it, and between a list and the one opened from it.
    static let gap = Space.x2
    /// A list over a bar at the bottom keeps the kit's larger distance.
    static let gapAbove = Space.x6

    var onOpen: (URL, _ inNewTab: Bool) -> Void = { _, _ in }
    /// Called after the first list opens, changes or closes.
    var onChange: () -> Void = {}
    var menuForRow: (BookmarkID) -> NSMenu? = { _ in nil }
    /// Called with the folder whose "Open all in a tab group" row was chosen.
    var onOpenAll: (BookmarkID) -> Void = { _ in }

    private let store: Store<BookmarkTree>
    private(set) var source: Source?
    private(set) var levels: [Level] = []
    private var alignsToBottom = false

    private let icons: PageIcons

    init(bookmarks store: Store<BookmarkTree>, icons: PageIcons = PageIcons()) {
        self.store = store
        self.icons = icons
    }

    var isOpen: Bool { !levels.isEmpty }

    /// Opens the first list beside `rect` of `anchor`, replacing any open one.
    func open(
        _ source: Source,
        relativeTo anchor: NSView,
        rect: NSRect? = nil,
        edge: PopoverEdge,
        alignment: PopoverAlignment = .start
    ) {
        close()
        let tree = store.value
        let name = anchor.automationIdentifier ?? "bookmarks"
        let level: Level
        switch source {
        case .folder(let id):
            guard let folder = tree.node(id), folder.isFolder else { return }
            level = makeLevel(folder: folder, tree: tree, name: name)
        case .items(let ids):
            let rows = rows(for: ids.compactMap(tree.node), in: tree)
            let list = ListPanel(rows, label: "More bookmarks", highlight: .hover, semantics: .menu)
            level = makeLevel(folder: nil, list: list, name: name)
        }
        self.source = source
        alignsToBottom = edge == .above
        levels = [level]
        level.panel.show(
            relativeTo: anchor,
            rect: rect,
            edge: edge,
            alignment: alignment,
            gap: edge == .above ? Self.gapAbove : Self.gap + SeparatorStyle.thickness,
            width: Self.width
        )
        guard level.panel.isShown else {
            levels = []
            self.source = nil
            return
        }
        onChange()
    }

    func close() { closeLevels(from: 0) }

    // MARK: Lists

    private func rows(for bookmarks: [Bookmark], in tree: BookmarkTree) -> [ListItem] {
        bookmarks.map { bookmark in
            .row(
                ListRow(
                    id: bookmark.id,
                    title: BookmarkLook.title(of: bookmark),
                    leading: BookmarkLook.leading(of: bookmark, image: bookmark.url.flatMap { icons[$0] }),
                    showsDisclosure: bookmark.isFolder,
                    identifier: BookmarkLook.place(of: bookmark.id, in: tree)
                )
            )
        }
    }

    /// The list of a folder, opened from the button or row named `name`.
    private func makeLevel(folder: Bookmark, tree: BookmarkTree, name: String) -> Level {
        let children = tree.children(of: folder.id)
        var rows = rows(for: children, in: tree)
        if rows.isEmpty {
            rows.append(
                .row(
                    ListRow(
                        id: Self.emptyRow,
                        title: "Empty",
                        isEnabled: false,
                        identifier: "\(name).\(Self.emptyRow)"
                    )
                )
            )
        }
        rows.append(.separator)
        // The group takes the folder's own links, so a folder without one has nothing to open.
        rows.append(
            .row(
                ListRow(
                    id: Self.openAllRow,
                    title: "Open all in a tab group",
                    isEnabled: children.contains { $0.url != nil },
                    identifier: "\(name).\(Self.openAllRow)"
                )
            )
        )
        let list = ListPanel(
            rows,
            label: BookmarkLook.title(of: folder),
            highlight: .hover,
            semantics: .menu
        )
        return makeLevel(folder: folder.id, list: list, name: name)
    }

    private func makeLevel(folder: BookmarkID?, list: ListPanel, name: String) -> Level {
        let level = Level(folder: folder, list: list)
        level.panel.automationIdentifier = "\(name).menu"
        list.automationIdentifier = "\(name).menu.list"
        level.menuForRow = { [weak self] id in self?.menuForRow(id) }
        list.onHighlight = { [weak self, weak level] id in
            guard let self, let level, let id = id?.base as? BookmarkID else { return }
            // The pointer on a folder opens it; on a link it closes the folder that was open.
            if store.value.node(id)?.isFolder == true {
                openFolder(id, from: level)
            } else if let index = levels.firstIndex(where: { $0 === level }) {
                closeLevels(from: index + 1)
            }
        }
        list.onActivate = { [weak self, weak level] id in
            guard let self, let level else { return }
            if id.base as? String == Self.openAllRow, let folder = level.folder {
                close()
                onOpenAll(folder)
                return
            }
            guard let id = id.base as? BookmarkID, let bookmark = store.value.node(id) else { return }
            if let url = bookmark.url {
                let inNewTab = BookmarkLook.opensNewTab(NSApp.currentEvent)
                close()
                onOpen(url, inNewTab)
            } else {
                openFolder(id, from: level)
            }
        }
        level.panel.onDismiss = { [weak self, weak level] in
            guard let self, let index = levels.firstIndex(where: { $0 === level }) else { return }
            closeLevels(from: index)
        }
        return level
    }

    /// Show a folder's list beside its row, closing any other list opened from the same one.
    private func openFolder(_ id: BookmarkID, from parent: Level) {
        guard let index = levels.firstIndex(where: { $0 === parent }) else { return }
        if levels.indices.contains(index + 1), levels[index + 1].folder == id { return }
        closeLevels(from: index + 1)
        let tree = store.value
        guard let folder = tree.node(id), folder.isFolder, let row = parent.list.frame(ofRow: id) else {
            return
        }
        // The list is named after the row it opens from, which is named by the folder's place.
        let name = BookmarkLook.place(of: id, in: tree) ?? "bookmarks"
        let level = makeLevel(folder: folder, tree: tree, name: name)
        levels.append(level)
        // The new list starts at the edge of the parent's surface, level with the row.
        let inset = ListPanelStyle.inset
        let rect = NSRect(
            x: 0,
            y: row.minY - inset,
            width: parent.list.bounds.width,
            height: row.height + 2 * inset
        )
        level.panel.show(
            relativeTo: parent.list,
            rect: rect,
            edge: .trailing,
            alignment: alignsToBottom ? .end : .start,
            gap: Self.gap,
            width: Self.width
        )
        if !level.panel.isShown { levels.removeLast() }
    }

    private func closeLevels(from index: Int) {
        guard index < levels.count else { return }
        let closing = levels[index...]
        levels.removeSubrange(index...)
        for level in closing.reversed() {
            level.panel.onDismiss = nil
            level.panel.dismiss()
        }
        if index == 0 {
            source = nil
            onChange()
        }
    }
}
