import AppKit
import Interface

/// The foot of the request list: how many requests, how much they carried and how long the page took.
/// To assistive technology it is one text.
@MainActor
final class NetworkTotalsView: KitView {
    static let paddingX = Space.x12
    static let paddingY: CGFloat = 5
    static let gap = Space.x16
    static let lineGap = Space.x4
    static let text = TextStyle.caption

    var totals = NetworkList.Totals(parts: []) {
        didSet { if totals != oldValue { rebuild() } }
    }

    private var labels: [Label] = []
    private let rule = PaletteFill { $0.border }

    init() {
        super.init(frame: .zero)
        addSubview(rule)
    }

    required init?(coder: NSCoder) { nil }

    private func rebuild() {
        for label in labels { label.removeFromSuperview() }
        labels = totals.parts.map { part in
            let label = Label(part.text, style: Self.text)
            label.setAccessibilityElement(false)
            addSubview(label)
            return label
        }
        needsLayout = true
        needsDisplay = true
    }

    private var lineHeight: CGFloat { ceil(Self.text.lineHeight) }

    private func flow(in width: CGFloat) -> (frames: [CGRect], height: CGFloat) {
        FlowLayout.frames(
            widths: labels.map(\.textWidth),
            in: max(0, width - 2 * Self.paddingX),
            itemHeight: lineHeight,
            gap: Self.gap,
            lineGap: Self.lineGap
        )
    }

    /// The height of the foot at a width: its rule, its lines and the space around them.
    func height(forWidth width: CGFloat) -> CGFloat {
        1 + 2 * Self.paddingY + max(lineHeight, flow(in: width).height)
    }

    override func layout() {
        super.layout()
        rule.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        for (label, frame) in zip(labels, flow(in: bounds.width).frames) {
            let size = label.fittingSize
            label.frame = NSRect(
                x: Self.paddingX + frame.minX - Label.inset,
                y: 1 + Self.paddingY + frame.minY + ((frame.height - size.height) / 2).rounded(.down),
                width: min(size.width, max(0, bounds.width - Self.paddingX - frame.minX)),
                height: size.height
            )
        }
    }

    override var isFlipped: Bool { true }

    override func refresh() {
        let palette = interfaceTheme.palette
        for (label, part) in zip(labels, totals.parts) {
            label.ink =
                switch part.tone {
                case .plain: palette.text2
                case .error: palette.error
                case .warning: palette.warning
                }
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "Totals" }
    override func accessibilityValue() -> Any? { totals.text }
    override func accessibilityChildren() -> [Any]? { [] }
}
