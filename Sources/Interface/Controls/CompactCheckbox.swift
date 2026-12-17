import AppKit

/// The look of a checkbox: the box, its mark and the title beside it.
public struct MarkAppearance: Hashable, Sendable {
    public let fill, mark, ink: RGBA
    /// A ring inside the edge of the box, one point wide.
    public let outline: RGBA?
    public let glow: RGBA?
}

public enum CompactCheckboxStyle {
    public static let height = Height.barItem
    public static let padding = Space.x6
    public static let side: CGFloat = 14
    public static let radius = Radius.glyph
    public static let mark: CGFloat = 10
    /// The mark is drawn heavier than the kit's check, to stay clear at this size.
    public static let markWidth: CGFloat = 3.5
    public static let gap = Space.x6
    public static let text = TextStyle.label

    public static func resolve(_ state: ToggleState, _ theme: Theme) -> MarkAppearance {
        let palette = theme.palette
        let interaction = state.interaction
        if interaction.contains(.disabled) {
            return MarkAppearance(
                fill: state.isOn ? palette.disabled : .clear,
                mark: palette.page,
                ink: palette.disabled,
                outline: state.isOn ? nil : palette.disabled,
                glow: nil
            )
        }
        let glow = interaction.contains(.focused) ? palette.glow : nil
        let active = !interaction.isDisjoint(with: [.hovered, .pressed])
        let shift = ButtonStyle.shift(interaction)
        if state.isOn {
            return MarkAppearance(
                fill: palette.accent.mixed(with: palette.text, amount: shift),
                mark: palette.page,
                ink: active ? palette.text : palette.text2,
                outline: nil,
                glow: glow
            )
        }
        return MarkAppearance(
            fill: .clear,
            mark: .clear,
            ink: active ? palette.text : palette.text2,
            outline: active ? palette.text2 : palette.text3,
            glow: glow
        )
    }
}

/// A small checkbox with its title beside it, as low as a bar item: an option of a filter bar.
public final class CompactCheckbox: KitControl {
    public var isChecked: Bool {
        didSet { if isChecked != oldValue { needsDisplay = true } }
    }

    public var title: String {
        didSet { update() }
    }

    /// Called after the user changes the box.
    public var onChange: ((Bool) -> Void)?

    private let box = NSView()
    private let check = IconView(.check, side: CompactCheckboxStyle.mark)
    private let label = Label(style: CompactCheckboxStyle.text)

    public init(_ title: String, isChecked: Bool = false) {
        self.title = title
        self.isChecked = isChecked
        super.init(frame: .zero)
        box.wantsLayer = true
        check.lineWidth = CompactCheckboxStyle.markWidth
        label.takesPointer = false
        label.setAccessibilityElement(false)
        box.addSubview(check)
        addSubview(box)
        addSubview(label)
        update()
    }

    public var state: ToggleState { ToggleState(isOn: isChecked, interaction: interaction) }

    private func update() {
        label.text = title
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize {
        let style = CompactCheckboxStyle.self
        return NSSize(
            width: 2 * style.padding + style.side + style.gap + label.textWidth,
            height: style.height
        )
    }

    /// Where the box is drawn, for a test.
    public var boxFrame: NSRect {
        let style = CompactCheckboxStyle.self
        return NSRect(
            x: style.padding,
            y: ((bounds.height - style.side) / 2).rounded(),
            width: style.side,
            height: style.side
        )
    }

    public override func layout() {
        super.layout()
        let style = CompactCheckboxStyle.self
        box.frame = boxFrame
        check.frame = box.bounds
        let start = style.padding + style.side + style.gap
        label.place(textX: start, width: bounds.width - start - style.padding, parentHeight: bounds.height)
    }

    public override func refresh() { apply(CompactCheckboxStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: MarkAppearance) {
        let style = CompactCheckboxStyle.self
        box.layer?.backgroundColor = appearance.fill.cgColor
        box.layer?.cornerRadius = style.radius
        box.layer?.borderWidth = appearance.outline == nil ? 0 : 1
        box.layer?.borderColor = appearance.outline?.cgColor
        check.isHidden = !isChecked
        check.ink = appearance.mark
        label.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: style.radius, around: boxFrame)
    }

    public override func performPress() {
        guard isEnabled else { return }
        isChecked.toggle()
        onChange?(isChecked)
        super.performPress()
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    public override func accessibilityLabel() -> String? { title }
    public override func accessibilityValue() -> Any? { isChecked ? 1 : 0 }
    public override func accessibilityChildren() -> [Any]? { [] }
}
