import AppKit
import Interface
import Profile
import Workspace

/// The start page's corner motif: two fading dot grids. Each is 13 by 13 dots in a 320 point box and
/// fades with the distance from the corner it fans out from; dots too faint to see are left out. The
/// top-right grid is the bottom-left one turned half a turn about the centre of its box.
enum DotGrid {
    enum Corner: CaseIterable, Sendable {
        case topRight, bottomLeft
    }

    struct Dot: Equatable, Sendable {
        /// The centre in the grid's box, with y growing downwards.
        let center: CGPoint
        let opacity: Double
    }

    static let side: CGFloat = 320
    static let count = 13
    static let spacing: CGFloat = 22
    /// Distance from the box's edges to the outermost dots.
    static let inset: CGFloat = 20
    static let radius: CGFloat = 1.4
    /// The distance from the corner at which a dot has faded out completely.
    static let reach: CGFloat = 300
    /// Dots at or below this opacity are not drawn.
    static let cutoff = 0.06

    static let topRight = dots(fanningFrom: .topRight)
    static let bottomLeft = dots(fanningFrom: .bottomLeft)

    static func dots(of corner: Corner) -> [Dot] {
        corner == .topRight ? topRight : bottomLeft
    }

    /// The dots of the grid that fans out from `corner`, in its box. Opacity keeps two decimals.
    static func dots(fanningFrom corner: Corner) -> [Dot] {
        var dots: [Dot] = []
        for row in 0..<count {
            for column in 0..<count {
                // The bottom-left grid, measured from the top-left of its box.
                let x = inset + CGFloat(column) * spacing
                let y = side - inset - CGFloat(row) * spacing
                let opacity = 1 - Double(hypot(x, side - y) / reach)
                guard opacity > cutoff else { continue }
                let center = corner == .bottomLeft ? CGPoint(x: x, y: y) : CGPoint(x: side - x, y: side - y)
                dots.append(Dot(center: center, opacity: (opacity * 100).rounded() / 100))
            }
        }
        return dots
    }
}
