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
    /// Text at the end of the row, such as a kind or a value.
    public var trailing: String?
    /// The keys that run the row's command, such as "⌘T". They are shown at the end of the row in
    /// place of `trailing`, and read as the row's help.
    public var shortcut: String?
    /// How many steps the row's mark and title are set in from the others, as for a level of a tree.
    public var indentation: Int
    public var check: Check
    /// Shows a mark at the end for a row that opens another list.
    public var showsDisclosure: Bool
    /// Additional context for assistive technology, such as a bookmark's destination.
    public var help: String?
    /// Optional completion fraction in `0...1` drawn as a slim progress bar along the bottom of the row.
    public var progress: Double?
    public var isEnabled: Bool

    public init(
        id: AnyHashable,
        title: String,
        leading: Leading = .none,
        detail: String? = nil,
        trailing: String? = nil,
        shortcut: String? = nil,
        check: Check = .none,
        showsDisclosure: Bool = false,
        isEnabled: Bool = true,
        indentation: Int = 0,
        help: String? = nil,
        progress: Double? = nil,
        identifier: String? = nil
    ) {
        self.id = id
        self.identifier = identifier
        self.title = title
        self.leading = leading
        self.detail = detail
        self.trailing = trailing
        self.shortcut = shortcut
        self.indentation = indentation
        self.check = check
        self.showsDisclosure = showsDisclosure
        self.help = help
        self.progress = progress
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
    /// How far one step of a row's indentation sets its content in.
    public static let indentation = Space.x12
    /// Room a row's natural width keeps between its title and its shortcut, beyond the gap.
    public static let shortcutSpacing = Space.x16
    public static let text = TextStyle.body
    public static let detailText = TextStyle.label
    /// A separator is one point high with this much room above and below it.
    public static let separatorMargin = Space.x4
    /// The scroll indicator is a thin thumb in the gutter at the trailing edge, shown while the rows
    /// need more height than the list has. The system scroller is not used.
    public static let indicatorWidth: CGFloat = 3
    /// Space between the indicator and the trailing edge.
    public static let indicatorMargin = Space.x2
    public static let indicatorMinimumLength: CGFloat = 24

    /// The colour of the scroll indicator: the quiet track colour of the switch and the slider.
    public static func indicator(_ theme: Theme) -> RGBA { theme.palette.track }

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
///
/// A list given less height than its rows need scrolls them inside its bounds: the wheel and the
/// trackpad move them, and a highlight set by the keyboard or the owner is scrolled into view. It
/// stays one list to assistive technology, with every row, shown or not.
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

    /// The highlighted row. Setting it, or moving it with `moveHighlight(by:)`, scrolls the row into view.
    public var highlightedID: AnyHashable? {
        didSet {
            guard highlightedID != oldValue else { return }
            for view in rowViews { view.isHighlighted = view.row.id == highlightedID }
            needsDisplay = true
            // The owner may open a panel beside the row, so it is in place before the owner hears.
            if !highlightFollowsPointer, let highlightedID { scrollToRow(highlightedID) }
            if window?.isVisible == true {
                NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
                if semantics == .menu, !highlightFollowsPointer,
                    let selected = rowViews.first(where: \.isHighlighted)
                {
                    NSAccessibility.post(element: selected, notification: .focusedUIElementChanged)
                }
            }
            onHighlight?(highlightedID)
            if semantics == .list, !highlightFollowsPointer, window?.isVisible == true,
                let row = rowViews.first(where: \.isHighlighted)
            {
                // A suggestion can replace text in a focused field. Let the field finish
                // reporting its edit before speaking the selected result.
                Task { @MainActor [weak self, weak row] in
                    guard let self, let row, row.superview === self, row.isHighlighted,
                        let title = row.accessibilityLabel()
                    else { return }
                    announceForAccessibility(title)
                }
            }
        }
    }

    /// How far the rows are scrolled up, in points: zero shows the first row at the top. It stays
    /// between zero and the height the rows need beyond the list's own.
    public var scrollOffset: CGFloat {
        get {
            layoutSubtreeIfNeeded()
            return offset
        }
        set {
            let clamped = ListScrolling.clamp(newValue, content: contentHeight, viewport: bounds.height)
            guard clamped != offset else { return }
            offset = clamped
            needsLayout = true
        }
    }

    /// Whether the rows need more height than the list has, so that it scrolls.
    public var isScrollable: Bool { contentHeight > bounds.height }

    /// Called when a row is pressed, or activated from the keyboard.
    public var onActivate: ((AnyHashable) -> Void)?
    public var onHighlight: ((AnyHashable?) -> Void)?
    /// Called for a right click or a control-click, with the enabled row under the pointer. While it
    /// is nil such a click is left to AppKit.
    public var onContextMenu: ((AnyHashable?, NSEvent) -> Void)?

    /// When set, the list takes keyboard focus and handles the arrows and Return itself.
    public var handlesKeys = false

    private var rowViews: [RowView] = []
    private var separators: [(index: Int, view: Separator)] = []
    private let thumb = ScrollThumb()
    private var offset: CGFloat = 0
    /// The height the rows were last laid out in. A new height scrolls the highlighted row into view.
    private var laidOutHeight: CGFloat = 0
    /// Set when a row is to be scrolled into view at the next layout, because the list had no height.
    private var pendingReveal: AnyHashable?
    /// Set while the pointer moves the highlight. The row under the pointer is in view already, and a
    /// row cut off at the edge must not move under the pointer.
    private var highlightFollowsPointer = false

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
        // Rows scrolled past the edge are cut off, at the surface's rounded corners when it has them.
        clipsToBounds = true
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
        // The indicator stays above the rows.
        addSubview(thumb)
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

    private func height(of item: ListItem) -> CGFloat {
        if case .row = item { density.rowHeight } else { Self.separatorHeight }
    }

    /// The height of a panel showing the given number of rows without separators.
    public func height(forRows count: Int) -> CGFloat {
        CGFloat(count) * density.rowHeight + 2 * ListPanelStyle.inset
    }

    /// The height that shows every row, with the inset above and below.
    private var contentHeight: CGFloat {
        items.reduce(2 * ListPanelStyle.inset) { $0 + height(of: $1) }
    }

    /// The size that shows every row. A list given less height scrolls.
    public override var intrinsicContentSize: NSSize {
        let width = rowViews.map(\.naturalWidth).max() ?? 0
        return NSSize(width: width + 2 * ListPanelStyle.inset, height: contentHeight)
    }

    public override func layout() {
        super.layout()
        if bounds.height != laidOutHeight {
            laidOutHeight = bounds.height
            if let highlightedID { pendingReveal = highlightedID }
        }
        offset = ListScrolling.clamp(offset, content: contentHeight, viewport: bounds.height)
        if bounds.height > 0, let id = pendingReveal {
            pendingReveal = nil
            offset = revealingOffset(for: id) ?? offset
        }
        let inset = ListPanelStyle.inset
        var top = bounds.height - inset + offset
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
        layoutIndicator()
    }

    private func layoutIndicator() {
        thumb.layout(
            in: bounds,
            offset: offset,
            content: contentHeight,
            inset: ListPanelStyle.inset,
            isFlipped: false
        )
    }

    /// The frame of the scroll indicator, or nil while every row fits.
    var indicatorFrame: NSRect? {
        layoutSubtreeIfNeeded()
        return thumb.isHidden ? nil : thumb.frame
    }

    /// The frame of a row in the list's coordinates, to open another panel beside it. In a scrolled
    /// list it is where the row is shown, which may lie partly or wholly outside the bounds.
    public func frame(ofRow id: AnyHashable) -> NSRect? {
        layoutSubtreeIfNeeded()
        return rowViews.first { $0.row.id == id }?.frame
    }

    // MARK: Scrolling

    /// Scrolls the least distance that shows a row whole, with the list's inset around it where
    /// there is room. A list with no height yet does it when it is laid out.
    public func scrollToRow(_ id: AnyHashable) {
        guard bounds.height > 0 else {
            pendingReveal = id
            return
        }
        if let revealing = revealingOffset(for: id) { scrollOffset = revealing }
    }

    /// The offset nearest to the current one that shows a row whole.
    private func revealingOffset(for id: AnyHashable) -> CGFloat? {
        let inset = ListPanelStyle.inset
        var top = inset
        for item in items {
            if case .row(let row) = item, row.id == id {
                return ListScrolling.offset(
                    offset,
                    revealing: top - inset,
                    height: density.rowHeight + 2 * inset,
                    content: contentHeight,
                    viewport: bounds.height
                )
            }
            top += height(of: item)
        }
        return nil
    }

    public override func scrollWheel(with event: NSEvent) {
        guard isScrollable else {
            super.scrollWheel(with: event)
            return
        }
        scrollOffset -= ScrollThumb.wheelDelta(for: event, lineHeight: density.rowHeight)
        layoutSubtreeIfNeeded()
        // The rows move under a pointer that stays where it is.
        follow(pointerAt: convert(event.locationInWindow, from: nil))
    }

    public override func refresh() {
        let theme = interfaceTheme
        for view in rowViews {
            view.isHighlighted = view.row.id == highlightedID
            view.apply(ListPanelStyle.resolve(state(of: view.row), theme))
        }
        thumb.apply(ListPanelStyle.indicator(theme))
        layer?.masksToBounds = true
        layer?.cornerRadius = (superview as? PanelSurface)?.kind.radius ?? 0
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

    @discardableResult private func activate(_ id: AnyHashable, byPointer: Bool = false) -> Bool {
        guard rows.contains(where: { $0.id == id && $0.isEnabled }) else { return false }
        highlightFollowsPointer = byPointer
        highlightedID = id
        highlightFollowsPointer = false
        onActivate?(id)
        return true
    }

    // MARK: Pointer and keys

    public override var trackingOptions: NSTrackingArea.Options { [.mouseMoved] }

    /// The enabled row shown under a point. A row scrolled out of view is not under any point.
    private func row(at point: NSPoint) -> ListRow? {
        guard bounds.contains(point) else { return nil }
        layoutSubtreeIfNeeded()
        return rowViews.first { $0.frame.contains(point) && $0.row.isEnabled }?.row
    }

    /// Highlights the row under the pointer, or clears a hover highlight off the rows.
    private func follow(pointerAt point: NSPoint) {
        highlightFollowsPointer = true
        defer { highlightFollowsPointer = false }
        if let row = row(at: point) {
            highlightedID = row.id
        } else if highlight == .hover {
            highlightedID = nil
        }
    }

    public override func mouseMoved(with event: NSEvent) {
        follow(pointerAt: convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        // A hover highlight follows the pointer; an accent highlight also marks the keyboard's place.
        if highlight == .hover { highlightedID = nil }
    }

    public override func pressed(at point: NSPoint) {
        if let row = row(at: point) { activate(row.id, byPointer: true) }
    }

    /// Whether the list takes a click as the request for a context menu, which it then reports.
    private func asksForContextMenu(_ event: NSEvent) -> Bool {
        let isControlClick = event.type == .leftMouseDown && event.modifierFlags.contains(.control)
        guard let onContextMenu, event.type == .rightMouseDown || isControlClick else { return false }
        onContextMenu(row(at: convert(event.locationInWindow, from: nil))?.id, event)
        return true
    }

    public override func mouseDown(with event: NSEvent) {
        if !asksForContextMenu(event) { super.mouseDown(with: event) }
    }

    public override func rightMouseDown(with event: NSEvent) {
        if !asksForContextMenu(event) { super.rightMouseDown(with: event) }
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

    /// Every row from top to bottom, including rows scrolled out of view. Separators and the scroll
    /// indicator are decoration.
    public override func accessibilityChildren() -> [Any]? { rowViews }
    public override func accessibilitySelectedChildren() -> [Any]? { rowViews.filter(\.isHighlighted) }

    /// The rows shown, whole or in part.
    public override func accessibilityVisibleChildren() -> [Any]? {
        layoutSubtreeIfNeeded()
        return rowViews.filter { $0.frame.intersects(bounds) }
    }

    /// The scroll indicator. It is decoration: outside the accessibility tree and the pointer's reach.
    final class ScrollThumb: NSView {
        init() {
            super.init(frame: .zero)
            wantsLayer = true
            isHidden = true
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func apply(_ color: RGBA) {
            layer?.backgroundColor = color.cgColor
            layer?.cornerRadius = ListPanelStyle.indicatorWidth / 2
        }

        func layout(
            in bounds: NSRect,
            offset: CGFloat,
            content: CGFloat,
            inset: CGFloat = ListPanelStyle.indicatorMargin,
            isFlipped: Bool
        ) {
            guard
                let geometry = ListScrolling.thumb(
                    offset: offset,
                    content: content,
                    viewport: bounds.height,
                    track: bounds.height - 2 * inset,
                    minimumLength: ListPanelStyle.indicatorMinimumLength
                )
            else {
                isHidden = true
                return
            }
            isHidden = false
            frame = NSRect(
                x: bounds.width - ListPanelStyle.indicatorMargin - ListPanelStyle.indicatorWidth,
                y: isFlipped ? inset + geometry.top : bounds.height - inset - geometry.top - geometry.length,
                width: ListPanelStyle.indicatorWidth,
                height: geometry.length
            )
        }

        static func wheelDelta(for event: NSEvent, lineHeight: CGFloat) -> CGFloat {
            event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * lineHeight
        }
    }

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
        private let progressTrack = CALayer()
        private let progressFill = CALayer()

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
            trailing.text = endText ?? ""
            slot.leading = row.leading
            check.isHidden = row.check != .on
            slot.isHidden = !slot.isOccupied
            detail.isHidden = row.detail == nil
            trailing.isHidden = endText == nil
            disclosure.isHidden = !row.showsDisclosure
            for label in [title, detail, trailing] {
                label.takesPointer = false
                label.setAccessibilityElement(false)
            }
            for view in [check, slot, title, detail, trailing, disclosure] { addSubview(view) }
            progressTrack.cornerRadius = 1.5
            progressFill.cornerRadius = 1.5
            progressTrack.isHidden = row.progress == nil
            progressFill.isHidden = row.progress == nil
            layer?.addSublayer(progressTrack)
            progressTrack.addSublayer(progressFill)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// The text shown at the end of the row.
        private var endText: String? { row.shortcut ?? row.trailing }

        /// How far the row's mark and title are set in, after the check all rows line up on.
        private var indent: CGFloat {
            CGFloat(max(0, row.indentation)) * ListPanelStyle.indentation
        }

        /// Room after the title for the parts at the end of the row.
        private var endWidth: CGFloat {
            var width = ListPanelStyle.padding
            if row.showsDisclosure { width += ListPanelStyle.disclosure + layoutRule.density.gap }
            if endText != nil { width += trailing.textWidth + layoutRule.density.gap }
            if row.shortcut != nil { width += ListPanelStyle.shortcutSpacing }
            return width
        }

        /// The width that shows every part of the row in full.
        var naturalWidth: CGFloat {
            var width = indent + layoutRule.textX + title.textWidth + endWidth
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
            x += indent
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
            if endText != nil {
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
            if let fraction = row.progress {
                let trackX = ListPanelStyle.padding
                let trackW = max(0, bounds.width - ListPanelStyle.padding * 2)
                let clamped = CGFloat(min(1, max(0, fraction)))
                let trackY: CGFloat = isFlipped ? bounds.height - 4 : 1
                progressTrack.isHidden = false
                progressFill.isHidden = false
                progressTrack.frame = CGRect(x: trackX, y: trackY, width: trackW, height: 3)
                progressFill.frame = CGRect(x: 0, y: 0, width: trackW * clamped, height: 3)
            } else {
                progressTrack.isHidden = true
                progressFill.isHidden = true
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
            let palette = interfaceTheme.palette
            progressTrack.backgroundColor = palette.track.cgColor
            progressFill.backgroundColor = palette.accent.cgColor
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { isMenuItem ? .menuItem : .button }
        // The row is one element. A label's cell would otherwise be met below it as text of its own.
        override func accessibilityChildren() -> [Any]? { [] }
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

        override func accessibilityHelp() -> String? {
            if row.showsDisclosure { return "Opens a submenu" }
            return row.help ?? row.shortcut ?? super.accessibilityHelp()
        }

        override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
            if selector == #selector(accessibilityPerformShowMenu) {
                return row.showsDisclosure && row.isEnabled
            }
            return super.isAccessibilitySelectorAllowed(selector)
        }

        override func accessibilityPerformShowMenu() -> Bool {
            row.showsDisclosure && accessibilityPerformPress()
        }

        override func accessibilityPerformPress() -> Bool {
            guard row.isEnabled else { return false }
            onPress?()
            return true
        }
    }
}
