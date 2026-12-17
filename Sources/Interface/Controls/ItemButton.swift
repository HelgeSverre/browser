import AppKit

public struct ItemButtonState: Hashable, Sendable {
    /// Whether the item's own list is showing, as for an open folder.
    public var isOpen: Bool
    public var interaction: InteractionOverride

    public init(isOpen: Bool = false, interaction: InteractionOverride = []) {
        self.isOpen = isOpen
        self.interaction = interaction
    }
}

public struct ItemButtonAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
    public let glow: RGBA?
}

public enum ItemButtonStyle {
    public static let height = Height.barItem
    public static let padding = Space.x8
    public static let gap = Space.x6
    public static let radius = Radius.item
    public static let leading: CGFloat = 14
    public static let text = TextStyle.label

    public static func resolve(_ state: ItemButtonState, _ theme: Theme) -> ItemButtonAppearance {
        let palette = theme.palette
        let interaction = state.interaction
        if interaction.contains(.disabled) {
            return ItemButtonAppearance(fill: .clear, ink: palette.disabled, glow: nil)
        }
        let glow = interaction.contains(.focused) ? palette.glow : nil
        if interaction.contains(.pressed) {
            return ItemButtonAppearance(
                fill: palette.hover.mixed(with: palette.text, amount: ButtonStyle.hoverShift),
                ink: palette.text,
                glow: glow
            )
        }
        if state.isOpen || interaction.contains(.hovered) {
            return ItemButtonAppearance(fill: palette.hover, ink: palette.text, glow: glow)
        }
        return ItemButtonAppearance(fill: .clear, ink: palette.text2, glow: glow)
    }
}

/// A compact item in a bar: a leading mark and a title.
public final class ItemButton: KitControl {
    public var title: String {
        didSet { update() }
    }

    public var leading: Leading {
        didSet { update() }
    }

    public var isOpen = false {
        didSet { needsDisplay = true }
    }

    private let label = Label(style: ItemButtonStyle.text)
    private let slot = LeadingSlot(side: ItemButtonStyle.leading, tile: .small)

    public init(_ title: String, leading: Leading = .none) {
        self.title = title
        self.leading = leading
        super.init(frame: .zero)
        label.takesPointer = false
        label.setAccessibilityElement(false)
        addSubview(slot)
        addSubview(label)
        update()
    }

    public var state: ItemButtonState { ItemButtonState(isOpen: isOpen, interaction: interaction) }

    private func update() {
        label.text = title
        slot.leading = leading
        slot.isHidden = !slot.isOccupied
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    private var textX: CGFloat {
        ItemButtonStyle.padding + (slot.isOccupied ? ItemButtonStyle.leading + ItemButtonStyle.gap : 0)
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: textX + label.textWidth + ItemButtonStyle.padding, height: ItemButtonStyle.height)
    }

    public override func layout() {
        super.layout()
        slot.frame = NSRect(
            x: ItemButtonStyle.padding,
            y: ((bounds.height - slot.side) / 2).rounded(),
            width: slot.side,
            height: slot.side
        )
        label.place(
            textX: textX,
            width: bounds.width - textX - ItemButtonStyle.padding,
            parentHeight: bounds.height
        )
    }

    public override func refresh() { apply(ItemButtonStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: ItemButtonAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = ItemButtonStyle.radius
        label.ink = appearance.ink
        slot.ink = appearance.ink
        setGlow(appearance.glow, cornerRadius: ItemButtonStyle.radius)
    }

    public override func accessibilityLabel() -> String? { title }
}
