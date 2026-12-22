import AppKit

public struct ButtonState: Hashable, Sendable {
    public var kind: Button.Kind
    public var interaction: InteractionOverride
    /// Whether the button sits on a raised surface, where a secondary button needs a fill of its own.
    public var isOnPanel: Bool

    public init(kind: Button.Kind, interaction: InteractionOverride = [], isOnPanel: Bool = false) {
        self.kind = kind
        self.interaction = interaction
        self.isOnPanel = isOnPanel
    }
}

public struct ButtonAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    /// A one-point ring inside the edge.
    public let outline: RGBA?
    /// The focus glow outside the edge.
    public let glow: RGBA?
}

public enum ButtonStyle {
    /// How far a filled button moves towards the text colour under the pointer and when pressed.
    public static let hoverShift = 0.08
    public static let pressShift = 0.16

    /// The shift for a pointer state: the press shift while pressed, the hover shift under the pointer.
    static func shift(_ interaction: InteractionOverride) -> Double {
        interaction.contains(.pressed) ? pressShift : interaction.contains(.hovered) ? hoverShift : 0
    }

    public static func resolve(_ state: ButtonState, _ theme: Theme) -> ButtonAppearance {
        let palette = theme.palette
        let interaction = state.interaction
        if interaction.contains(.disabled) {
            // A disabled button keeps its outline shape; a quiet one stays bare.
            let bare = state.kind == .quiet
            return ButtonAppearance(
                fill: bare ? .clear : palette.surface,
                ink: palette.disabled,
                outline: bare ? nil : palette.border,
                glow: nil
            )
        }
        let focused = interaction.contains(.focused)
        let shift = Self.shift(interaction)
        func filled(_ fill: RGBA, _ ink: RGBA) -> ButtonAppearance {
            ButtonAppearance(
                fill: fill.mixed(with: palette.text, amount: shift),
                ink: ink,
                outline: nil,
                glow: focused ? palette.glow : nil
            )
        }
        func plain(rest: RGBA, outline: RGBA?) -> ButtonAppearance {
            let fill =
                interaction.contains(.pressed)
                ? palette.hover.mixed(with: palette.text, amount: hoverShift)
                : interaction.contains(.hovered) ? palette.hover : rest
            return ButtonAppearance(
                fill: fill,
                ink: palette.text,
                outline: focused ? palette.accent : outline,
                glow: focused ? palette.glow : nil
            )
        }
        /// A secondary button on a raised surface, which has the surface's colour around it.
        func raised() -> ButtonAppearance {
            ButtonAppearance(
                fill: palette.button.mixed(with: palette.text, amount: shift),
                ink: palette.text,
                outline: focused ? palette.accent : palette.outline,
                glow: focused ? palette.glow : nil
            )
        }
        return switch state.kind {
        case .primary: filled(palette.accent, palette.onAccent)
        case .destructive: filled(palette.danger, palette.onDanger)
        case .secondary where state.isOnPanel: raised()
        case .secondary: plain(rest: palette.surface, outline: palette.border)
        case .quiet: plain(rest: .clear, outline: nil)
        }
    }
}

/// A push button with a title.
public final class Button: KitControl {
    public enum Kind: Sendable, CaseIterable {
        case primary, secondary, quiet, destructive
    }

    public enum Size: Sendable, CaseIterable {
        case regular, medium, small

        public var height: CGFloat {
            switch self {
            case .regular: Height.control
            case .medium: Height.row
            case .small: Height.barItem
            }
        }

        public var padding: CGFloat {
            switch self {
            case .regular: Space.x14
            case .medium: Space.x12
            case .small: Space.x8
            }
        }

        public var radius: CGFloat {
            switch self {
            case .regular: Radius.control
            case .medium: Radius.tab
            case .small: Radius.item
            }
        }

        public var text: TextStyle {
            switch self {
            case .regular: .bodyStrong
            case .medium: .compactStrong
            case .small: .label
            }
        }
    }

    public var title: String {
        didSet { update() }
    }

    public var kind: Kind {
        didSet { needsDisplay = true }
    }

    public var size: Size {
        didSet { update() }
    }

    /// Set for a button on a raised surface such as a popover.
    public var isOnPanel = false {
        didSet { if isOnPanel != oldValue { needsDisplay = true } }
    }

    private let label = Label()

    public init(_ title: String, kind: Kind = .secondary, size: Size = .regular) {
        self.title = title
        self.kind = kind
        self.size = size
        super.init(frame: .zero)
        label.takesPointer = false
        label.setAccessibilityElement(false)
        addSubview(label)
        update()
    }

    public var state: ButtonState {
        ButtonState(kind: kind, interaction: interaction, isOnPanel: isOnPanel)
    }

    private func update() {
        label.style = size.text
        label.text = title
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: label.textWidth + 2 * size.padding, height: size.height)
    }

    public override func layout() {
        super.layout()
        label.place(
            textX: size.padding,
            width: bounds.width - 2 * size.padding,
            parentHeight: bounds.height,
            centered: true
        )
    }

    public override func refresh() { apply(ButtonStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: ButtonAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = size.radius
        layer?.borderWidth = appearance.outline == nil ? 0 : 1
        layer?.borderColor = appearance.outline?.cgColor
        label.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: size.radius)
    }

    public override func accessibilityLabel() -> String? { title }
}
