import AppKit

public struct RadioRowState: Hashable, Sendable {
    public var isSelected: Bool
    /// Whether the pointer is over this row.
    public var isHovered: Bool
    /// The state of the whole list.
    public var interaction: InteractionOverride

    public init(isSelected: Bool = false, isHovered: Bool = false, interaction: InteractionOverride = []) {
        self.isSelected = isSelected
        self.isHovered = isHovered
        self.interaction = interaction
    }
}

public struct RadioRowAppearance: Hashable, Sendable {
    /// The row, the mark and the dot in the mark.
    public let fill, mark, dot: RGBA
    public let ink, detail: RGBA
    /// A ring inside the edge of the mark.
    public let outline: RGBA?
    /// The focus glow around the mark of the selected row.
    public let glow: RGBA?
}

public enum RadioListStyle {
    public static let rowHeight = Height.band
    public static let rowGap = Space.x2
    public static let padding = Space.x10
    public static let radius = Radius.control
    public static let mark = Height.mini
    public static let dot: CGFloat = 7
    /// The ring of a mark that is not selected.
    public static let ringWidth: CGFloat = 1.5
    /// Between the mark and the text.
    public static let gap = Space.x10
    /// Between the title and the detail.
    public static let lineGap: CGFloat = 1
    public static let text = TextStyle.body
    public static let detail = TextStyle.label

    public static func resolve(_ state: RadioRowState, _ theme: Theme) -> RadioRowAppearance {
        let palette = theme.palette
        let disabled = state.interaction.contains(.disabled)
        let glow = state.isSelected && state.interaction.contains(.focused) && !disabled ? palette.glow : nil
        if state.isSelected {
            return RadioRowAppearance(
                fill: palette.hover,
                mark: disabled ? palette.disabled : palette.accent,
                dot: palette.onAccent,
                ink: disabled ? palette.disabled : palette.text,
                detail: disabled ? palette.disabled : palette.text2,
                outline: nil,
                glow: glow
            )
        }
        let hovered = state.isHovered && !disabled
        return RadioRowAppearance(
            fill: .clear,
            mark: palette.field,
            dot: .clear,
            ink: disabled ? palette.disabled : palette.text,
            detail: disabled ? palette.disabled : palette.text2,
            outline: disabled ? palette.disabled : hovered ? palette.text2 : palette.textMenu,
            glow: nil
        )
    }
}

/// A list of choices, each with a line of detail, of which one is selected.
public final class RadioList: KitControl {
    /// One choice.
    public struct Item: Hashable, Sendable {
        public var title: String
        public var detail: String

        public init(_ title: String, detail: String = "") {
            self.title = title
            self.detail = detail
        }
    }

    public var items: [Item] {
        didSet { if items != oldValue { rebuild() } }
    }

    public var selectedIndex: Int {
        didSet {
            markSelection()
            needsDisplay = true
        }
    }

    /// The name of the choice, read by assistive technology.
    public var label: String

    /// Called after the user selects another row.
    public var onChange: ((Int) -> Void)?

    private var rows: [Row] = []
    private var hoveredIndex: Int? {
        didSet { if hoveredIndex != oldValue { needsDisplay = true } }
    }
    private var moveTracking: NSTrackingArea?

    public init(_ items: [Item], label: String, selectedIndex: Int = 0) {
        self.items = items
        self.label = label
        self.selectedIndex = selectedIndex
        super.init(frame: .zero)
        rebuild()
    }

    public override var isFlipped: Bool { true }

    public func state(of index: Int) -> RadioRowState {
        RadioRowState(
            isSelected: index == selectedIndex,
            isHovered: index == hoveredIndex,
            interaction: interaction
        )
    }

    private func rebuild() {
        for row in rows { row.removeFromSuperview() }
        rows = items.indices.map { index in
            let row = Row(items[index], index: index)
            row.onPress = { [weak self] in self?.select(index) }
            addSubview(row)
            return row
        }
        markSelection()
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    /// Assistive technology reads each row's selection before the list is drawn.
    private func markSelection() {
        for (index, row) in rows.enumerated() { row.isSelected = index == selectedIndex }
    }

    /// Selects a row as the user would, telling the owner.
    public func select(_ index: Int) {
        guard isEnabled, items.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        onChange?(index)
        if let action { NSApplication.shared.sendAction(action, to: target, from: self) }
    }

    public override var intrinsicContentSize: NSSize {
        let style = RadioListStyle.self
        let widest = rows.map(\.textWidth).max() ?? 0
        let gaps = CGFloat(max(0, rows.count - 1)) * style.rowGap
        return NSSize(
            width: 2 * style.padding + style.mark + style.gap + widest,
            height: CGFloat(rows.count) * style.rowHeight + gaps
        )
    }

    /// Where a row is drawn.
    public func frame(ofRow index: Int) -> NSRect {
        let style = RadioListStyle.self
        return NSRect(
            x: 0,
            y: CGFloat(index) * (style.rowHeight + style.rowGap),
            width: bounds.width,
            height: style.rowHeight
        )
    }

    public override func layout() {
        super.layout()
        for (index, row) in rows.enumerated() { row.frame = frame(ofRow: index) }
    }

    public override func refresh() {
        let theme = interfaceTheme
        var glow: (RGBA, NSRect)?
        for (index, row) in rows.enumerated() {
            let appearance = RadioListStyle.resolve(state(of: index), theme)
            row.isSelected = index == selectedIndex
            row.apply(appearance)
            if let color = appearance.glow { glow = (color, convert(row.markFrame, from: row)) }
        }
        setGlow(glow?.0, cornerRadius: RadioListStyle.mark / 2, around: glow?.1)
    }

    // MARK: Pointer and keys

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let moveTracking { removeTrackingArea(moveTracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        moveTracking = area
    }

    private func row(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        return rows.firstIndex { $0.frame.contains(point) }
    }

    public override func mouseMoved(with event: NSEvent) { hoveredIndex = row(at: event) }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hoveredIndex = nil
    }

    public override func mouseUp(with event: NSEvent) {
        guard liveInteraction.contains(.pressed) else { return }
        liveInteraction.remove(.pressed)
        if let index = row(at: event) { select(index) }
    }

    public override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 126, 123: select(selectedIndex - 1)
        case 125, 124: select(selectedIndex + 1)
        default: super.keyDown(with: event)
        }
    }

    // A press on the list as a whole has no meaning; each row is pressed on its own.
    public override func performPress() {}

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioGroup }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? {
        items.indices.contains(selectedIndex) ? items[selectedIndex].title : nil
    }
    public override func accessibilityPerformPress() -> Bool { false }
    public override func accessibilityChildren() -> [Any]? { rows }

    public override func accessibilitySelectedChildren() -> [Any]? {
        rows.indices.contains(selectedIndex) ? [rows[selectedIndex]] : []
    }

    /// One choice. The list handles the pointer; assistive technology presses the row itself.
    private final class Row: NSView {
        let item: Item
        let index: Int
        var isSelected = false
        var onPress: (() -> Void)?
        private let mark = NSView()
        private let dot = NSView()
        private let title = Label(style: RadioListStyle.text)
        private let detail = Label(style: RadioListStyle.detail)

        init(_ item: Item, index: Int) {
            self.item = item
            self.index = index
            super.init(frame: .zero)
            wantsLayer = true
            mark.wantsLayer = true
            dot.wantsLayer = true
            title.text = item.title
            detail.text = item.detail
            detail.isHidden = item.detail.isEmpty
            for label in [title, detail] {
                label.takesPointer = false
                label.setAccessibilityElement(false)
            }
            mark.addSubview(dot)
            for view in [mark, title, detail] { addSubview(view) }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        var textWidth: CGFloat { max(title.textWidth, item.detail.isEmpty ? 0 : detail.textWidth) }

        var markFrame: NSRect {
            let style = RadioListStyle.self
            return NSRect(
                x: style.padding,
                y: ((bounds.height - style.mark) / 2).rounded(),
                width: style.mark,
                height: style.mark
            )
        }

        override func layout() {
            super.layout()
            let style = RadioListStyle.self
            mark.frame = markFrame
            let inset = (style.mark - style.dot) / 2
            dot.frame = NSRect(x: inset, y: inset, width: style.dot, height: style.dot)
            let textX = style.padding + style.mark + style.gap
            let room = max(0, bounds.width - textX - style.padding)
            let titleHeight = title.fittingSize.height
            let detailHeight = item.detail.isEmpty ? 0 : detail.fittingSize.height + style.lineGap
            var y = ((bounds.height - titleHeight - detailHeight) / 2).rounded()
            title.frame = NSRect(
                x: textX - Label.inset,
                y: y,
                width: room + 2 * Label.inset,
                height: titleHeight
            )
            y += titleHeight + style.lineGap
            detail.frame = NSRect(
                x: textX - Label.inset,
                y: y,
                width: room + 2 * Label.inset,
                height: detail.fittingSize.height
            )
        }

        func apply(_ appearance: RadioRowAppearance) {
            let style = RadioListStyle.self
            layer?.backgroundColor = appearance.fill.cgColor
            layer?.cornerRadius = style.radius
            mark.layer?.backgroundColor = appearance.mark.cgColor
            mark.layer?.cornerRadius = style.mark / 2
            mark.layer?.borderWidth = appearance.outline == nil ? 0 : style.ringWidth
            mark.layer?.borderColor = appearance.outline?.cgColor
            dot.layer?.backgroundColor = appearance.dot.cgColor
            dot.layer?.cornerRadius = style.dot / 2
            title.ink = appearance.ink
            detail.ink = appearance.detail
        }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
        override func accessibilityLabel() -> String? { item.title }
        override func accessibilityHelp() -> String? { item.detail.isEmpty ? nil : item.detail }
        override func accessibilityValue() -> Any? { isSelected ? 1 : 0 }
        override func isAccessibilitySelected() -> Bool { isSelected }
        /// A row can be chosen while its list can.
        override func isAccessibilityEnabled() -> Bool { (superview as? NSControl)?.isEnabled ?? true }
        /// The title is the row's label, not a child of its own.
        override func accessibilityChildren() -> [Any]? { [] }

        override func accessibilityIdentifier() -> String {
            superview?.automationIdentifier(suffix: "\(index)") ?? ""
        }

        override func accessibilityPerformPress() -> Bool {
            guard isAccessibilityEnabled() else { return false }
            onPress?()
            return true
        }
    }
}
