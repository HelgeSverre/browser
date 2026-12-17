import AppKit

public struct CardAppearance: Hashable, Sendable {
    public let fill, outline: RGBA
}

public enum CardStyle {
    public static let radius = Radius.card

    public static func resolve(_ theme: Theme) -> CardAppearance {
        CardAppearance(fill: theme.palette.card, outline: theme.palette.border)
    }
}

/// A rounded sheet that stacks rows from the top with a rule between them.
public final class Card: KitView, HeightForWidth {
    public var rows: [NSView] {
        didSet {
            for row in oldValue { row.removeFromSuperview() }
            rebuild()
        }
    }

    private var rules: [Separator] = []

    public init(rows: [NSView] = []) {
        self.rows = rows
        super.init(frame: .zero)
        rebuild()
    }

    /// What the card holds, read by assistive technology.
    public var label: String?

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .group }
    public override func accessibilityLabel() -> String? { label }
    /// The rows from top to bottom. The rules between them are decoration.
    public override func accessibilityChildren() -> [Any]? { rows }

    private func rebuild() {
        for rule in rules { rule.removeFromSuperview() }
        for row in rows { addSubview(row) }
        rules = rows.dropFirst().map { _ in
            let rule = Separator()
            addSubview(rule)
            return rule
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func height(of row: NSView, width: CGFloat) -> CGFloat {
        (row as? HeightForWidth)?.height(forWidth: width) ?? row.fittingSize.height
    }

    public func height(forWidth width: CGFloat) -> CGFloat {
        rows.reduce(0) { $0 + height(of: $1, width: width) } + CGFloat(rules.count) * SeparatorStyle.thickness
    }

    public override var intrinsicContentSize: NSSize {
        let width = rows.map(\.fittingSize.width).max() ?? 0
        return NSSize(width: width, height: height(forWidth: width))
    }

    public override func layout() {
        super.layout()
        var top = bounds.height
        for (index, row) in rows.enumerated() {
            if index > 0 {
                top -= SeparatorStyle.thickness
                rules[index - 1].frame = NSRect(
                    x: 0,
                    y: top,
                    width: bounds.width,
                    height: SeparatorStyle.thickness
                )
            }
            let height = height(of: row, width: bounds.width)
            top -= height
            row.frame = NSRect(x: 0, y: top, width: bounds.width, height: height)
        }
    }

    public override func refresh() { apply(CardStyle.resolve(interfaceTheme)) }

    public func apply(_ appearance: CardAppearance) {
        layer?.backgroundColor = appearance.fill.cgColor
        layer?.cornerRadius = CardStyle.radius
        layer?.borderWidth = 1
        layer?.borderColor = appearance.outline.cgColor
    }
}
