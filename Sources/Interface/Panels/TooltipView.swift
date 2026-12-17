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
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if let shortcut { lines[0] += "  \(shortcut)" }
        lines = lines.flatMap(Self.wrap)
        while labels.count < lines.count {
            let label = Label(style: TooltipStyle.text)
            label.takesPointer = false
            label.setAccessibilityElement(false)
            addSubview(label)
            labels.append(label)
        }
        while labels.count > lines.count { labels.removeLast().removeFromSuperview() }
        for (label, line) in zip(labels, lines) { label.text = line }
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    private static let attributes = Label(style: TooltipStyle.text).textAttributes

    /// Breaks a line wider than a tooltip grows into rows, between words where it can.
    private static func wrap(_ line: String) -> [String] {
        let storage = NSTextStorage(string: line, attributes: attributes)
        let layout = NSLayoutManager()
        // A label rounds the width of its text up, so a row is kept a point inside the room.
        let room = TooltipStyle.maximumWidth - 2 * TooltipStyle.paddingX - 1
        let container = NSTextContainer(size: NSSize(width: room, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var rows: [String] = []
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) {
            _,
            _,
            _,
            glyphs,
            _ in
            let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let row = (storage.string as NSString).substring(with: characters)
            rows.append(row.trimmingCharacters(in: .whitespaces))
        }
        return rows.isEmpty ? [line] : rows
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
