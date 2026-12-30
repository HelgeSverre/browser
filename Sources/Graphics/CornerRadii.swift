import CoreGraphics
import simd

/// Horizontal and vertical radii in clockwise order, beginning at the top left.
@frozen public struct CornerRadii: Hashable, Sendable {
    package let x: SIMD4<Float>
    package let y: SIMD4<Float>

    public static let zero = CornerRadii(0)

    public init(_ radius: Double) {
        let value = Float(max(0, radius))
        x = SIMD4(repeating: value)
        y = x
    }

    public init(topLeft: CGSize, topRight: CGSize, bottomRight: CGSize, bottomLeft: CGSize) {
        self.init(
            x: SIMD4(
                Float(topLeft.width),
                Float(topRight.width),
                Float(bottomRight.width),
                Float(bottomLeft.width)
            ),
            y: SIMD4(
                Float(topLeft.height),
                Float(topRight.height),
                Float(bottomRight.height),
                Float(bottomLeft.height)
            )
        )
    }

    private init(x: SIMD4<Float>, y: SIMD4<Float>) {
        self.x = simd_max(x, .zero)
        self.y = simd_max(y, .zero)
    }

    package var uniform: Float? { x == y && x == SIMD4(repeating: x.x) ? x.x : nil }

    /// CSS Backgrounds §4.5. One common factor prevents overlap on all four edges.
    package func fitted(to size: CGSize) -> Self {
        guard size.width > 0, size.height > 0 else { return .zero }
        if self == .zero { return self }
        let widths = max(x.x + x.y, x.z + x.w)
        let heights = max(y.x + y.w, y.y + y.z)
        let factor = min(
            1,
            widths > 0 ? Float(size.width) / widths : 1,
            heights > 0 ? Float(size.height) / heights : 1
        )
        return factor < 1 ? scaled(by: Double(factor)) : self
    }

    /// Opposite corners can cover some of the same bounding rectangle.
    /// Isolate the one corner whose curved border is being drawn.
    package func only(_ index: Int) -> Self {
        var mask = SIMD4<Float>.zero
        mask[index] = 1
        return Self(x: x * mask, y: y * mask)
    }

    package func scaled(by factor: Double) -> Self {
        if factor == 1 || self == .zero { return self }
        return Self(x: x * Float(factor), y: y * Float(factor))
    }

    /// Padding and content edges retain the centers of the outer curves
    /// until one of their radii reaches zero.
    package func inset(from outer: CGRect, to inner: CGRect) -> Self {
        guard self != .zero, inner != outer else { return self }
        let left = Float(inner.minX - outer.minX)
        let top = Float(inner.minY - outer.minY)
        let right = Float(outer.maxX - inner.maxX)
        let bottom = Float(outer.maxY - inner.maxY)
        return Self(x: x - SIMD4(left, right, right, left), y: y - SIMD4(top, top, bottom, bottom))
            .fitted(to: inner.size)
    }

    package func path(in rect: CGRect) -> CGPath {
        if let radius = uniform {
            return CGPath(
                roundedRect: rect,
                cornerWidth: CGFloat(radius),
                cornerHeight: CGFloat(radius),
                transform: nil
            )
        }
        let path = CGMutablePath()
        func corner(_ index: Int, _ point: CGPoint, _ sx: CGFloat, _ sy: CGFloat) {
            let rx = CGFloat(x[index])
            let ry = CGFloat(y[index])
            guard rx > 0, ry > 0 else {
                path.addLine(to: point)
                return
            }
            let matrix = CGAffineTransform(translationX: point.x + sx * rx, y: point.y + sy * ry)
                .scaledBy(x: rx, y: ry)
            path.addRelativeArc(
                center: .zero,
                radius: 1,
                startAngle: CGFloat(index - 2) * .pi / 2,
                delta: .pi / 2,
                transform: matrix
            )
        }
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + CGFloat(y.x)))
        corner(0, CGPoint(x: rect.minX, y: rect.minY), 1, 1)
        corner(1, CGPoint(x: rect.maxX, y: rect.minY), -1, 1)
        corner(2, CGPoint(x: rect.maxX, y: rect.maxY), -1, -1)
        corner(3, CGPoint(x: rect.minX, y: rect.maxY), 1, -1)
        path.closeSubpath()
        return path
    }

    package func spreading(_ amount: Double, from edge: CGSize, to size: CGSize) -> Self {
        guard self != .zero else { return .zero }
        let spread = Float(amount)
        guard spread > 0, edge.width > 0, edge.height > 0 else {
            return Self(x: x + spread, y: y + spread).fitted(to: size)
        }
        // CSS Backgrounds §4.2. Both axes of a corner share its coverage of
        // the original box. A full ellipse grows by the entire outset.
        let one = SIMD4<Float>(repeating: 1)
        let coverage = simd_min(one, 2 * simd_min(x / Float(edge.width), y / Float(edge.height)))
        let reduction = 1 - coverage * coverage * coverage
        func adjusted(_ values: SIMD4<Float>) -> SIMD4<Float> {
            let remaining = 1 - simd_min(values / spread, one)
            let factor = 1 - remaining * remaining * remaining * reduction
            return values + spread * factor
        }
        return Self(x: adjusted(x), y: adjusted(y)).fitted(to: size)
    }
}
