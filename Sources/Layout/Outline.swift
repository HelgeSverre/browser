import Foundation
import Graphics

extension Box {
    /// The display list strokes inward from the supplied path. An outline's
    /// outer edge includes both its width and its distance from the border.
    func paintOutline(
        in shapes: [CGRect],
        scale: Double,
        viewport: CGRect,
        commands: inout [DrawCommand]
    ) {
        let width = borderWidth("outline", scale: scale)
        guard width > 0 else { return }
        let ink = parseColor(self["outline-color"]) ?? color
        guard ink.w > 0 else { return }
        let offset = lengths.resolve(self["outline-offset"], basis: frame.width) ?? 0
        let radius = value("border-radius", frame.width) ?? 0
        for shape in shapes where !shape.isEmpty {
            // Negative offsets can collapse the inner edge, but the stroke
            // itself still has its full width on both sides.
            let dx = width + max(offset, -shape.width / 2)
            let dy = width + max(offset, -shape.height / 2)
            let outer = shape.insetBy(dx: -dx, dy: -dy).snapped(to: scale)
            guard outer.intersects(viewport) else { continue }
            let corner = radius == 0 ? 0 : max(0, min(radius + dx, min(outer.width, outer.height) / 2))
            commands.append(.stroke(outer, ink, width: width, radius: corner))
        }
    }
}
