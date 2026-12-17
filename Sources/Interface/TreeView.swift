import AppKit

/// One entry of a `TreeView`: a leaf, or a folder with entries of its own.
public struct TreeNode {
    public var id: AnyHashable
    /// A stable name by which automation finds the row in the accessibility tree.
    public var identifier: String?
    public var title: String
    /// The mark before the title: a folder icon, a letter tile or an image.
    public var leading: Leading
    /// The entries inside a folder. A leaf has nil; an empty folder has an empty array.
    public var children: [TreeNode]?

    public init(
        id: AnyHashable,
        title: String,
        leading: Leading = .none,
        children: [TreeNode]? = nil,
        identifier: String? = nil
    ) {
        self.id = id
        self.identifier = identifier
        self.title = title
        self.leading = leading
        self.children = children
    }

    public var isFolder: Bool { children != nil }

    /// A folder with the kit's folder icon.
    public static func folder(
        id: AnyHashable,
        title: String,
        children: [TreeNode],
        identifier: String? = nil
    ) -> TreeNode {
        TreeNode(id: id, title: title, leading: .icon(.folder), children: children, identifier: identifier)
    }
}

public struct TreeRowState: Hashable, Sendable {
    public var isSelected: Bool
    public var isHovered: Bool

    public init(isSelected: Bool = false, isHovered: Bool = false) {
        self.isSelected = isSelected
        self.isHovered = isHovered
    }
}

public struct TreeRowAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
}

public enum TreeViewStyle {
    public static let rowHeight = Height.row
    /// Space between rows.
    public static let spacing = Space.x2
    public static let radius = Radius.item
    public static let padding = Space.x8
    public static let gap = Space.x8
    /// How far each level is moved in.
    public static let indent = Space.x20
    public static let disclosure: CGFloat = 12
    public static let leading: CGFloat = 15
    public static let text = TextStyle.compact
    /// Alpha of the hover colour under the pointer on a row that is not selected.
    public static let hoverAlpha = 0.5
    /// Width of a tree that has not been given one.
    public static let width: CGFloat = 220

    /// Where a row's mark starts. A leaf is moved in by the room a folder's disclosure mark takes,
    /// so marks at the same level line up.
    public static func markX(depth: Int) -> CGFloat {
        padding + CGFloat(depth) * indent + disclosure + gap
    }

    public static func resolve(_ state: TreeRowState, _ theme: Theme) -> TreeRowAppearance {
        let palette = theme.palette
        if state.isSelected { return TreeRowAppearance(fill: palette.hover, ink: palette.text) }
        if state.isHovered {
            return TreeRowAppearance(fill: palette.hover.withAlpha(hoverAlpha), ink: palette.text)
        }
        return TreeRowAppearance(fill: .clear, ink: palette.text2)
    }
}

/// Rows moved in by level, with folders that open and close and one selected row.
public final class TreeView: InteractiveView {
    /// A node with the level it is shown at.
    public struct Row {
        public let node: TreeNode
        public let depth: Int
    }

    public var nodes: [TreeNode] {
        didSet { rebuild() }
    }

    /// The folders that show their entries.
    public var expanded: Set<AnyHashable> {
        didSet { if expanded != oldValue { rebuild() } }
    }

    public var selectedID: AnyHashable? {
        didSet {
            for view in rowViews { view.isSelected = view.row.node.id == selectedID }
            needsDisplay = true
        }
    }

    /// The name of the tree, read by assistive technology.
    public var label: String

    /// Called when the user selects a row.
    public var onSelect: ((AnyHashable) -> Void)?
    /// Called after the user opens or closes a folder, with whether it is now open.
    public var onToggle: ((AnyHashable, Bool) -> Void)?
    /// Called when the user presses a leaf, or Return on the selected leaf.
    public var onActivate: ((AnyHashable) -> Void)?
    /// Called when assistive technology asks for a row's menu. Without it a row offers none.
    public var onShowMenu: ((AnyHashable) -> Void)?

    private var rowViews: [RowView] = []
    private var hoveredID: AnyHashable? {
        didSet { if hoveredID != oldValue { needsDisplay = true } }
    }

    public init(_ nodes: [TreeNode] = [], label: String, expanded: Set<AnyHashable> = []) {
        self.nodes = nodes
        self.label = label
        self.expanded = expanded
        super.init(frame: .zero)
        rebuild()
    }

    /// The rows a tree shows from top to bottom: every node whose ancestors are all open.
    public static func rows(of nodes: [TreeNode], expanded: Set<AnyHashable>, depth: Int = 0) -> [Row] {
        nodes.flatMap { node -> [Row] in
            let inner =
                expanded.contains(node.id)
                ? rows(of: node.children ?? [], expanded: expanded, depth: depth + 1) : []
            return [Row(node: node, depth: depth)] + inner
        }
    }

    public var rows: [Row] { Self.rows(of: nodes, expanded: expanded) }

    private func rebuild() {
        for view in rowViews { view.removeFromSuperview() }
        rowViews = rows.map { row in
            let view = RowView(row, isOpen: expanded.contains(row.node.id))
            view.onPress = { [weak self] in self?.press(row.node.id) }
            view.onShowMenu = { [weak self] in
                guard let onShowMenu = self?.onShowMenu else { return false }
                onShowMenu(row.node.id)
                return true
            }
            view.isSelected = row.node.id == selectedID
            addSubview(view)
            return view
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    public func state(of id: AnyHashable) -> TreeRowState {
        TreeRowState(isSelected: id == selectedID, isHovered: id == hoveredID)
    }

    public override var intrinsicContentSize: NSSize {
        let count = CGFloat(rowViews.count)
        let height = count * TreeViewStyle.rowHeight + max(0, count - 1) * TreeViewStyle.spacing
        return NSSize(width: TreeViewStyle.width, height: height)
    }

    public override func layout() {
        super.layout()
        var top = bounds.height
        for view in rowViews {
            top -= TreeViewStyle.rowHeight
            view.frame = NSRect(x: 0, y: top, width: bounds.width, height: TreeViewStyle.rowHeight)
            top -= TreeViewStyle.spacing
        }
    }

    public override func refresh() {
        let theme = interfaceTheme
        for view in rowViews {
            view.isSelected = view.row.node.id == selectedID
            view.apply(TreeViewStyle.resolve(state(of: view.row.node.id), theme))
        }
    }

    // MARK: Selection and folders

    /// Opens or closes a folder as the user would, telling the owner.
    public func toggle(_ id: AnyHashable) {
        guard rows.contains(where: { $0.node.id == id && $0.node.isFolder }) else { return }
        let opens = !expanded.contains(id)
        if opens { expanded.insert(id) } else { expanded.remove(id) }
        onToggle?(id, opens)
    }

    private func select(_ id: AnyHashable) {
        guard id != selectedID else { return }
        selectedID = id
        onSelect?(id)
    }

    /// A press selects the row, and then opens or closes a folder or activates a leaf.
    private func press(_ id: AnyHashable) {
        guard let row = rows.first(where: { $0.node.id == id }) else { return }
        select(id)
        if row.node.isFolder { toggle(id) } else { onActivate?(id) }
    }

    /// Moves the selection up or down the visible rows, stopping at the ends.
    public func moveSelection(by delta: Int) {
        let rows = rows
        guard !rows.isEmpty, delta != 0 else { return }
        guard let current = rows.firstIndex(where: { $0.node.id == selectedID }) else {
            select((delta > 0 ? rows[0] : rows[rows.count - 1]).node.id)
            return
        }
        select(rows[min(max(current + delta, 0), rows.count - 1)].node.id)
    }

    // MARK: Pointer and keys

    override var trackingOptions: NSTrackingArea.Options { [.mouseMoved] }

    private func row(at point: NSPoint) -> Row? { rowViews.first { $0.frame.contains(point) }?.row }

    public override func mouseMoved(with event: NSEvent) {
        hoveredID = row(at: convert(event.locationInWindow, from: nil))?.node.id
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hoveredID = nil
    }

    override func pressed(at point: NSPoint) {
        if let row = row(at: point) { press(row.node.id) }
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func keyDown(with event: NSEvent) {
        let selected = rows.first { $0.node.id == selectedID }?.node
        switch event.keyCode {
        case 125: moveSelection(by: 1)
        case 126: moveSelection(by: -1)
        case 124:
            if let selected, selected.isFolder, !expanded.contains(selected.id) { toggle(selected.id) }
        case 123:
            if let selected, selected.isFolder, expanded.contains(selected.id) { toggle(selected.id) }
        case 36, 76:
            guard let selected else { return }
            if selected.isFolder { toggle(selected.id) } else { onActivate?(selected.id) }
        default: super.keyDown(with: event)
        }
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .outline }
    public override func accessibilityLabel() -> String? { label }
    /// The visible rows from top to bottom.
    public override func accessibilityChildren() -> [Any]? { rowViews }
    public override func accessibilitySelectedChildren() -> [Any]? { rowViews.filter(\.isSelected) }

    // MARK: Rows

    private final class RowView: NSView {
        let row: Row
        let isOpen: Bool
        var isSelected = false
        var onPress: (() -> Void)?
        /// Asks for the row's menu, and answers whether there is one.
        var onShowMenu: (() -> Bool)?

        private let disclosure: IconView
        private let slot = LeadingSlot(side: TreeViewStyle.leading, tile: .compact)
        private let title = Label(style: TreeViewStyle.text)

        init(_ row: Row, isOpen: Bool) {
            self.row = row
            self.isOpen = isOpen
            disclosure = IconView(isOpen ? .chevronDown : .chevronRight, side: TreeViewStyle.disclosure)
            super.init(frame: .zero)
            wantsLayer = true
            setAccessibilityIdentifier(row.node.identifier)
            title.text = row.node.title
            title.takesPointer = false
            title.setAccessibilityElement(false)
            slot.leading = row.node.leading
            slot.isHidden = !slot.isOccupied
            disclosure.isHidden = !row.node.isFolder
            for view in [disclosure, slot, title] { addSubview(view) }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            let style = TreeViewStyle.self
            let markX = style.markX(depth: row.depth)
            func centered(_ x: CGFloat, _ side: CGFloat) -> NSRect {
                NSRect(x: x, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
            }
            disclosure.frame = centered(markX - style.gap - style.disclosure, style.disclosure)
            slot.frame = centered(markX, style.leading)
            let textX = slot.isOccupied ? markX + style.leading + style.gap : markX
            title.place(
                textX: textX,
                width: bounds.width - style.padding - textX,
                parentHeight: bounds.height
            )
        }

        func apply(_ appearance: TreeRowAppearance) {
            layer?.backgroundColor = appearance.fill.cgColor
            layer?.cornerRadius = TreeViewStyle.radius
            title.ink = appearance.ink
            slot.ink = appearance.ink
            disclosure.ink = appearance.ink
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .row }
        override func accessibilitySubrole() -> NSAccessibility.Subrole? { .outlineRow }
        override func accessibilityLabel() -> String? { row.node.title }
        override func isAccessibilityEnabled() -> Bool { true }
        override func accessibilityDisclosureLevel() -> Int { row.depth }
        override func isAccessibilityDisclosed() -> Bool { isOpen }
        override func isAccessibilitySelected() -> Bool { isSelected }

        override func accessibilityPerformPress() -> Bool {
            onPress?()
            return true
        }

        override func accessibilityPerformShowMenu() -> Bool { onShowMenu?() ?? false }
    }
}
