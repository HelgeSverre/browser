import AppKit

/// The text of a tooltip: the name of an action, and its shortcut when it has one. It is the content
/// of a tooltip `PanelSurface`. Each line of the text is a line of the tooltip; the shortcut follows
/// the first.
public final class TooltipView: KitView {
    public var text: String {
        didSet { update() }
    }

    public var shortcut: String? {
        didSet { update() }
    }

    private var labels: [Label] = []

    public init(_ text: String, shortcut: String? = nil) {
        self.text = text
        self.shortcut = shortcut
        super.init(frame: .zero)
        update()
    }

    /// The text as it is read: the help, then the shortcut.
    private var spokenText: String { shortcut.map { "\(text)  \($0)" } ?? text }

    private func update() {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while labels.count < lines.count {
            let label = Label(style: TooltipStyle.text)
            label.takesPointer = false
            label.setAccessibilityElement(false)
            addSubview(label)
            labels.append(label)
        }
        while labels.count > lines.count { labels.removeLast().removeFromSuperview() }
        for (index, line) in lines.enumerated() {
            labels[index].text = index == 0 ? shortcut.map { "\(line)  \($0)" } ?? line : line
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    private var lineHeight: CGFloat { labels.first?.fittingSize.height ?? TooltipStyle.text.lineHeight }

    public override var intrinsicContentSize: NSSize {
        let widest = labels.map(\.textWidth).max() ?? 0
        return NSSize(
            width: min(TooltipStyle.maximumWidth, widest + 2 * TooltipStyle.paddingX),
            height: CGFloat(labels.count) * lineHeight + 2 * TooltipStyle.paddingY
        )
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // The tooltip is one piece of help text; the labels inside it are not read a second time.
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    public override func accessibilityLabel() -> String? { spokenText }
    public override func accessibilityValue() -> Any? { spokenText }

    public override func layout() {
        super.layout()
        let height = lineHeight
        for (index, label) in labels.enumerated() {
            label.place(
                textX: TooltipStyle.paddingX,
                width: bounds.width - 2 * TooltipStyle.paddingX,
                parentHeight: height
            )
            label.frame.origin.y += bounds.height - TooltipStyle.paddingY - CGFloat(index + 1) * height
        }
    }

    public override func refresh() {
        let ink = TooltipStyle.resolve(interfaceTheme)
        for label in labels { label.ink = ink }
    }
}
