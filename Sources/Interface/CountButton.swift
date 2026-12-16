import AppKit

public struct CountButtonState: Hashable, Sendable {
    /// Whether the thing the button toggles is showing.
    public var isOn: Bool
    public var interaction: InteractionOverride

    public init(isOn: Bool = false, interaction: InteractionOverride = []) {
        self.isOn = isOn
        self.interaction = interaction
    }
}

public struct CountButtonAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    /// A one-point ring inside the edge.
    public let outline: RGBA?
    /// The focus glow outside the edge.
    public let glow: RGBA?
}

public enum CountButtonStyle {
    public static let height = Height.row
    public static let padding = Space.x8
    public static let gap = Space.x6
    public static let radius = Radius.tab
    public static let icon: CGFloat = 16
    public static let text = TextStyle.captionStrong

    public static func resolve(_ state: CountButtonState, _ theme: Theme) -> CountButtonAppearance {
        let palette = theme.palette
        let interaction = state.interaction
        if interaction.contains(.disabled) {
            return CountButtonAppearance(fill: .clear, ink: palette.disabled, outline: nil, glow: nil)
        }
        let glow = interaction.contains(.focused) ? palette.glow : nil
        if state.isOn {
            return CountButtonAppearance(
                fill: palette.surface,
                ink: palette.text,
                outline: palette.border,
                glow: glow
            )
        }
        if interaction.contains(.pressed) {
            return CountButtonAppearance(
                fill: palette.hover.mixed(with: palette.text, amount: ButtonStyle.hoverShift),
                ink: palette.text,
                outline: nil,
                glow: glow
            )
        }
        if interaction.contains(.hovered) {
            return CountButtonAppearance(fill: palette.hover, ink: palette.text, outline: nil, glow: glow)
        }
        return CountButtonAppearance(fill: .clear, ink: palette.text2, outline: nil, glow: glow)
    }
}

/// A button that shows an icon and, after it, how many errors and warnings there are. It looks
/// pressed while the thing it toggles is showing. A count of zero is not shown.
public final class CountButton: KitControl {
    public var icon: Icon {
        didSet { glyph.icon = icon }
    }

    /// The name of the action, read by assistive technology and shown in the tooltip.
    public var label: String {
        didSet { if label != oldValue { tooltip.contentChanged(of: self) } }
    }

    public var errors = 0 {
        didSet { if errors != oldValue { update() } }
    }

    public var warnings = 0 {
        didSet { if warnings != oldValue { update() } }
    }

    public var isOn = false {
        didSet { if isOn != oldValue { needsDisplay = true } }
    }

    private let glyph: IconView
    private let errorCount = Label(style: CountButtonStyle.text)
    private let warningCount = Label(style: CountButtonStyle.text)

    public init(_ icon: Icon, label: String, help: String? = nil, shortcut: String? = nil) {
        self.icon = icon
        self.label = label
        glyph = IconView(icon, side: CountButtonStyle.icon)
        super.init(frame: .zero)
        addSubview(glyph)
        for count in [errorCount, warningCount] {
            count.takesPointer = false
            count.setAccessibilityElement(false)
            addSubview(count)
        }
        self.help = help
        self.shortcut = shortcut
        update()
    }

    public var state: CountButtonState { CountButtonState(isOn: isOn, interaction: interaction) }

    override var tooltipText: String? { help ?? label }

    private var shownCounts: [Label] { [errorCount, warningCount].filter { !$0.isHidden } }

    private func update() {
        errorCount.text = "\(errors)"
        errorCount.isHidden = errors <= 0
        warningCount.text = "\(warnings)"
        warningCount.isHidden = warnings <= 0
        invalidateIntrinsicContentSize()
        // The bar that holds the button places it by its width.
        superview?.needsLayout = true
        needsLayout = true
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize {
        let style = CountButtonStyle.self
        let counts = shownCounts.reduce(0) { $0 + style.gap + $1.textWidth }
        return NSSize(width: 2 * style.padding + style.icon + counts, height: style.height)
    }

    public override func layout() {
        super.layout()
        let style = CountButtonStyle.self
        glyph.frame = NSRect(
            x: style.padding,
            y: ((bounds.height - style.icon) / 2).rounded(),
            width: style.icon,
            height: style.icon
        )
        var x = glyph.frame.maxX
        for count in shownCounts {
            x += style.gap
            count.place(textX: x, width: count.textWidth, parentHeight: bounds.height)
            x += count.textWidth
        }
    }

    public override func refresh() { apply(CountButtonStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: CountButtonAppearance) {
        let palette = interfaceTheme.palette
        let isDisabled = interaction.contains(.disabled)
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = CountButtonStyle.radius
        layer?.borderWidth = appearance.outline == nil ? 0 : 1
        layer?.borderColor = appearance.outline?.cgColor
        glyph.ink = appearance.ink
        errorCount.ink = isDisabled ? appearance.ink : palette.error
        warningCount.ink = isDisabled ? appearance.ink : palette.warning
        setGlow(appearance.glow, cornerRadius: CountButtonStyle.radius)
    }

    public override func accessibilityLabel() -> String? { label }
    public override func accessibilityValue() -> Any? { isOn ? 1 : 0 }
    public override func accessibilityChildren() -> [Any]? { [] }
}
