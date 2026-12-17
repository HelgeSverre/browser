import Foundation

/// A page's magnification in view points per CSS pixel. Layout, hit regions and
/// scroll offsets stay in CSS pixels. Only painting also uses the display scale.
package struct PageZoom: Equatable, Sendable {
    package let percent: Int

    package init(percent: Int = 100) {
        precondition(percent > 0)
        self.percent = percent
    }

    package var factor: Double { Double(percent) / 100 }

    package func cssSize(for size: CGSize) -> CGSize {
        CGSize(width: cssLength(size.width), height: cssLength(size.height))
    }

    package func cssPoint(for point: CGPoint) -> CGPoint {
        CGPoint(x: cssLength(point.x), y: cssLength(point.y))
    }

    package func cssDelta(for delta: CGVector) -> CGVector {
        CGVector(dx: cssLength(delta.dx), dy: cssLength(delta.dy))
    }

    package func viewRect(for rect: CGRect) -> CGRect {
        rect.applying(CGAffineTransform(scaleX: factor, y: factor))
    }

    /// Divide last so an exact media-query boundary remains exact at fractional zoom.
    private func cssLength(_ points: Double) -> Double {
        percent == 100 ? points : points * 100 / Double(percent)
    }
}
