import AppKit

/// The colour of a count shown beside a name.
public enum CountTone: Sendable, CaseIterable {
    case neutral, error, warning

    func ink(_ theme: Theme) -> RGBA {
        switch self {
        case .neutral: theme.palette.text3
        case .error: theme.palette.error
        case .warning: theme.palette.warning
        }
    }
}

/// One choice of a `PillBar`.
public struct PillOption: Hashable, Sendable {
    public var title: String
    /// How many things the choice would show, read even when the pill shows only the title.
    public var count: String?
    public var showsCount: Bool
    public var countTone: CountTone
    /// A choice that cannot be made yet is dimmed and explains itself in `help`.
    public var isEnabled: Bool
    public var help: String?

    public init(
        _ title: String,
        count: String? = nil,
        showsCount: Bool = true,
        countTone: CountTone = .neutral,
        isEnabled: Bool = true,
        help: String? = nil
    ) {
        self.title = title
        self.count = count
        self.showsCount = showsCount
        self.countTone = countTone
        self.isEnabled = isEnabled
        self.help = help
    }
}

public struct PillOptionState: Hashable, Sendable {
    public var isSelected: Bool
    public var countTone: CountTone
    public var interaction: InteractionOverride

    public init(
        isSelected: Bool = false,
        countTone: CountTone = .neutral,
        interaction: InteractionOverride = []
    ) {
        self.isSelected = isSelected
        self.countTone = countTone
        self.interaction = interaction
    }
}

public struct PillOptionAppearance: Hashable, Sendable {
    public let fill, ink, count: RGBA
    /// A one-point ring inside the edge.
    public let outline: RGBA?
    /// The focus glow outside the edge.
    public let glow: RGBA?
    public let opacity: Double
}

public enum PillBarStyle {
    /// Space between a title and its count.
    public static let countGap: CGFloat = 5
    public static var countFont: NSFont { NSFont.systemFont(ofSize: 11, weight: .semibold) }
    /// How much of a choice that cannot be made yet shows.
    public static let disabledOpacity = 0.45

    public static func resolve(_ state: PillOptionState, _ theme: Theme) -> PillOptionAppearance {
        let palette = theme.palette
        let interaction = state.interaction
        let count = state.countTone.ink(theme)
        if interaction.contains(.disabled) {
            return PillOptionAppearance(
                fill: .clear,
                ink: palette.text2,
                count: count,
                outline: nil,
                glow: nil,
                opacity: disabledOpacity
            )
        }
        let glow = interaction.contains(.focused) ? palette.glow : nil
        if state.isSelected {
            return PillOptionAppearance(
                fill: palette.surface,
                ink: palette.text,
                count: count,
                outline: palette.border,
                glow: glow,
                opacity: 1
            )
        }
        let active = !interaction.isDisjoint(with: [.hovered, .pressed])
        return PillOptionAppearance(
            fill: active ? palette.hover : .clear,
            ink: active ? palette.text : palette.text2,
            count: count,
            outline: nil,
            glow: glow,
            opacity: 1
        )
    }
}

/// A row of pills of which one is selected: the tools of a panel, or the levels of a filter.
public final class PillBar: KitView {
    public enum Size: Sendable, CaseIterable {
        /// The tools of a panel.
        case tool
        /// The choices of a filter, closer together.
        case filter
        /// The tabs of a pane inside a tool.
        case detail
        /// A switch between two ways of showing the same thing, in a line of small text.
        case mini

        public var padding: CGFloat { self == .tool || self == .detail ? Space.x10 : Space.x8 }
        public var gap: CGFloat { self == .tool ? Space.x4 : Space.x2 }
        public var height: CGFloat { self == .mini ? 19 : Height.barItem }
        public var radius: CGFloat { self == .mini ? Radius.mini : Radius.item }

        public var text: TextStyle {
            switch self {
            case .tool: .compact
            case .filter, .detail: .label
            case .mini: .caption
            }
        }

        /// Whether the pills are tabs, each showing a view of its own, and not choices of a filter.
        public var isTabs: Bool { self == .tool || self == .detail }
    }

    public var options: [PillOption] {
        didSet { if options != oldValue { rebuild() } }
    }

    public var selectedIndex: Int {
        didSet {
            guard selectedIndex != oldValue else { return }
            markSelection()
        }
    }

    /// The name of the choice, read by assistive technology.
    public var label: String
    public let size: Size

    /// Called after the user selects another pill.
    public var onChange: ((Int) -> Void)?

    public private(set) var pills: [PillButton] = []

    public init(_ options: [PillOption], label: String, size: Size = .tool, selectedIndex: Int = 0) {
        self.options = options
        self.label = label
        self.size = size
        self.selectedIndex = selectedIndex
        super.init(frame: .zero)
        rebuild()
    }

    private func rebuild() {
        // A changed count keeps the pills, and with them the pointer state and keyboard focus.
        if pills.count != options.count {
            for pill in pills { pill.removeFromSuperview() }
            pills = options.indices.map { index in
                let pill = PillButton(options[index], index: index, size: size)
                pill.onPress = { [weak self] in self?.select(index) }
                addSubview(pill)
                return pill
            }
        } else {
            for (pill, option) in zip(pills, options) { pill.option = option }
        }
        markSelection()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func markSelection() {
        for (index, pill) in pills.enumerated() { pill.isSelected = index == selectedIndex }
    }

    /// Selects a pill as the user would, telling the owner.
    public func select(_ index: Int) {
        guard options.indices.contains(index), options[index].isEnabled, index != selectedIndex else {
            return
        }
        selectedIndex = index
        onChange?(index)
    }

    public override var intrinsicContentSize: NSSize {
        let widths = pills.reduce(0) { $0 + $1.intrinsicContentSize.width }
        return NSSize(
            width: widths + CGFloat(max(0, pills.count - 1)) * size.gap,
            height: size.height
        )
    }

    public override func layout() {
        super.layout()
        var x: CGFloat = 0
        for pill in pills {
            let width = pill.intrinsicContentSize.width
            pill.frame = NSRect(
                x: x,
                y: ((bounds.height - size.height) / 2).rounded(),
                width: width,
                height: size.height
            )
            x += width + size.gap
        }
    }

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? {
        size.isTabs ? .tabGroup : .radioGroup
    }
    public override func accessibilityLabel() -> String? { label }

    public override func accessibilityValue() -> Any? {
        options.indices.contains(selectedIndex) ? options[selectedIndex].title : nil
    }

    public override func accessibilityChildren() -> [Any]? { pills }

    public override func accessibilitySelectedChildren() -> [Any]? {
        pills.indices.contains(selectedIndex) ? [pills[selectedIndex]] : []
    }
}

/// One pill of a `PillBar`. Its count, when it has one, is its value to assistive technology, and
/// whether it is the selected one is its selection.
public final class PillButton: KitControl {
    public var option: PillOption {
        didSet {
            guard option != oldValue else { return }
            update()
        }
    }

    public var isSelected = false {
        didSet { if isSelected != oldValue { needsDisplay = true } }
    }

    public let index: Int
    private let size: PillBar.Size
    private let title: Label
    private let count = Label(style: .caption)

    init(_ option: PillOption, index: Int, size: PillBar.Size) {
        self.option = option
        self.index = index
        self.size = size
        title = Label(style: size.text)
        super.init(frame: .zero)
        count.fontOverride = PillBarStyle.countFont
        for label in [title, count] {
            label.takesPointer = false
            label.setAccessibilityElement(false)
            addSubview(label)
        }
        update()
    }

    private func update() {
        title.text = option.title
        count.text = option.count ?? ""
        count.isHidden = !option.showsCount || count.text.isEmpty
        isEnabled = option.isEnabled
        help = option.help
        invalidateIntrinsicContentSize()
        superview?.invalidateIntrinsicContentSize()
        superview?.needsLayout = true
        needsLayout = true
        needsDisplay = true
    }

    public var state: PillOptionState {
        PillOptionState(isSelected: isSelected, countTone: option.countTone, interaction: interaction)
    }

    public override var intrinsicContentSize: NSSize {
        var width = title.textWidth + 2 * size.padding
        if !count.isHidden { width += PillBarStyle.countGap + count.textWidth }
        return NSSize(width: width, height: size.height)
    }

    public override func layout() {
        super.layout()
        title.place(textX: size.padding, width: title.textWidth, parentHeight: bounds.height)
        count.place(
            textX: size.padding + title.textWidth + PillBarStyle.countGap,
            width: count.textWidth,
            parentHeight: bounds.height
        )
    }

    public override func refresh() { apply(PillBarStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: PillOptionAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = size.radius
        layer?.borderWidth = appearance.outline == nil ? 0 : 1
        layer?.borderColor = appearance.outline?.cgColor
        title.ink = appearance.ink
        count.ink = appearance.count
        alphaValue = appearance.opacity
        setGlow(appearance.glow, cornerRadius: size.radius)
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    public override func accessibilityLabel() -> String? { option.title }
    public override func accessibilityValue() -> Any? { option.count ?? (isSelected ? 1 : 0) }
    public override func isAccessibilitySelected() -> Bool { isSelected }
    public override func accessibilityChildren() -> [Any]? { [] }

    public override func accessibilityIdentifier() -> String {
        superview?.automationIdentifier(suffix: "\(index)") ?? ""
    }
}
