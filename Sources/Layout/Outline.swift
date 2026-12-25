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
        let expanded: [(shape: CGRect, outer: CGRect)] = shapes.compactMap { shape in
            guard !shape.isEmpty else { return nil }
            // Negative offsets can collapse the inner edge, but the stroke
            // itself still has its full width on both sides.
            let dx = width + max(offset, -shape.width / 2)
            let dy = width + max(offset, -shape.height / 2)
            let outer = shape.insetBy(dx: -dx, dy: -dy).snapped(to: scale)
            return outer.isEmpty ? nil : (shape, outer)
        }
        guard !expanded.isEmpty else { return }

        // Keep the exact existing path for single-fragment outlines.
        if expanded.count == 1 {
            let (shape, outer) = expanded[0]
            guard outer.intersects(viewport) else { return }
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
                return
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
            return
        }

        // Multi-fragment wrapped inline: paint one joined outline around the rectilinear union.
        let outers = expanded.map(\.outer)
        let inners = outers.compactMap { rect -> CGRect? in
            let inner = rect.insetBy(dx: width, dy: width)
            return inner.isEmpty ? nil : inner
        }
        switch style {
        case "auto":
            let halo = max(1, (width / 2).rounded())
            let haloOuters = outers.map { $0.insetBy(dx: -halo, dy: -halo) }
            emitRectRing(
                outer: haloOuters,
                inner: outers,
                color: Color(ink.x, ink.y, ink.z, ink.w * 0.35),
                viewport: viewport,
                commands: &commands
            )
            emitRectRing(
                outer: outers,
                inner: inners,
                color: ink,
                viewport: viewport,
                commands: &commands
            )
        case "double" where width >= 3:
            let band = (width / 3).rounded(.down)
            let outerCut = outers.compactMap { rect -> CGRect? in
                let cut = rect.insetBy(dx: band, dy: band)
                return cut.isEmpty ? nil : cut
            }
            let innerStart = outers.compactMap { rect -> CGRect? in
                let inset = rect.insetBy(dx: width - band, dy: width - band)
                return inset.isEmpty ? nil : inset
            }
            emitRectRing(outer: outers, inner: outerCut, color: ink, viewport: viewport, commands: &commands)
            emitRectRing(
                outer: innerStart,
                inner: inners,
                color: ink,
                viewport: viewport,
                commands: &commands
            )
        case "dashed", "dotted":
            guard let pattern = BorderPattern(rawValue: style) else { return }
            emitPatternPerimeter(
                outer: outers,
                width: width,
                pattern: pattern,
                color: ink,
                scale: scale,
                viewport: viewport,
                commands: &commands
            )
        case "groove", "ridge", "inset", "outset":
            let side = BorderSide(width: width, style: style, color: ink)
            emitBeveledPerimeter(
                outer: outers,
                width: width,
                side: side,
                viewport: viewport,
                commands: &commands
            )
        default:
            emitRectRing(outer: outers, inner: inners, color: ink, viewport: viewport, commands: &commands)
        }
    }
}

/// Computes sorted, merged horizontal intervals covered by `rects` across the slab `[y0, y1]`.
private func mergedIntervals(in rects: [CGRect], y0: CGFloat, y1: CGFloat) -> [(CGFloat, CGFloat)] {
    var spans: [(CGFloat, CGFloat)] = []
    for rect in rects where rect.minY <= y0 && rect.maxY >= y1 && rect.maxX > rect.minX {
        spans.append((rect.minX, rect.maxX))
    }
    guard spans.count > 1 else { return spans }
    spans.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
    var merged: [(CGFloat, CGFloat)] = [spans[0]]
    for span in spans.dropFirst() {
        if span.0 <= merged[merged.count - 1].1 {
            merged[merged.count - 1].1 = max(merged[merged.count - 1].1, span.1)
        } else {
            merged.append(span)
        }
    }
    return merged
}

/// Subtracts sorted, disjoint `cutouts` from sorted, disjoint `source` intervals.
private func subtractIntervals(
    _ source: [(CGFloat, CGFloat)],
    minus cutouts: [(CGFloat, CGFloat)]
) -> [(CGFloat, CGFloat)] {
    guard !cutouts.isEmpty else { return source }
    var result: [(CGFloat, CGFloat)] = []
    var j = 0
    for var span in source {
        while j < cutouts.count, cutouts[j].1 <= span.0 { j += 1 }
        var k = j
        while k < cutouts.count, cutouts[k].0 < span.1 {
            if cutouts[k].0 > span.0 { result.append((span.0, cutouts[k].0)) }
            span.0 = max(span.0, cutouts[k].1)
            if span.0 >= span.1 { break }
            k += 1
        }
        if span.0 < span.1 { result.append(span) }
    }
    return result
}

/// Emits non-overlapping filled rectangles covering `union(outer) \ union(inner)`,
/// coalescing vertically adjacent identical spans across slabs.
private func emitRectRing(
    outer: [CGRect],
    inner: [CGRect],
    color: Color,
    viewport: CGRect,
    commands: inout [DrawCommand]
) {
    let ys = Array(Set(outer.flatMap { [$0.minY, $0.maxY] } + inner.flatMap { [$0.minY, $0.maxY] })).sorted()
    guard ys.count >= 2 else { return }
    var active: [(x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat)] = []
    func flush(_ rect: (x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat)) {
        let frame = CGRect(x: rect.x0, y: rect.y0, width: rect.x1 - rect.x0, height: rect.y1 - rect.y0)
        if !frame.isEmpty, frame.intersects(viewport) {
            commands.append(.fill(frame, color, radius: 0))
        }
    }
    for index in 0..<(ys.count - 1) {
        let y0 = ys[index]
        let y1 = ys[index + 1]
        guard y1 > y0 else { continue }
        let spans = subtractIntervals(
            mergedIntervals(in: outer, y0: y0, y1: y1),
            minus: mergedIntervals(in: inner, y0: y0, y1: y1)
        )
        var nextActive: [(x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat)] = []
        for span in spans {
            if let match = active.firstIndex(where: { $0.x0 == span.0 && $0.x1 == span.1 && $0.y1 == y0 }) {
                var extended = active.remove(at: match)
                extended.y1 = y1
                nextActive.append(extended)
            } else {
                nextActive.append((span.0, span.1, y0, y1))
            }
        }
        for finished in active { flush(finished) }
        active = nextActive
    }
    for remaining in active { flush(remaining) }
}

private struct PerimeterEdges {
    var top: [(x0: CGFloat, x1: CGFloat, y: CGFloat)] = []
    var bottom: [(x0: CGFloat, x1: CGFloat, y: CGFloat)] = []
    var left: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
    var right: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
}

private func unionPerimeterEdges(of outer: [CGRect]) -> PerimeterEdges {
    let ys = Array(Set(outer.flatMap { [$0.minY, $0.maxY] })).sorted()
    var edges = PerimeterEdges()
    guard ys.count >= 2 else { return edges }
    let slabs = (0..<(ys.count - 1)).map { mergedIntervals(in: outer, y0: ys[$0], y1: ys[$0 + 1]) }
    var activeLeft: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
    var activeRight: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
    for index in slabs.indices {
        let y0 = ys[index]
        let y1 = ys[index + 1]
        guard y1 > y0 else { continue }
        let curr = slabs[index]
        let prev = index > 0 ? slabs[index - 1] : []
        let next = index + 1 < slabs.count ? slabs[index + 1] : []
        for span in subtractIntervals(curr, minus: prev) {
            edges.top.append((span.0, span.1, y0))
        }
        for span in subtractIntervals(curr, minus: next) {
            edges.bottom.append((span.0, span.1, y1))
        }
        var nextLeft: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
        var nextRight: [(x: CGFloat, y0: CGFloat, y1: CGFloat)] = []
        for span in curr {
            if let match = activeLeft.firstIndex(where: { $0.x == span.0 && $0.y1 == y0 }) {
                var extended = activeLeft.remove(at: match)
                extended.y1 = y1
                nextLeft.append(extended)
            } else {
                nextLeft.append((span.0, y0, y1))
            }
            if let match = activeRight.firstIndex(where: { $0.x == span.1 && $0.y1 == y0 }) {
                var extended = activeRight.remove(at: match)
                extended.y1 = y1
                nextRight.append(extended)
            } else {
                nextRight.append((span.1, y0, y1))
            }
        }
        edges.left.append(contentsOf: activeLeft)
        edges.right.append(contentsOf: activeRight)
        activeLeft = nextLeft
        activeRight = nextRight
    }
    edges.left.append(contentsOf: activeLeft)
    edges.right.append(contentsOf: activeRight)
    return edges
}

private func emitPatternPerimeter(
    outer: [CGRect],
    width: Double,
    pattern: BorderPattern,
    color: Color,
    scale: Double,
    viewport: CGRect,
    commands: inout [DrawCommand]
) {
    let edges = unionPerimeterEdges(of: outer)
    let w = CGFloat(width)
    func drawHorizontal(x0: CGFloat, x1: CGFloat, y: CGFloat) {
        let strip = CGRect(x: x0, y: y, width: x1 - x0, height: w)
        guard !strip.isEmpty, strip.intersects(viewport) else { return }
        let start = max(0, Double(viewport.minX - strip.minX))
        let end = min(Double(strip.width), Double(viewport.maxX - strip.minX))
        guard start < end else { return }
        pattern.segments(length: Double(strip.width), thickness: width, scale: scale, visible: start...end) {
            offset,
            length,
            radius in
            commands.append(
                .fill(
                    CGRect(x: strip.minX + offset, y: strip.minY, width: length, height: w),
                    color,
                    radius: radius
                )
            )
        }
    }
    func drawVertical(x: CGFloat, y0: CGFloat, y1: CGFloat) {
        let strip = CGRect(x: x, y: y0, width: w, height: y1 - y0)
        guard !strip.isEmpty, strip.intersects(viewport) else { return }
        let start = max(0, Double(viewport.minY - strip.minY))
        let end = min(Double(strip.height), Double(viewport.maxY - strip.minY))
        guard start < end else { return }
        pattern.segments(length: Double(strip.height), thickness: width, scale: scale, visible: start...end) {
            offset,
            length,
            radius in
            commands.append(
                .fill(
                    CGRect(x: strip.minX, y: strip.minY + offset, width: w, height: length),
                    color,
                    radius: radius
                )
            )
        }
    }
    for e in edges.top { drawHorizontal(x0: e.x0, x1: e.x1, y: e.y) }
    for e in edges.bottom { drawHorizontal(x0: e.x0, x1: e.x1, y: e.y - w) }
    for e in edges.left { drawVertical(x: e.x, y0: e.y0, y1: e.y1) }
    for e in edges.right { drawVertical(x: e.x - w, y0: e.y0, y1: e.y1) }
}

private func emitBeveledPerimeter(
    outer: [CGRect],
    width: Double,
    side: BorderSide,
    viewport: CGRect,
    commands: inout [DrawCommand]
) {
    let edges = unionPerimeterEdges(of: outer)
    let w = CGFloat(width)
    func fill(_ rect: CGRect, _ color: Color) {
        if !rect.isEmpty, rect.intersects(viewport) {
            commands.append(.fill(rect, color, radius: 0))
        }
    }
    if side.isBeveled, width >= 2 {
        let half = (width / 2).rounded()
        let startSplit = side.splitColors(isStartEdge: true)
        let endSplit = side.splitColors(isStartEdge: false)
        for e in edges.top {
            fill(CGRect(x: e.x0, y: e.y, width: e.x1 - e.x0, height: half), startSplit.outer)
            fill(CGRect(x: e.x0, y: e.y + half, width: e.x1 - e.x0, height: w - half), startSplit.inner)
        }
        for e in edges.bottom {
            fill(CGRect(x: e.x0, y: e.y - w, width: e.x1 - e.x0, height: w - half), endSplit.inner)
            fill(CGRect(x: e.x0, y: e.y - half, width: e.x1 - e.x0, height: half), endSplit.outer)
        }
        for e in edges.left {
            fill(CGRect(x: e.x, y: e.y0, width: half, height: e.y1 - e.y0), startSplit.outer)
            fill(CGRect(x: e.x + half, y: e.y0, width: w - half, height: e.y1 - e.y0), startSplit.inner)
        }
        for e in edges.right {
            fill(CGRect(x: e.x - w, y: e.y0, width: w - half, height: e.y1 - e.y0), endSplit.inner)
            fill(CGRect(x: e.x - half, y: e.y0, width: half, height: e.y1 - e.y0), endSplit.outer)
        }
        return
    }
    let startColor = side.shadedColor(isStartEdge: true)
    let endColor = side.shadedColor(isStartEdge: false)
    for e in edges.top { fill(CGRect(x: e.x0, y: e.y, width: e.x1 - e.x0, height: w), startColor) }
    for e in edges.bottom { fill(CGRect(x: e.x0, y: e.y - w, width: e.x1 - e.x0, height: w), endColor) }
    for e in edges.left { fill(CGRect(x: e.x, y: e.y0, width: w, height: e.y1 - e.y0), startColor) }
    for e in edges.right { fill(CGRect(x: e.x - w, y: e.y0, width: w, height: e.y1 - e.y0), endColor) }
}
