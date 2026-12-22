import AppKit

public struct StatusChipState: Hashable, Sendable {
    public var tone: StatusTone
    /// Whether the panel the chip opens is showing.
    public var isOn: Bool
    public var interaction: InteractionOverride

    public init(tone: StatusTone, isOn: Bool = false, interaction: InteractionOverride = []) {
        self.tone = tone
        self.isOn = isOn
        self.interaction = interaction
    }
}

public struct StatusChipAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    public let glow: RGBA?
}

public enum StatusChipStyle {
    public static let height = Height.chip
    public static let padding = Space.x8
    /// Between the icons and before the title.
    public static let gap: CGFloat = 5
    public static let icon: CGFloat = 13
    /// The icons are drawn heavier than in a toolbar, to stay clear at this size.
    public static let iconLineWidth: CGFloat = 2
    public static let radius = Radius.item
    public static let text = TextStyle.captionStrong

    public static func resolve(_ state: StatusChipState, _ theme: Theme) -> StatusChipAppearance {
        let palette = theme.palette
        let rest = StatusToneStyle.resolve(state.tone, theme)
        let interaction = state.interaction
        let glow = interaction.contains(.focused) && !interaction.contains(.disabled) ? palette.glow : nil
        let active = state.isOn || !interaction.isDisjoint(with: [.hovered, .pressed])
        guard active, !interaction.contains(.disabled) else {
            return StatusChipAppearance(fill: rest.fill, ink: rest.ink, glow: glow)
        }
        // A tint grows stronger under the pointer, as a group's chip does; the neutral fill moves
        // towards the text colour, as a filled button does.
        let fill =
            state.tone == .quiet
            ? rest.fill.mixed(with: palette.text, amount: ButtonStyle.hoverShift)
            : rest.fill.withAlpha(PillStyle.hoverAlpha)
        return StatusChipAppearance(fill: fill, ink: rest.ink, glow: glow)
    }
}

/// A chip in the address field that tells what the site asks for or uses, and opens its panel.
public final class StatusChip: KitControl {
    public typealias Tone = StatusTone

    public var icons: [Icon] {
        didSet { if icons != oldValue { rebuild() } }
    }

    public var title: String {
        didSet { if title != oldValue { update() } }
    }

    public var tone: Tone {
        didSet { if tone != oldValue { needsDisplay = true } }
    }

    /// Whether the panel the chip opens is showing.
    public var isOn = false {
        didSet { if isOn != oldValue { needsDisplay = true } }
    }

    private let label = Label(style: StatusChipStyle.text)
    private var glyphs: [IconView] = []

    public init(icons: [Icon], title: String, tone: Tone) {
        self.icons = icons
        self.title = title
        self.tone = tone
        super.init(frame: .zero)
        label.takesPointer = false
        label.setAccessibilityElement(false)
        addSubview(label)
        rebuild()
    }

    public var state: StatusChipState { StatusChipState(tone: tone, isOn: isOn, interaction: interaction) }

    private func rebuild() {
        for glyph in glyphs { glyph.removeFromSuperview() }
        glyphs = icons.map { icon in
            let glyph = IconView(icon, side: StatusChipStyle.icon)
            glyph.lineWidth = StatusChipStyle.iconLineWidth
            addSubview(glyph)
            return glyph
        }
        update()
    }

    private func update() {
        label.text = title
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize {
        let style = StatusChipStyle.self
        let marks = CGFloat(glyphs.count) * (style.icon + style.gap)
        let text = title.isEmpty ? -style.gap : label.textWidth
        return NSSize(width: max(style.height, 2 * style.padding + marks + text), height: style.height)
    }

    public override func layout() {
        super.layout()
        let style = StatusChipStyle.self
        var x = style.padding
        for glyph in glyphs {
            glyph.frame = NSRect(
                x: x,
                y: ((bounds.height - style.icon) / 2).rounded(),
                width: style.icon,
                height: style.icon
            )
            x += style.icon + style.gap
        }
        label.place(textX: x, width: bounds.width - x - style.padding, parentHeight: bounds.height)
    }

    public override func refresh() { apply(StatusChipStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: StatusChipAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = StatusChipStyle.radius
        label.ink = appearance.ink
        for glyph in glyphs { glyph.ink = appearance.ink }
        setGlow(appearance.glow, cornerRadius: StatusChipStyle.radius)
    }

    public override func accessibilityLabel() -> String? { title }
    public override func accessibilityChildren() -> [Any]? { [] }
}
