import AppKit
import Interface
import Profile

/// Stands in for an internal page that is not built yet: the page colour and the page's title.
@MainActor
final class PlaceholderPage: NSView {
    private let title: Label

    init(title: String, identifier: String) {
        self.title = Label(title, style: .title, tone: .secondary)
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(self.title)
        setAccessibilityIdentifier(identifier)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = interfaceTheme.palette.page.cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let size = title.fittingSize
        let width = min(size.width, bounds.width)
        title.frame = NSRect(
            x: ((bounds.width - width) / 2).rounded(),
            y: ((bounds.height - size.height) / 2).rounded(),
            width: width,
            height: size.height
        )
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { title.text }
}
