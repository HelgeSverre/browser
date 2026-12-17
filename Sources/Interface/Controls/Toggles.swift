import AppKit

/// The state of a control that is on or off.
public struct ToggleState: Hashable, Sendable {
    public var isOn: Bool
    public var interaction: InteractionOverride

    public init(isOn: Bool = false, interaction: InteractionOverride = []) {
        self.isOn = isOn
        self.interaction = interaction
    }
}

/// How far a toggle's fill moves towards the text colour under the pointer and when pressed.
private func shift(_ interaction: InteractionOverride) -> Double {
    interaction.contains(.pressed)
        ? ButtonStyle.pressShift : interaction.contains(.hovered) ? ButtonStyle.hoverShift : 0
}

// MARK: Switch

public struct SwitchAppearance: Hashable, Sendable {
    public let fill, knob: RGBA
    public let glow: RGBA?
}

public enum SwitchStyle {
    public static let width: CGFloat = 36
    public static let height = Height.chip
    public static let knob: CGFloat = 18
    public static let inset = Space.x2
    public static let radius = Radius.track

    public static func resolve(_ state: ToggleState, _ theme: Theme) -> SwitchAppearance {
        let palette = theme.palette
        if state.interaction.contains(.disabled) {
            return SwitchAppearance(fill: palette.border, knob: palette.disabled, glow: nil)
        }
        let fill = state.isOn ? palette.accent : palette.track
        return SwitchAppearance(
            fill: fill.mixed(with: palette.text, amount: shift(state.interaction)),
            // The knob is white when off in both schemes, as the design draws it.
            knob: state.isOn ? palette.onAccent : .white,
            glow: state.interaction.contains(.focused) ? palette.glow : nil
        )
    }
}

/// A switch for a setting that takes effect at once.
public final class Switch: KitControl {
    public var isOn: Bool {
        didSet {
            needsLayout = true
            needsDisplay = true
        }
    }

    /// The name of the setting, read by assistive technology.
    public var label: String

    /// Called after the user changes the switch.
    public var onChange: ((Bool) -> Void)?

    private let knob = NSView()

    public init(label: String, isOn: Bool = false) {
        self.label = label
        self.isOn = isOn
        super.init(frame: NSRect(x: 0, y: 0, width: SwitchStyle.width, height: SwitchStyle.height))
        knob.wantsLayer = true
        addSubview(knob)
    }

    public var state: ToggleState { ToggleState(isOn: isOn, interaction: interaction) }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: SwitchStyle.width, height: SwitchStyle.height)
    }

    public override func layout() {
        super.layout()
        let side = SwitchStyle.knob
        knob.frame = NSRect(
            x: isOn ? bounds.width - SwitchStyle.inset - side : SwitchStyle.inset,
            y: ((bounds.height - side) / 2).rounded(),
            width: side,
            height: side
        )
    }

    public override func refresh() { apply(SwitchStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: SwitchAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = SwitchStyle.radius
        knob.layer?.backgroundColor = appearance.knob.cgColor
        knob.layer?.cornerRadius = SwitchStyle.knob / 2
        setGlow(appearance.glow, cornerRadius: SwitchStyle.radius)
    }

    public override func performPress() {
        guard isEnabled else { return }
        isOn.toggle()
        onChange?(isOn)
        super.performPress()
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    public override func accessibilitySubrole() -> NSAccessibility.Subrole? { .switch }
    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? { isOn ? 1 : 0 }
}

// MARK: Checkbox and radio

/// The look of a checkbox or a radio button: the box, its mark and the title beside it.
public struct MarkAppearance: Hashable, Sendable {
    public let fill, mark, ink: RGBA
    /// A ring inside the edge of the box, `CheckboxStyle.ringWidth` wide.
    public let outline: RGBA?
    public let glow: RGBA?
}

private func resolveMark(_ state: ToggleState, _ theme: Theme) -> MarkAppearance {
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
    let amount = shift(state.interaction)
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

public enum CheckboxStyle {
    public static let side: CGFloat = 18
    public static let radius = Radius.mini
    public static let mark: CGFloat = 13
    public static let ringWidth: CGFloat = 1.5
    /// Space between the box and the title.
    public static let gap = Space.x8
    public static let text = TextStyle.body

    public static func resolve(_ state: ToggleState, _ theme: Theme) -> MarkAppearance {
        resolveMark(state, theme)
    }
}

public enum RadioStyle {
    public static let side = CheckboxStyle.side
    public static let dot: CGFloat = 7
    public static let ringWidth = CheckboxStyle.ringWidth
    public static let gap = CheckboxStyle.gap
    public static let text = CheckboxStyle.text

    public static func resolve(_ state: ToggleState, _ theme: Theme) -> MarkAppearance {
        resolveMark(state, theme)
    }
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

/// A box that is checked or not.
public final class Checkbox: MarkControl {
    public var isChecked: Bool {
        didSet { needsDisplay = true }
    }

    /// Called after the user changes the box.
    public var onChange: ((Bool) -> Void)?

    private let check = IconView(.check, side: CheckboxStyle.mark)

    public init(_ label: String, isChecked: Bool = false, showsTitle: Bool = false) {
        self.isChecked = isChecked
        super.init(label: label, showsTitle: showsTitle)
        box.addSubview(check)
    }

    override var isMarked: Bool { isChecked }

    public override func layout() {
        super.layout()
        check.frame = box.bounds
    }

    public override func refresh() { apply(CheckboxStyle.resolve(state, interfaceTheme)) }

    public override func apply(_ appearance: MarkAppearance) {
        super.apply(appearance)
        check.isHidden = !isChecked
        check.ink = appearance.mark
    }

    public override func performPress() {
        guard isEnabled else { return }
        isChecked.toggle()
        onChange?(isChecked)
        super.performPress()
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
}

/// One choice of several. The owner clears the other choices when one is selected.
public final class Radio: MarkControl {
    public var isSelected: Bool {
        didSet { needsDisplay = true }
    }

    /// Called when the user selects this choice. It is not called for a choice that is already selected.
    public var onSelect: (() -> Void)?

    private let dot = NSView()

    public init(_ label: String, isSelected: Bool = false, showsTitle: Bool = false) {
        self.isSelected = isSelected
        super.init(label: label, showsTitle: showsTitle)
        dot.wantsLayer = true
        box.addSubview(dot)
    }

    override var isMarked: Bool { isSelected }
    override var boxRadius: CGFloat { RadioStyle.side / 2 }

    public override func layout() {
        super.layout()
        let inset = (RadioStyle.side - RadioStyle.dot) / 2
        dot.frame = box.bounds.insetBy(dx: inset, dy: inset)
    }

    public override func refresh() { apply(RadioStyle.resolve(state, interfaceTheme)) }

    public override func apply(_ appearance: MarkAppearance) {
        super.apply(appearance)
        dot.isHidden = !isSelected
        dot.layer?.backgroundColor = appearance.mark.cgColor
        dot.layer?.cornerRadius = RadioStyle.dot / 2
    }

    public override func performPress() {
        guard isEnabled else { return }
        if !isSelected {
            isSelected = true
            onSelect?()
        }
        super.performPress()
    }

    public override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
}
