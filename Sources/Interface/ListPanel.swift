import AppKit

/// One row of a `ListPanel`.
public struct ListRow {
    /// The slot before the row's mark that shows which row is the chosen one.
    public enum Check: Sendable, CaseIterable {
        /// The row has no slot. The list keeps one for every row when any row has one.
        case none
        case off, on
    }

    public var id: AnyHashable
    /// A stable name by which automation finds the row in the accessibility tree.
    public var identifier: String?
    public var title: String
    public var leading: Leading
    /// Quieter text after the title, cut off when the row is too narrow.
    public var detail: String?
    /// Text at the end of the row, such as a shortcut or a kind.
    public var trailing: String?
    public var check: Check
    /// Shows a mark at the end for a row that opens another list.
    public var showsDisclosure: Bool
    public var isEnabled: Bool

    public init(
        id: AnyHashable,
        title: String,
        leading: Leading = .none,
        detail: String? = nil,
        trailing: String? = nil,
        check: Check = .none,
        showsDisclosure: Bool = false,
        isEnabled: Bool = true,
        identifier: String? = nil
    ) {
        self.id = id
        self.identifier = identifier
        self.title = title
        self.leading = leading
        self.detail = detail
        self.trailing = trailing
        self.check = check
        self.showsDisclosure = showsDisclosure
        self.isEnabled = isEnabled
    }
}

public enum ListItem {
    case row(ListRow)
    case separator
}

public struct ListRowState: Hashable, Sendable {
    public var highlight: ListPanel.Highlight
    public var isHighlighted: Bool
    public var isEnabled: Bool

    public init(highlight: ListPanel.Highlight, isHighlighted: Bool = false, isEnabled: Bool = true) {
        self.highlight = highlight
        self.isHighlighted = isHighlighted
        self.isEnabled = isEnabled
    }
}

public struct ListRowAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    /// Colour of the detail and trailing text.
    public let secondary: RGBA
}

public enum ListPanelStyle {
    /// Space between the edge of the list and its rows.
    public static let inset = Space.x6
    public static let padding = Space.x10
    public static let radius = Radius.item
    public static let check: CGFloat = 14
    public static let leading: CGFloat = 15
    public static let disclosure: CGFloat = 12
    public static let text = TextStyle.body
    public static let detailText = TextStyle.label
    /// A separator is one point high with this much room above and below it.
    public static let separatorMargin = Space.x4

    public static func resolve(_ state: ListRowState, _ theme: Theme) -> ListRowAppearance {
        let palette = theme.palette
        guard state.isEnabled else {
            return ListRowAppearance(fill: .clear, ink: palette.disabled, secondary: palette.disabled)
        }
        guard state.isHighlighted else {
            return ListRowAppearance(fill: .clear, ink: palette.text, secondary: palette.textMenu)
        }
        switch state.highlight {
        case .accent:
            return ListRowAppearance(fill: palette.accent, ink: palette.onAccent, secondary: palette.onAccent)
        case .hover:
            return ListRowAppearance(fill: palette.hover, ink: palette.text, secondary: palette.textMenu)
        }
    }
}

/// The rows of a menu, a dropdown, a list of suggestions or a folder's content. It is the content
/// of a `PanelSurface`. The pointer highlights and activates rows; the owner moves the highlight
/// for the keyboard, or the list does when `handlesKeys` is set and it has keyboard focus.
public final class ListPanel: InteractiveView {
    /// How the highlighted row is drawn.
    public enum Highlight: Sendable, CaseIterable {
        /// Filled with the accent, as in menus, dropdowns and suggestions.
        case accent
        /// Filled with the hover colour, as in a folder's list.
        case hover
    }

    public enum Density: Sendable, CaseIterable {
        case regular
        /// Taller rows whose title is followed by a detail, as in address suggestions.
        case suggestion

        public var rowHeight: CGFloat { self == .regular ? Height.row : Height.suggestion }
        public var gap: CGFloat { self == .regular ? Space.x8 : Space.x10 }
        public var trailingText: TextStyle { self == .regular ? .label : .caption }
    }

    public var items: [ListItem] {
        didSet { rebuild() }
    }

    /// What the list is to assistive technology.
    public enum Semantics: Sendable, CaseIterable {
        /// A list of rows, as for options and suggestions.
        case list
        /// A menu of items, as for commands.
        case menu
    }

    public let highlight: Highlight
    public let density: Density
    public let semantics: Semantics

    /// The name of the list, read by assistive technology.
    public var label: String

    public var highlightedID: AnyHashable? {
        didSet {
            guard highlightedID != oldValue else { return }
            for view in rowViews { view.isHighlighted = view.row.id == highlightedID }
            needsDisplay = true
            onHighlight?(highlightedID)
        }
    }

    /// Called when a row is pressed, or activated from the keyboard.
    public var onActivate: ((AnyHashable) -> Void)?
    public var onHighlight: ((AnyHashable?) -> Void)?

    /// When set, the list takes keyboard focus and handles the arrows and Return itself.
    public var handlesKeys = false

    private var rowViews: [RowView] = []
    private var separators: [(index: Int, view: Separator)] = []

    public init(
        _ items: [ListItem] = [],
        label: String,
        highlight: Highlight = .accent,
        density: Density = .regular,
        semantics: Semantics = .list
    ) {
        self.items = items
        self.label = label
        self.highlight = highlight
        self.density = density
        self.semantics = semantics
        super.init(frame: .zero)
        rebuild()
    }

    public var rows: [ListRow] {
        items.compactMap { if case .row(let row) = $0 { row } else { nil } }
    }

    private var reservesCheck: Bool { rows.contains { $0.check != .none } }
    private var reservesLeading: Bool { rows.contains { $0.leading != .none } }

    private func rebuild() {
        for view in rowViews { view.removeFromSuperview() }
        for separator in separators { separator.view.removeFromSuperview() }
        rowViews = []
        separators = []
        let layout = RowLayout(density: density, check: reservesCheck, leading: reservesLeading)
        for (index, item) in items.enumerated() {
            switch item {
            case .row(let row):
                let view = RowView(row, layout: layout, isMenuItem: semantics == .menu)
                view.onPress = { [weak self] in self?.activate(row.id) }
                addSubview(view)
                rowViews.append(view)
            case .separator:
                let view = Separator()
                addSubview(view)
                separators.append((index, view))
            }
        }
        if let highlightedID, !rows.contains(where: { $0.id == highlightedID }) { self.highlightedID = nil }
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    public func state(of row: ListRow) -> ListRowState {
        ListRowState(
            highlight: highlight,
            isHighlighted: row.id == highlightedID,
            isEnabled: row.isEnabled
        )
    }

    // MARK: Layout

    private static let separatorHeight = SeparatorStyle.thickness + 2 * ListPanelStyle.separatorMargin

    public override var intrinsicContentSize: NSSize {
        let inset = ListPanelStyle.inset
        let width = rowViews.map(\.naturalWidth).max() ?? 0
        let height = items.reduce(CGFloat(0)) { total, item in
            if case .row = item { total + density.rowHeight } else { total + Self.separatorHeight }
        }
        return NSSize(width: width + 2 * inset, height: height + 2 * inset)
    }

    public override func layout() {
        super.layout()
        let inset = ListPanelStyle.inset
        var top = bounds.height - inset
        var rowIndex = 0
        var separatorIndex = 0
        for item in items {
            switch item {
            case .row:
                top -= density.rowHeight
                rowViews[rowIndex].frame = NSRect(
                    x: inset,
                    y: top,
                    width: max(0, bounds.width - 2 * inset),
                    height: density.rowHeight
                )
                rowIndex += 1
            case .separator:
                top -= Self.separatorHeight
                separators[separatorIndex].view.frame = NSRect(
                    x: inset + ListPanelStyle.padding,
                    y: top + ListPanelStyle.separatorMargin,
                    width: max(0, bounds.width - 2 * (inset + ListPanelStyle.padding)),
                    height: SeparatorStyle.thickness
                )
                separatorIndex += 1
            }
        }
    }

    /// The frame of a row in the list's coordinates, to open another panel beside it.
    public func frame(ofRow id: AnyHashable) -> NSRect? {
        layoutSubtreeIfNeeded()
        return rowViews.first { $0.row.id == id }?.frame
    }

    public override func refresh() {
        let theme = interfaceTheme
        for view in rowViews {
            view.isHighlighted = view.row.id == highlightedID
            view.apply(ListPanelStyle.resolve(state(of: view.row), theme))
        }
    }

    // MARK: Highlight and activation

    /// Moves the highlight to the next enabled row in a direction, wrapping at the ends.
    /// With no highlight, a move down starts at the first row and a move up at the last.
    public func moveHighlight(by delta: Int) {
        let enabled = rows.filter(\.isEnabled)
        guard !enabled.isEmpty, delta != 0 else { return }
        guard let current = enabled.firstIndex(where: { $0.id == highlightedID }) else {
            highlightedID = (delta > 0 ? enabled.first : enabled.last)?.id
            return
        }
        let count = enabled.count
        highlightedID = enabled[((current + delta) % count + count) % count].id
    }

    /// Activates the highlighted row. It returns false when no enabled row is highlighted.
    @discardableResult public func activateHighlighted() -> Bool {
        guard let highlightedID else { return false }
        return activate(highlightedID)
    }

    @discardableResult private func activate(_ id: AnyHashable) -> Bool {
        guard rows.contains(where: { $0.id == id && $0.isEnabled }) else { return false }
        highlightedID = id
        onActivate?(id)
        return true
    }

    // MARK: Pointer and keys

    override var trackingOptions: NSTrackingArea.Options { [.mouseMoved] }

    private func row(at point: NSPoint) -> ListRow? {
        rowViews.first { $0.frame.contains(point) && $0.row.isEnabled }?.row
    }

    public override func mouseMoved(with event: NSEvent) {
        if let row = row(at: convert(event.locationInWindow, from: nil)) {
            highlightedID = row.id
        } else if highlight == .hover {
            highlightedID = nil
        }
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        // A hover highlight follows the pointer; an accent highlight also marks the keyboard's place.
        if highlight == .hover { highlightedID = nil }
    }

    override func pressed(at point: NSPoint) {
        if let row = row(at: point) { activate(row.id) }
    }

    public override var acceptsFirstResponder: Bool { handlesKeys }

    public override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: moveHighlight(by: 1)
        case 126: moveHighlight(by: -1)
        case 36, 76: activateHighlighted()
        default: super.keyDown(with: event)
        }
    }

    public override func accessibilityRole() -> NSAccessibility.Role? {
        semantics == .menu ? .menu : .list
    }

    public override func accessibilityLabel() -> String? { label }
    /// The rows from top to bottom. Separators are decoration.
    public override func accessibilityChildren() -> [Any]? { rowViews }
    public override func accessibilitySelectedChildren() -> [Any]? { rowViews.filter(\.isHighlighted) }

    // MARK: Rows

    /// Which optional parts every row of a list keeps room for.
    private struct RowLayout {
        let density: Density
        let check: Bool
        let leading: Bool

        /// Where the title starts.
        var textX: CGFloat {
            var x = ListPanelStyle.padding
            if check { x += ListPanelStyle.check + density.gap }
            if leading { x += ListPanelStyle.leading + density.gap }
            return x
        }
    }

    private final class RowView: NSView {
        let row: ListRow
        var isHighlighted = false
        var onPress: (() -> Void)?

        private let isMenuItem: Bool
        private let layoutRule: RowLayout
        private let check = IconView(.check, side: ListPanelStyle.check)
        private let slot = LeadingSlot(side: ListPanelStyle.leading, tile: .compact)
        private let title = Label(style: ListPanelStyle.text)
        private let detail = Label(style: ListPanelStyle.detailText)
        private let trailing: Label
        private let disclosure = IconView(.chevronRight, side: ListPanelStyle.disclosure)

        init(_ row: ListRow, layout: RowLayout, isMenuItem: Bool) {
            self.row = row
            self.isMenuItem = isMenuItem
            layoutRule = layout
            trailing = Label(style: layout.density.trailingText)
            super.init(frame: .zero)
            wantsLayer = true
            setAccessibilityIdentifier(row.identifier)
            title.text = row.title
            detail.text = row.detail ?? ""
            trailing.text = row.trailing ?? ""
            slot.leading = row.leading
            check.isHidden = row.check != .on
            slot.isHidden = !slot.isOccupied
            detail.isHidden = row.detail == nil
            trailing.isHidden = row.trailing == nil
            disclosure.isHidden = !row.showsDisclosure
            for label in [title, detail, trailing] {
                label.takesPointer = false
                label.setAccessibilityElement(false)
            }
            for view in [check, slot, title, detail, trailing, disclosure] { addSubview(view) }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// Room after the title for the parts at the end of the row.
        private var endWidth: CGFloat {
            var width = ListPanelStyle.padding
            if row.showsDisclosure { width += ListPanelStyle.disclosure + layoutRule.density.gap }
            if row.trailing != nil { width += trailing.textWidth + layoutRule.density.gap }
            return width
        }

        /// The width that shows every part of the row in full.
        var naturalWidth: CGFloat {
            var width = layoutRule.textX + title.textWidth + endWidth
            if row.detail != nil { width += layoutRule.density.gap + detail.textWidth }
            return width
        }

        override func layout() {
            super.layout()
            let gap = layoutRule.density.gap
            var x = ListPanelStyle.padding
            func centered(_ side: CGFloat) -> NSRect {
                NSRect(x: x, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
            }
            if layoutRule.check {
                check.frame = centered(ListPanelStyle.check)
                x += ListPanelStyle.check + gap
            }
            if layoutRule.leading {
                slot.frame = centered(ListPanelStyle.leading)
                x += ListPanelStyle.leading + gap
            }
            var end = bounds.width - ListPanelStyle.padding
            if row.showsDisclosure {
                disclosure.frame = NSRect(
                    x: end - ListPanelStyle.disclosure,
                    y: ((bounds.height - ListPanelStyle.disclosure) / 2).rounded(),
                    width: ListPanelStyle.disclosure,
                    height: ListPanelStyle.disclosure
                )
                end = disclosure.frame.minX - gap
            }
            if row.trailing != nil {
                let width = min(trailing.textWidth, max(0, end - x))
                trailing.place(textX: end - width, width: width, parentHeight: bounds.height)
                end -= width + gap
            }
            let titleWidth = row.detail == nil ? end - x : min(title.textWidth, max(0, end - x))
            title.place(textX: x, width: titleWidth, parentHeight: bounds.height)
            if row.detail != nil {
                let start = x + titleWidth + gap
                detail.place(textX: start, width: end - start, parentHeight: bounds.height)
            }
        }

        func apply(_ appearance: ListRowAppearance) {
            layer?.backgroundColor = appearance.fill.cgColor
            layer?.cornerRadius = ListPanelStyle.radius
            title.ink = appearance.ink
            check.ink = appearance.ink
            slot.ink = appearance.ink
            disclosure.ink = appearance.ink
            detail.ink = appearance.secondary
            trailing.ink = appearance.secondary
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { isMenuItem ? .menuItem : .button }
        override func isAccessibilityEnabled() -> Bool { row.isEnabled }
        /// The highlighted row is the selected one; a check is the row's value.
        override func isAccessibilitySelected() -> Bool { isHighlighted }

        override func accessibilityValue() -> Any? {
            switch row.check {
            case .none: nil
            case .off: 0
            case .on: 1
            }
        }

        override func accessibilityLabel() -> String? {
            [row.title, row.detail, row.trailing].compactMap { $0 }.joined(separator: ", ")
        }

        override func accessibilityPerformPress() -> Bool {
            guard row.isEnabled else { return false }
            onPress?()
            return true
        }
    }
}
