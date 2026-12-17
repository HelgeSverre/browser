import AppKit

/// The look of a checkbox or a radio button: the box, its mark and the title beside it.
public struct MarkAppearance: Hashable, Sendable {
    public let fill, mark, ink: RGBA
    /// A ring inside the edge of the box, `CheckboxStyle.ringWidth` wide.
    public let outline: RGBA?
    public let glow: RGBA?
}

/// The look a checkbox and a radio button share for a state.
func resolveMark(_ state: ToggleState, _ theme: Theme) -> MarkAppearance {
    let palette = theme.palette
    if state.interaction.contains(.disabled) {
        return MarkAppearance(
            fill: state.isOn ? palette.disabled : palette.field,
            mark: palette.field,
            ink: palette.disabled,
            outline: state.isOn ? nil : palette.disabled,
            glow: nil
        )
    }
    let glow = state.interaction.contains(.focused) ? palette.glow : nil
    let amount = ButtonStyle.shift(state.interaction)
    if state.isOn {
        return MarkAppearance(
            fill: palette.accent.mixed(with: palette.text, amount: amount),
            mark: palette.onAccent,
            ink: palette.text,
            outline: nil,
            glow: glow
        )
    }
    return MarkAppearance(
        fill: amount > 0 ? palette.hover : palette.field,
        mark: .clear,
        ink: palette.text,
        outline: amount > 0 ? palette.text2 : palette.text3,
        glow: glow
    )
}

/// The parts a checkbox and a radio button share: a box at the leading edge and an optional title.
public class MarkControl: KitControl {
    /// The name of the choice. It is shown beside the box when `showsTitle` is set.
    public var label: String {
        didSet { update() }
    }

    public var showsTitle: Bool {
        didSet { update() }
    }

    let box = NSView()
    private let title = Label(style: CheckboxStyle.text)

    init(label: String, showsTitle: Bool) {
        self.label = label
        self.showsTitle = showsTitle
        super.init(frame: .zero)
        box.wantsLayer = true
        title.takesPointer = false
        title.setAccessibilityElement(false)
        addSubview(box)
        addSubview(title)
        update()
    }

    var isMarked: Bool { false }
    var boxRadius: CGFloat { CheckboxStyle.radius }

    public var state: ToggleState { ToggleState(isOn: isMarked, interaction: interaction) }

    private func update() {
        title.text = label
        title.isHidden = !showsTitle
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize {
        let side = CheckboxStyle.side
        return NSSize(width: showsTitle ? side + CheckboxStyle.gap + title.textWidth : side, height: side)
    }

    var boxFrame: NSRect {
        let side = CheckboxStyle.side
        return NSRect(x: 0, y: ((bounds.height - side) / 2).rounded(), width: side, height: side)
    }

    public override func layout() {
        super.layout()
        box.frame = boxFrame
        let start = CheckboxStyle.side + CheckboxStyle.gap
        title.place(textX: start, width: bounds.width - start, parentHeight: bounds.height)
    }

    public func apply(_ appearance: MarkAppearance) {
        box.layer?.backgroundColor = appearance.fill.cgColor
        box.layer?.cornerRadius = boxRadius
        box.layer?.borderWidth = appearance.outline == nil ? 0 : CheckboxStyle.ringWidth
        box.layer?.borderColor = appearance.outline?.cgColor
        title.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: boxRadius, around: boxFrame)
    }

    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? { isMarked ? 1 : 0 }
}
