import AppKit

/// Width of the glow drawn outside a focused control.
public let focusGlowWidth: CGFloat = 3

/// The ring of a focus glow. It takes no pointer events and is not an accessibility element.
final class GlowView: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
