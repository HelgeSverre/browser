import AppKit

public struct IconButtonState: Hashable, Sendable {
    /// Whether the thing the button toggles is showing.
    public var isOn: Bool
    public var interaction: InteractionOverride

    public init(isOn: Bool = false, interaction: InteractionOverride = []) {
        self.isOn = isOn
        self.interaction = interaction
    }
}

public struct IconButtonAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    public let glow: RGBA?
}

public enum IconButtonStyle {
    public static func resolve(_ state: IconButtonState, _ theme: Theme) -> IconButtonAppearance {
        let palette = theme.palette
        let interaction = state.interaction
        if interaction.contains(.disabled) {
            return IconButtonAppearance(fill: .clear, ink: palette.disabled, glow: nil)
        }
        let glow = interaction.contains(.focused) ? palette.glow : nil
        let pressed = palette.hover.mixed(with: palette.text, amount: ButtonStyle.hoverShift)
        if state.isOn {
            return IconButtonAppearance(
                fill: interaction.contains(.pressed) ? pressed : palette.hover,
                ink: palette.accent,
                glow: glow
            )
        }
        if interaction.contains(.pressed) {
            return IconButtonAppearance(fill: pressed, ink: palette.text, glow: glow)
        }
        if interaction.contains(.hovered) {
            return IconButtonAppearance(fill: palette.hover, ink: palette.text, glow: glow)
        }
        return IconButtonAppearance(fill: .clear, ink: palette.text2, glow: glow)
    }
}

/// A square button that shows one icon. Its label is read by assistive technology and shown as a tooltip.
public final class IconButton: KitControl {
    public enum Size: Sendable, CaseIterable {
        case toolbar, strip, field, small, mini

        public var side: CGFloat {
            switch self {
            case .toolbar: Height.toolButton
            case .strip: Height.row
            case .field: Height.barItem
            case .small: Height.chip
            case .mini: Height.mini
            }
        }

        public var icon: CGFloat {
            switch self {
            case .toolbar: 17
            case .strip: 16
            case .field: 15
            case .small: 14
            case .mini: 12
            }
        }

        public var radius: CGFloat {
            switch self {
            case .toolbar, .strip: Radius.tab
            case .field, .small: Radius.item
            case .mini: Radius.mini
            }
        }
    }

    public var icon: Icon {
        didSet { glyph.icon = icon }
    }

    /// The name of the action, such as "Reload".
    public var label: String {
        didSet { toolTip = label }
    }

    public var size: Size {
        didSet {
            glyph.side = size.icon
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    public var isOn = false {
        didSet { needsDisplay = true }
    }

    private let glyph: IconView

    public init(_ icon: Icon, label: String, size: Size = .toolbar) {
        self.icon = icon
        self.label = label
        self.size = size
        glyph = IconView(icon, side: size.icon)
        super.init(frame: NSRect(x: 0, y: 0, width: size.side, height: size.side))
        addSubview(glyph)
        toolTip = label
    }

    public var state: IconButtonState { IconButtonState(isOn: isOn, interaction: interaction) }

    public override var intrinsicContentSize: NSSize { NSSize(width: size.side, height: size.side) }

    public override func layout() {
        super.layout()
        glyph.frame = bounds
    }

    public override func refresh() { apply(IconButtonStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: IconButtonAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = size.radius
        glyph.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: size.radius)
    }

    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? { isOn ? 1 : 0 }
}
