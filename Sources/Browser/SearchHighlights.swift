import Foundation
import Layout
import Web

extension ScrollRange {
    /// Only a search action reveals the match. Subsequent scrolling stays under user control.
    func revealing(_ match: TextMatch?, from offset: Double) -> Double {
        guard let match, !match.isFixed, let first = match.rects.first else { return clamped(offset) }
        let bounds = match.rects.reduce(first) { $0.union($1) }
        let target = bounds.height <= viewportHeight ? bounds : first
        if target.minY < offset || target.maxY > offset + viewportHeight {
            return clamped(target.midY - viewportHeight / 2)
        }
        return clamped(offset)
    }
}

extension LayoutResult {
    /// Tint the same CSS rectangles in both renderers, after author backgrounds and effects.
    mutating func highlight(_ results: PageSearch.Results, scroll: Double) {
        let canvas = CGRect(origin: .zero, size: displayList.size)
        for (index, match) in results.matches.enumerated() {
            let color =
                index == results.currentIndex
                ? SIMD4<Float>(1, 0.55, 0, 0.60) : SIMD4<Float>(1, 0.9, 0, 0.38)
            for rect in match.rects {
                let visible = rect.offsetBy(dx: 0, dy: match.isFixed ? 0 : -scroll).intersection(canvas)
                if !visible.isEmpty {
                    displayList.commands.append(.fill(visible, color, radius: 0))
                }
            }
        }
    }
}
