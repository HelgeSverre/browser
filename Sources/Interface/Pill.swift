import AppKit

public struct PillState: Hashable, Sendable {
    public var hue: Hue
    public var variant: Pill.Variant
    public var interaction: InteractionOverride

    public init(hue: Hue, variant: Pill.Variant = .tinted, interaction: InteractionOverride = []) {
        self.hue = hue
        self.variant = variant
        self.interaction = interaction
    }
}

public struct PillAppearance: Hashable, Sendable {
    public let fill, ink: RGBA
}

public enum PillStyle {
    public static let height = Height.chip
    public static let padding = Space.x8
    public static let radius = Radius.item
    public static let text = TextStyle.captionStrong
    /// Alpha of the tint under the pointer, between the resting tint and the line.
    public static let hoverAlpha = Double(0x45) / 255

    public static func resolve(_ state: PillState, _ theme: Theme) -> PillAppearance {
        let colors = theme.hue(state.hue)
        let active = !state.interaction.isDisjoint(with: [.hovered, .pressed])
        switch state.variant {
        case .tinted:
            return PillAppearance(
                fill: active ? colors.solid.withAlpha(hoverAlpha) : colors.tint,
                ink: colors.ink
            )
        case .solid:
            return PillAppearance(
                fill: active
                    ? colors.solid.mixed(with: theme.palette.text, amount: ButtonStyle.hoverShift)
                    : colors.solid,
                ink: theme.palette.onAccent
            )
        }
    }
}

/// A small coloured chip with a name, and a count when the things it names are folded away.
public final class Pill: InteractiveView {
    public enum Variant: Sendable, CaseIterable {
        /// A tint of the hue behind text in the hue's ink.
        case tinted
        /// The hue itself, for a colour choice.
        case solid
    }

    public var title: String {
        didSet { update() }
    }

    public var hue: Hue {
        didSet { needsDisplay = true }
    }

    /// Shown after the title in the same style.
    public var count: Int? {
        didSet { update() }
    }

    public var variant: Variant {
        didSet { needsDisplay = true }
    }

    public var onPress: (() -> Void)?

    private let label = Label(style: PillStyle.text)

    public init(_ title: String, hue: Hue, count: Int? = nil, variant: Variant = .tinted) {
        self.title = title
        self.hue = hue
        self.count = count
        self.variant = variant
        super.init(frame: .zero)
        label.takesPointer = false
        label.setAccessibilityElement(false)
        addSubview(label)
        update()
    }

    public var state: PillState { PillState(hue: hue, variant: variant, interaction: interaction) }

    private func update() {
        label.text = count.map { "\(title)  \($0)" } ?? title
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: label.textWidth + 2 * PillStyle.padding, height: PillStyle.height)
    }

    public override func layout() {
        super.layout()
        label.place(
            textX: PillStyle.padding,
            width: bounds.width - 2 * PillStyle.padding,
            parentHeight: bounds.height
        )
    }

    public override func refresh() { apply(PillStyle.resolve(state, interfaceTheme)) }

    public func apply(_ appearance: PillAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = PillStyle.radius
        label.ink = appearance.ink
    }

    override func pressed(at point: NSPoint) { onPress?() }

    public override func accessibilityRole() -> NSAccessibility.Role? { .button }
    public override func accessibilityLabel() -> String? { count.map { "\(title), \($0)" } ?? title }

    public override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}

public struct GroupLineAppearance: Hashable, Sendable {
    public let fill: RGBA
}

public enum GroupLineStyle {
    public static let thickness: CGFloat = 2

    public static func resolve(_ hue: Hue, _ theme: Theme) -> GroupLineAppearance {
        GroupLineAppearance(fill: theme.hue(hue).line)
    }
}

/// The line drawn under a run of items that belong together.
public final class GroupLine: KitView {
    public var hue: Hue {
        didSet { needsDisplay = true }
    }

    public init(hue: Hue) {
        self.hue = hue
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: GroupLineStyle.thickness)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
    public override func refresh() { apply(GroupLineStyle.resolve(hue, interfaceTheme)) }

    public func apply(_ appearance: GroupLineAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
    }
}
