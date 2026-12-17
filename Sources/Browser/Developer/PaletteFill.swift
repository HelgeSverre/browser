import AppKit
import Interface

/// A filled rectangle in one colour of the palette: a rule, an edge or a bar's backdrop.
@MainActor
final class PaletteFill: NSView {
    private let color: (Palette) -> RGBA

    init(_ color: @escaping (Palette) -> RGBA) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = color(interfaceTheme.palette).cgColor }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
