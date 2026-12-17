import AppKit

public struct EmptyStateAppearance: Hashable, Sendable {
    /// The dashed line around the block.
    public let outline: RGBA
    public let ink, message: RGBA
}

public enum EmptyStateStyle {
    public static let paddingX = Space.x24
    public static let paddingY: CGFloat = 32
    public static let gap = Space.x8
    /// Space between the message and the button.
    public static let actionGap = Space.x16
    public static let radius = Radius.card
    /// The widest the message may be before it wraps.
    public static let messageWidth: CGFloat = 340
    public static let titleSize: CGFloat = 14
    public static let messageText = TextStyle.compact
    /// Lengths of the dashes and the spaces between them.
    public static let dash: [CGFloat] = [3, 3]

    public static func resolve(_ theme: Theme) -> EmptyStateAppearance {
        let palette = theme.palette
        return EmptyStateAppearance(outline: palette.border, ink: palette.text, message: palette.text2)
    }
}

/// What a section shows when it has nothing to list: a title, a sentence that says how to fill it
/// and, when there is a way to do that at once, a button.
public final class EmptyState: KitView, HeightForWidth {
    public var title: String {
        didSet { update() }
    }

    public var message: String {
        didSet { update() }
    }

    /// The button under the message, when the state was made with an action.
    public let button: Button?

    /// Called when the button is pressed.
    public var onAction: (() -> Void)?

    private let border = DashedBorder()
    private let titleLabel = Label()
    private let messageLabel = WrappedLabel(style: EmptyStateStyle.messageText, alignment: .center)

    public init(title: String, message: String, action: String? = nil) {
        self.title = title
        self.message = message
        button = action.map { Button($0) }
        super.init(frame: .zero)
        titleLabel.fontOverride = .systemFont(ofSize: EmptyStateStyle.titleSize, weight: .semibold)
        addSubview(border)
        addSubview(titleLabel)
        addSubview(messageLabel)
        if let button {
            button.onPress = { [weak self] in self?.onAction?() }
            addSubview(button)
        }
        titleLabel.setAccessibilityElement(false)
        messageLabel.setAccessibilityElement(false)
        update()
    }

    // The block is a group named by its title, with the message as its help and the button as its child.
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .group }
    public override func accessibilityLabel() -> String? { title }
    public override func accessibilityHelp() -> String? { message }
    public override func accessibilityChildren() -> [Any]? { button.map { [$0] } ?? [] }

    private func update() {
        titleLabel.text = title
        messageLabel.text = message
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func messageSize(width: CGFloat) -> NSSize {
        let room = min(EmptyStateStyle.messageWidth, max(0, width - 2 * EmptyStateStyle.paddingX))
        return messageLabel.size(forWidth: room + 2 * Label.inset)
    }

    /// The height the block needs at a width, with the message wrapped.
    public func height(forWidth width: CGFloat) -> CGFloat {
        let style = EmptyStateStyle.self
        var height = 2 * style.paddingY + titleLabel.fittingSize.height + style.gap
        height += messageSize(width: width).height
        if let button { height += style.actionGap + button.fittingSize.height }
        return height
    }

    public override var intrinsicContentSize: NSSize {
        let width = EmptyStateStyle.messageWidth + 2 * EmptyStateStyle.paddingX
        return NSSize(width: width, height: height(forWidth: width))
    }

    public override func layout() {
        super.layout()
        let style = EmptyStateStyle.self
        border.frame = bounds
        var top = bounds.height - style.paddingY
        func center(_ size: NSSize) -> NSRect {
            top -= size.height
            return NSRect(
                x: ((bounds.width - size.width) / 2).rounded(),
                y: top,
                width: size.width,
                height: size.height
            )
        }
        let titleSize = titleLabel.fittingSize
        titleLabel.frame = center(
            NSSize(width: min(titleSize.width, bounds.width - 2 * style.paddingX), height: titleSize.height)
        )
        top -= style.gap
        messageLabel.frame = center(messageSize(width: bounds.width))
        if let button {
            top -= style.actionGap
            button.frame = center(button.fittingSize)
        }
    }

    public override func refresh() { apply(EmptyStateStyle.resolve(interfaceTheme)) }

    public func apply(_ appearance: EmptyStateAppearance) {
        border.stroke = appearance.outline
        titleLabel.ink = appearance.ink
        messageLabel.ink = appearance.message
    }

    /// A dashed rounded line just inside the bounds. It has no subviews, so it owns its sublayer.
    private final class DashedBorder: NSView {
        var stroke: RGBA? {
            didSet { shape.strokeColor = stroke?.cgColor }
        }

        private let shape = CAShapeLayer()

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            shape.fillColor = nil
            shape.lineWidth = 1
            shape.lineDashPattern = EmptyStateStyle.dash.map { NSNumber(value: Double($0)) }
            layer?.addSublayer(shape)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shape.frame = bounds
            let radius = min(EmptyStateStyle.radius, bounds.width / 2, bounds.height / 2)
            shape.path = CGPath(
                roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                cornerWidth: max(0, radius - 0.5),
                cornerHeight: max(0, radius - 0.5),
                transform: nil
            )
            CATransaction.commit()
        }
    }
}
