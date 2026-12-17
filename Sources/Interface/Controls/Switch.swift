import AppKit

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
            fill: fill.mixed(with: palette.text, amount: ButtonStyle.shift(state.interaction)),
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
