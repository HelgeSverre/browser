import AppKit
import Interface

/// A filled rectangle whose colours follow the theme. The gallery uses it for backdrops and samples.
final class Swatch: NSView {
    private let fill: (Theme) -> RGBA
    private let ring: ((Theme) -> RGBA)?
    private let radius: CGFloat

    init(radius: CGFloat = 0, ring: ((Theme) -> RGBA)? = nil, fill: @escaping (Theme) -> RGBA) {
        self.fill = fill
        self.ring = ring
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let theme = interfaceTheme
        layer?.backgroundColor = fill(theme).cgColor
        layer?.cornerRadius = radius
        layer?.borderWidth = ring == nil ? 0 : 1
        layer?.borderColor = ring?(theme).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
