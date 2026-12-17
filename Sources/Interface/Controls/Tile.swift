import AppKit

public struct TileAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    public let glow: RGBA?
}

public enum TileStyle {
    public static let height = Height.tile
    /// Width of a tile that has not been given one: a quarter of a 560 point grid with gaps of 12.
    public static let width: CGFloat = 131
    public static let radius = Radius.card
    public static let mark: CGFloat = 32
    public static let gap = Space.x8
    public static let padding = Space.x8
    public static let text = TextStyle.label

    public static func resolve(_ interaction: InteractionOverride, _ theme: Theme) -> TileAppearance {
        let palette = theme.palette
        if interaction.contains(.disabled) {
            return TileAppearance(fill: palette.tile, ink: palette.disabled, glow: nil)
        }
        let glow = interaction.contains(.focused) ? palette.glow : nil
        if interaction.contains(.pressed) {
            return TileAppearance(
                fill: palette.hover.mixed(with: palette.text, amount: ButtonStyle.hoverShift),
                ink: palette.text,
                glow: glow
            )
        }
        if interaction.contains(.hovered) {
            return TileAppearance(fill: palette.hover, ink: palette.text, glow: glow)
        }
        return TileAppearance(fill: palette.tile, ink: palette.text2, glow: glow)
    }
}

/// A large button with a mark over a title, for a grid of places to go.
public final class Tile: KitControl {
    public var title: String {
        didSet { update() }
    }

    public var leading: Leading {
        didSet { update() }
    }

    private let label = Label(style: TileStyle.text)
    private let slot = LeadingSlot(side: TileStyle.mark, tile: .large)

    public init(_ title: String, leading: Leading) {
        self.title = title
        self.leading = leading
        super.init(frame: .zero)
        label.takesPointer = false
        label.setAccessibilityElement(false)
        addSubview(slot)
        addSubview(label)
        update()
    }

    private func update() {
        label.text = title
        slot.leading = leading
        slot.isHidden = !slot.isOccupied
        needsLayout = true
        needsDisplay = true
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: TileStyle.width, height: TileStyle.height)
    }

    public override func layout() {
        super.layout()
        let style = TileStyle.self
        let textHeight = label.fittingSize.height
        let block = style.mark + style.gap + textHeight
        let top = ((bounds.height + block) / 2).rounded()
        slot.frame = NSRect(
            x: ((bounds.width - style.mark) / 2).rounded(),
            y: top - style.mark,
            width: style.mark,
            height: style.mark
        )
        let available = max(0, bounds.width - 2 * style.padding)
        let width = min(label.textWidth, available)
        label.frame = NSRect(
            x: ((bounds.width - width) / 2).rounded() - Label.inset,
            y: top - block,
            width: width + 2 * Label.inset,
            height: textHeight
        )
    }

    public override func refresh() { apply(TileStyle.resolve(interaction, interfaceTheme)) }

    public func apply(_ appearance: TileAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = TileStyle.radius
        label.ink = appearance.ink
        slot.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: TileStyle.radius)
    }

    public override func accessibilityLabel() -> String? { title }
}
