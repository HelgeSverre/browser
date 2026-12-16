import AppKit

/// One command of a menu.
public struct MenuItem {
    public var id: AnyHashable
    /// A stable name by which automation finds the item in the accessibility tree.
    public var identifier: String?
    public var title: String
    public var leading: Leading
    /// Quieter text at the end of the item, such as a value.
    public var trailing: String?
    /// The keys that run the command, such as "⌘T", shown at the end of the item.
    public var shortcut: String?
    public var isChecked: Bool
    public var isEnabled: Bool
    /// How many steps the title is set in, as for a level of a tree.
    public var indentation: Int
    /// The menu the item opens. An item with one is never chosen: choosing it opens the menu.
    public var submenu: [MenuElement]?
    /// What choosing the item does, after the menu has closed.
    public var action: (@MainActor () -> Void)?

    public init(
        id: AnyHashable,
        title: String,
        leading: Leading = .none,
        trailing: String? = nil,
        shortcut: String? = nil,
        isChecked: Bool = false,
        isEnabled: Bool = true,
        indentation: Int = 0,
        submenu: [MenuElement]? = nil,
        identifier: String? = nil,
        action: (@MainActor () -> Void)? = nil
    ) {
        self.id = id
        self.identifier = identifier
        self.title = title
        self.leading = leading
        self.trailing = trailing
        self.shortcut = shortcut
        self.isChecked = isChecked
        self.isEnabled = isEnabled
        self.indentation = indentation
        self.submenu = submenu
        self.action = action
    }
}

public enum MenuElement {
    /// A control at the top of the menu, sized by its owner. It stays above the scrolling commands.
    case header(NSView)
    case item(MenuItem)
    case separator
}

public struct MenuItemState: Hashable, Sendable {
    public var isHighlighted: Bool
    public var isEnabled: Bool
    public var isChecked: Bool
    public var opensSubmenu: Bool

    public init(
        isHighlighted: Bool = false,
        isEnabled: Bool = true,
        isChecked: Bool = false,
        opensSubmenu: Bool = false
    ) {
        self.isHighlighted = isHighlighted
        self.isEnabled = isEnabled
        self.isChecked = isChecked
        self.opensSubmenu = opensSubmenu
    }
}

public struct MenuItemAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    /// Colour of the shortcut and the trailing text.
    public let secondary: RGBA
    /// Whether the check before the title is drawn. It takes the ink.
    public let showsCheck: Bool
    /// Whether the mark at the end, for an item that opens a menu, is drawn. It takes the ink.
    public let showsDisclosure: Bool
}

public enum MenuStyle {
    /// A menu is at least this wide, and a longer title is cut off beyond the widest.
    public static let minimumWidth: CGFloat = 180
    public static let maximumWidth: CGFloat = 360
    /// How long the pointer rests on an item before its menu opens, or leaves it before it closes.
    public static let submenuDelay: TimeInterval = 0.2
    /// Space between a menu and the one opened from it.
    public static let submenuGap = Space.x2
    /// Typing continues a title's start for this long after the last key; then it starts another.
    public static let typingPause: TimeInterval = 1

    /// An item is a row of a list with the accent highlight. A disabled item never shows one.
    public static func resolve(_ state: MenuItemState, _ theme: Theme) -> MenuItemAppearance {
        let row = ListPanelStyle.resolve(
            ListRowState(highlight: .accent, isHighlighted: state.isHighlighted, isEnabled: state.isEnabled),
            theme
        )
        return MenuItemAppearance(
            fill: row.fill,
            ink: row.ink,
            secondary: row.secondary,
            showsCheck: state.isChecked,
            showsDisclosure: state.opensSubmenu
        )
    }

    /// The list row that draws an item. `reservesCheck` says some item of the menu is checked, so
    /// every item keeps room for the check and reports whether it has it.
    public static func row(for item: MenuItem, reservesCheck: Bool, _ theme: Theme) -> ListRow {
        let appearance = resolve(
            MenuItemState(
                isEnabled: item.isEnabled,
                isChecked: item.isChecked,
                opensSubmenu: item.submenu != nil
            ),
            theme
        )
        return ListRow(
            id: item.id,
            title: item.title,
            leading: item.leading,
            trailing: item.trailing,
            shortcut: item.shortcut,
            check: reservesCheck ? (appearance.showsCheck ? .on : .off) : .none,
            showsDisclosure: appearance.showsDisclosure,
            isEnabled: item.isEnabled,
            indentation: item.indentation,
            identifier: item.identifier
        )
    }
}

/// What a key does in a menu.
public enum MenuKey: Hashable, Sendable {
    case up, down, left, right
    /// Return, Enter or Space.
    case choose
    case escape
    /// Typed text, which selects the item whose title starts with it.
    case text(String)

    /// The meaning of a key press, or nil for a key a menu has no use for.
    public init?(_ event: NSEvent) {
        switch event.keyCode {
        case 126: self = .up
        case 125: self = .down
        case 123: self = .left
        case 124: self = .right
        case 36, 76, 49: self = .choose
        case 53: self = .escape
        default:
            guard event.modifierFlags.isDisjoint(with: [.command, .control]),
                let text = event.characters, let first = text.unicodeScalars.first,
                // Control characters and the function keys' private code points are not text.
                first.value >= 0x20, first.value != 0x7F, !(0xF700...0xF8FF).contains(first.value)
            else { return nil }
            self = .text(text)
        }
    }
}

/// Finds the title that typed text starts. Keys typed close together spell the start of one title;
/// the same key typed again goes to the next title that starts with it.
public struct MenuTypeSelect: Sendable {
    public private(set) var typed = ""
    private var lastKey = -TimeInterval.infinity

    public init() {}

    /// The index of the title to select after `text` is typed at `time`, among `titles` in order.
    /// A nil title cannot be selected. `current` is the index selected now.
    public mutating func select(
        _ text: String,
        at time: TimeInterval,
        among titles: [String?],
        current: Int?
    ) -> Int? {
        if time - lastKey > MenuStyle.typingPause { typed = "" }
        lastKey = time
        let repeatsOneKey = typed.count == 1 && typed.caseInsensitiveCompare(text) == .orderedSame
        if !repeatsOneKey { typed += text }
        func matches(_ index: Int) -> Bool {
            titles[index]?.range(of: typed, options: [.anchored, .caseInsensitive, .diacriticInsensitive])
                != nil
        }
        let count = titles.count
        guard count > 0 else { return nil }
        // A longer start keeps the current title while it still fits; a repeated key moves on.
        let start = (current ?? -1) + (repeatsOneKey || current == nil ? 1 : 0)
        return (0..<count).lazy.map { (start + $0 + count) % count }.first(where: matches)
    }
}

/// One menu: its items as rows of a list on a `PanelSurface`, with the keys a menu answers to.
/// A `PopupMenu` shows one in a panel and opens the menus of its items beside it; a gallery board
/// shows one in place.
///
/// The view exposes the optional header and its list. The list is the menu, and each item a menu item
/// with its title as the label, its shortcut as the help and, in a menu with a checked item, the
/// check as the value.
public final class MenuView: KitView, ScrollingContent {
    public var elements: [MenuElement] {
        didSet { rebuild() }
    }

    /// The list that draws the items.
    public let list: ListPanel

    /// The name of the menu, read by assistive technology.
    public var label: String {
        get { list.label }
        set { list.label = newValue }
    }

    /// Called when an item without a menu of its own is chosen.
    public var onChoose: ((MenuItem) -> Void)?
    /// Called when an item's menu is asked for: by a press, by Return or Space, or by the Right arrow.
    public var onOpenSubmenu: ((MenuItem, _ byKeyboard: Bool) -> Void)?
    /// Called when the highlight moves.
    public var onHighlight: ((MenuItem?, _ byKeyboard: Bool) -> Void)?
    /// Called for the Left arrow, which leaves a menu opened from an item.
    public var onLeave: (() -> Void)?
    /// Called for Escape.
    public var onCancel: (() -> Void)?
    /// Called when the pointer comes over the menu.
    public var onPointerEntered: (() -> Void)?

    private var typeSelect = MenuTypeSelect()
    private var movesByKeyboard = false
    private var isQuiet = false
    private var tracking: NSTrackingArea?
    private var header: NSView?

    public init(_ elements: [MenuElement] = [], label: String) {
        self.elements = elements
        list = ListPanel(label: label, semantics: .menu)
        super.init(frame: .zero)
        addSubview(list)
        list.onHighlight = { [weak self] id in
            guard let self, !isQuiet else { return }
            onHighlight?(id.flatMap(item), movesByKeyboard)
        }
        list.onActivate = { [weak self] id in
            guard let self, let item = item(id) else { return }
            if item.submenu != nil {
                onOpenSubmenu?(item, movesByKeyboard)
            } else {
                onChoose?(item)
            }
        }
        rebuild()
    }

    public var items: [MenuItem] {
        elements.compactMap { if case .item(let item) = $0 { item } else { nil } }
    }

    public func item(_ id: AnyHashable) -> MenuItem? { items.first { $0.id == id } }

    public var highlightedItem: MenuItem? { list.highlightedID.flatMap(item) }

    public var highlightedID: AnyHashable? {
        get { list.highlightedID }
        set { list.highlightedID = newValue }
    }

    /// Moves the highlight without telling `onHighlight`, as the owner does to mark the item whose
    /// menu is open.
    public func highlight(quietly id: AnyHashable?) {
        isQuiet = true
        defer { isQuiet = false }
        list.highlightedID = id
    }

    public func state(of item: MenuItem) -> MenuItemState {
        MenuItemState(
            isHighlighted: item.id == list.highlightedID && item.isEnabled,
            isEnabled: item.isEnabled,
            isChecked: item.isChecked,
            opensSubmenu: item.submenu != nil
        )
    }

    /// The frame of an item in the view's coordinates, to open its menu beside it.
    public func frame(ofItem id: AnyHashable) -> NSRect? {
        layoutSubtreeIfNeeded()
        return list.frame(ofRow: id).map { convert($0, from: list) }
    }

    private func rebuild() {
        // Keep an existing control attached while it changes the commands during a drag.
        let control: NSView? = if case .header(let view) = elements.first { view } else { nil }
        if header?.subviews.first !== control {
            header?.removeFromSuperview()
            // AppKit keeps a menu item's custom view at the origin. Position its container instead.
            header = control.map { view in
                let container = NSView(frame: view.frame)
                container.addSubview(view)
                addSubview(container, positioned: .below, relativeTo: list)
                return container
            }
        }
        let theme = interfaceTheme
        let reservesCheck = items.contains(where: \.isChecked)
        list.items = elements.compactMap { element in
            switch element {
            case .header: nil
            case .item(let item): .row(MenuStyle.row(for: item, reservesCheck: reservesCheck, theme))
            case .separator: .separator
            }
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    // MARK: Layout and look

    public override var intrinsicContentSize: NSSize {
        let size = list.intrinsicContentSize
        return NSSize(
            width: max(
                header?.frame.width ?? 0,
                min(max(size.width, MenuStyle.minimumWidth), MenuStyle.maximumWidth)
            ),
            height: size.height + (header?.frame.height ?? 0)
        )
    }

    public override func layout() {
        super.layout()
        let height = max(0, bounds.height - (header?.frame.height ?? 0))
        header?.setFrameOrigin(NSPoint(x: 0, y: height))
        list.frame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
    }

    public override func refresh() {
        // Rows scrolled past the edge are cut off at the surface's rounded corners.
        layer?.masksToBounds = true
        layer?.cornerRadius = (superview as? PanelSurface)?.kind.radius ?? 0
    }

    // MARK: Keys and pointer

    private func byKeyboard(_ change: () -> Void) {
        movesByKeyboard = true
        defer { movesByKeyboard = false }
        change()
    }

    /// Moves the highlight as the Up and Down arrows do: over enabled items, round the ends.
    public func moveHighlight(by delta: Int) {
        byKeyboard { list.moveHighlight(by: delta) }
    }

    /// Does what a key does in this menu. It returns false for a key a menu has no use for.
    @discardableResult public func handleKey(_ event: NSEvent) -> Bool {
        guard let key = MenuKey(event) else { return false }
        switch key {
        case .up: moveHighlight(by: -1)
        case .down: moveHighlight(by: 1)
        case .right:
            if let item = highlightedItem, item.submenu != nil { onOpenSubmenu?(item, true) }
        case .left: onLeave?()
        case .choose: byKeyboard { list.activateHighlighted() }
        case .escape: onCancel?()
        case .text(let text):
            let items = items
            let found = typeSelect.select(
                text,
                at: event.timestamp,
                among: items.map { $0.isEnabled ? $0.title : nil },
                current: items.firstIndex { $0.id == list.highlightedID }
            )
            if let found { byKeyboard { list.highlightedID = items[found].id } }
        }
        return true
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func keyDown(with event: NSEvent) {
        if !handleKey(event) { super.keyDown(with: event) }
    }

    public override func updateTrackingAreas() {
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

    public override func mouseEntered(with event: NSEvent) { onPointerEntered?() }

    // MARK: Accessibility

    // The list is the menu. The surface around the view reads the label from here.
    public override func accessibilityLabel() -> String? { label }
    public override func setAccessibilityIdentifier(_ identifier: String?) {
        list.setAccessibilityIdentifier(identifier)
    }
    public override func accessibilityIdentifier() -> String { list.accessibilityIdentifier() }
}
