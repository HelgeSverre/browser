import Foundation
import Layout
import Web

extension FrameRequest {
    func shouldRevealSearch(after frame: Frame?) -> Bool {
        guard !search.query.isEmpty else { return false }
        guard let frame, search == frame.request.search else { return true }
        // A reflow can move the active result. Keep it in view unless the user scrolled away.
        guard cssSize != frame.request.cssSize, scroll == frame.request.scroll,
            let match = frame.searchResults.current, !match.isFixed
        else { return false }
        let visible = CGRect(origin: CGPoint(x: 0, y: scroll), size: frame.request.cssSize)
        return match.rects.contains { visible.intersects($0) }
    }
}

extension ScrollRange {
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
