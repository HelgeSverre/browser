import CoreGraphics

/// A shape that clips a group after its filters, in the group's local CSS coordinates.
package struct ClipShape: @unchecked Sendable {
    // An immutable path.
    package let path: CGPath
    package let evenOdd: Bool

    package init(path: CGPath, evenOdd: Bool) {
        self.path = path.copy() ?? path
        self.evenOdd = evenOdd
    }

    package var rule: CGPathFillRule { evenOdd ? .evenOdd : .winding }

    package func offset(_ point: CGPoint) -> Self {
        var transform = CGAffineTransform(translationX: point.x, y: point.y)
        return Self(path: path.copy(using: &transform) ?? path, evenOdd: evenOdd)
    }
}
