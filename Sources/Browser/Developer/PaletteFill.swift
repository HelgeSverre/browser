import AppKit
import Interface

/// A filled rectangle in one colour of the palette: a rule, an edge or a bar's backdrop.
@MainActor
final class PaletteFill: KitView {
    private let color: (Palette) -> RGBA

    init(_ color: @escaping (Palette) -> RGBA) {
        self.color = color
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    override func refresh() { layer?.backgroundColor = color(interfaceTheme.palette).cgColor }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
