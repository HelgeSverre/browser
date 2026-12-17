import AppKit

public enum SectionHeaderStyle {
    public static let text = TextStyle.labelStrong
    /// Height of a header that carries an accessory.
    public static let accessoryHeight = Height.chip

    public static func resolve(_ theme: Theme) -> RGBA { theme.palette.text3 }
}

/// The small heading over a section, with an optional control at its end.
public final class SectionHeader: KitView {
    public var title: String {
        didSet {
            label.text = title
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    /// A control at the end of the header, such as an icon button that adds to the section.
    public var accessory: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let accessory { addSubview(accessory) }
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    private let label = Label(style: SectionHeaderStyle.text)

    public init(_ title: String, accessory: NSView? = nil) {
        self.title = title
        self.accessory = accessory
        super.init(frame: .zero)
        label.text = title
        addSubview(label)
        if let accessory { addSubview(accessory) }
        label.setAccessibilityElement(false)
    }

    // The header is the heading text; its control stays a separate element after it.
    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    public override func accessibilityLabel() -> String? { title }
    public override func accessibilityValue() -> Any? { title }
    public override func accessibilityChildren() -> [Any]? {
        accessory.map { NSAccessibility.unignoredChildren(from: [$0]) } ?? []
    }

    public override var intrinsicContentSize: NSSize {
        let text = label.fittingSize
        guard let accessory else { return NSSize(width: label.textWidth, height: text.height) }
        let size = accessory.fittingSize
        return NSSize(
            width: label.textWidth + Space.x8 + size.width,
            height: max(text.height, size.height, SectionHeaderStyle.accessoryHeight)
        )
    }

    public override func layout() {
        super.layout()
        var end = bounds.width
        if let accessory {
            let size = accessory.fittingSize
            accessory.frame = NSRect(
                x: bounds.width - size.width,
                y: ((bounds.height - size.height) / 2).rounded(),
                width: size.width,
                height: size.height
            )
            end = accessory.frame.minX - Space.x8
        }
        label.place(textX: 0, width: end, parentHeight: bounds.height)
    }

    public override func refresh() { label.ink = SectionHeaderStyle.resolve(interfaceTheme) }
}
