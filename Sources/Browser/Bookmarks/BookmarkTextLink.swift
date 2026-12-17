import AppKit
import Interface
import Profile

/// The action of the empty bar: underlined text that is pressed like a button.
@MainActor
final class BookmarkTextLink: NSView {
    let title: String
    var onPress: () -> Void = {}
    private let label = NSTextField(labelWithString: "")
    private var tracking: NSTrackingArea?
    private var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }
    private var isPressed = false {
        didSet { if isPressed != oldValue { needsDisplay = true } }
    }

    init(_ title: String) {
        self.title = title
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(label)
    }

    required init?(coder: NSCoder) { nil }

    private var text: NSAttributedString {
        NSAttributedString(
            string: title,
            attributes: [
                .font: TextStyle.label.font,
                .foregroundColor: interfaceTheme.palette.text.nsColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ]
        )
    }

    var fittingWidth: CGFloat { ceil(text.size().width) + 2 * ItemButtonStyle.padding }

    override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func updateLayer() {
        label.attributedStringValue = text
        layer?.cornerRadius = ItemButtonStyle.radius
        layer?.backgroundColor = (isHovered || isPressed ? interfaceTheme.palette.hover : .clear).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let size = text.size()
        // A text field's cell insets its text by two points.
        label.frame = NSRect(
            x: ItemButtonStyle.padding - 2,
            y: ((bounds.height - ceil(size.height)) / 2).rounded(),
            width: ceil(size.width) + 4,
            height: ceil(size.height)
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { isPressed = true }

    override func mouseDragged(with event: NSEvent) {
        isPressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        onPress()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { title }
    override func isAccessibilityEnabled() -> Bool { true }
    // The link speaks for its text, whose cell would otherwise be met below it.
    override func accessibilityChildren() -> [Any]? { [] }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }
}
