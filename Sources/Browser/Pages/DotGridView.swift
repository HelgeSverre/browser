import AppKit
import Interface
import Profile
import Workspace

/// One corner's dot grid. It is decoration only: it takes no pointer events and is hidden from
/// assistive technology.
@MainActor
final class DotGridView: NSView {
    let corner: DotGrid.Corner

    init(_ corner: DotGrid.Corner) {
        self.corner = corner
        super.init(frame: NSRect(x: 0, y: 0, width: DotGrid.side, height: DotGrid.side))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let ink = StartPageStyle.dots(interfaceTheme)
        let radius = DotGrid.radius
        for dot in DotGrid.dots(of: corner) {
            let rect = CGRect(
                x: dot.center.x - radius,
                y: dot.center.y - radius,
                width: 2 * radius,
                height: 2 * radius
            )
            guard rect.intersects(dirtyRect) else { continue }
            context.setFillColor(ink.withAlpha(ink.alpha * dot.opacity).cgColor)
            context.fillEllipse(in: rect)
        }
    }
}
