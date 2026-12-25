import CSS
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
        let style = self["outline-style"].lowercased()
        guard style != "none", style != "hidden" else { return }
        let ink = resolvedColor("outline-color") ?? color
        guard ink.w > 0 else { return }
        let offset = lengths.resolve(self["outline-offset"], basis: frame.width) ?? 0
        for shape in shapes where !shape.isEmpty {
            // Negative offsets can collapse the inner edge, but the stroke
            // itself still has its full width on both sides.
            let dx = width + max(offset, -shape.width / 2)
            let dy = width + max(offset, -shape.height / 2)
            let outer = shape.insetBy(dx: -dx, dy: -dy).snapped(to: scale)
            guard outer.intersects(viewport) else { continue }
            let corner = cornerRadii(in: shape.size).inset(from: shape, to: outer)
            if style == "auto" {
                let halo = max(1, (width / 2).rounded())
                let haloOuter = outer.insetBy(dx: -halo, dy: -halo)
                let haloRadii = corner.inset(from: outer, to: haloOuter)
                commands.append(
                    .stroke(
                        haloOuter,
                        Color(ink.x, ink.y, ink.z, ink.w * 0.35),
                        width: halo,
                        radii: haloRadii
                    )
                )
                commands.append(.stroke(outer, ink, width: width, radii: corner))
                continue
            }
            let side = BorderSide(width: width, style: style, color: ink)
            paintBorderFrame(
                in: outer,
                top: side,
                right: side,
                bottom: side,
                left: side,
                radii: corner,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
        }
    }
}
