import Foundation
import Graphics

extension Box {
    /// CSS Values §6 snaps positive widths to at least one device pixel.
    func borderWidth(_ prefix: String, scale: Double) -> Double {
        let style = self[prefix + "-style"].lowercased()
        guard !style.isEmpty, style != "none", style != "hidden" else { return 0 }
        let value = self[prefix + "-width"]
        let width: Double =
            switch value.lowercased() {
            case "thin": 1
            case "medium", "": 3
            case "thick": 5
            default: lengths.resolve(value, basis: 0) ?? 0
            }
        return width > 0 ? max(1, floor(width * scale)) / scale : 0
    }

    func paintBorder(
        in rect: CGRect,
        radius: Double,
        viewport: CGRect,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
        guard border.horizontal + border.vertical > 0 else { return }
        func side(_ name: String, width: Double) -> BorderSide {
            BorderSide(
                width: width,
                style: self["border-\(name)-style"].lowercased(),
                color: parseColor(self["border-\(name)-color"]) ?? color
            )
        }
        let top = side("top", width: border.top)
        let right = side("right", width: border.right)
        let bottom = side("bottom", width: border.bottom)
        let left = side("left", width: border.left)
        if top.pattern == nil, top == right, top == bottom, top == left {
            commands.append(.stroke(rect, top.color, width: top.width, radius: radius))
            return
        }

        if radius > 0 { commands.append(.clip(rect, radius: radius)) }
        let solid = [top, right, bottom, left].allSatisfy { $0.pattern == nil }
        let inner = solid ? rect.inset(by: border) : rect
        if solid {
            // Split each corner along the line between its outer and inner
            // vertices. A hard stop paints translucent joins exactly once.
            for (horizontal, isTop) in [(top, true), (bottom, false)] where horizontal.width > 0 {
                for (vertical, isLeft) in [(left, true), (right, false)] where vertical.width > 0 {
                    let corner = CGRect(
                        x: isLeft ? rect.minX : inner.maxX,
                        y: isTop ? rect.minY : inner.maxY,
                        width: vertical.width,
                        height: horizontal.width
                    )
                    guard corner.intersects(viewport) else { continue }
                    if horizontal.color == vertical.color {
                        if horizontal.color.w > 0 {
                            commands.append(.fill(corner, horizontal.color, radius: 0))
                        }
                        continue
                    }
                    // Direct the normal downward so samples on a shared edge
                    // always belong to the region below it (top-left fill rule).
                    let fromLeft = isTop == isLeft
                    let above = isTop ? horizontal.color : vertical.color
                    let below = isTop ? vertical.color : horizontal.color
                    if let join = Gradient(
                        origin: SIMD2(fromLeft ? 0 : corner.width, 0),
                        direction: SIMD2(fromLeft ? -corner.height : corner.height, corner.width),
                        repeating: false,
                        stops: [(0, above.premultiplied), (0, below.premultiplied)]
                    ) {
                        commands.append(.gradient(join, corner))
                    }
                }
            }
        }
        for (edge, side) in [
            (CGRectEdge.minYEdge, top), (.maxXEdge, right), (.maxYEdge, bottom), (.minXEdge, left),
        ] {
            guard side.width > 0, side.color.w > 0 else { continue }
            let horizontal = edge == .minYEdge || edge == .maxYEdge
            let edgeBox =
                horizontal
                ? CGRect(x: inner.minX, y: rect.minY, width: inner.width, height: rect.height)
                : CGRect(x: rect.minX, y: inner.minY, width: rect.width, height: inner.height)
            let strip = edgeBox.divided(atDistance: side.width, from: edge).slice
            let visible = strip.intersection(viewport)
            guard !visible.isEmpty else { continue }
            guard let pattern = side.pattern else {
                commands.append(.fill(strip, side.color, radius: 0))
                continue
            }
            let start = horizontal ? strip.minX : strip.minY
            let lower = (horizontal ? visible.minX : visible.minY) - start
            let upper = (horizontal ? visible.maxX : visible.maxY) - start
            pattern.segments(
                length: horizontal ? strip.width : strip.height,
                thickness: side.width,
                scale: scale,
                visible: lower...upper
            ) { offset, length, radius in
                let segment =
                    horizontal
                    ? CGRect(x: start + offset, y: strip.minY, width: length, height: strip.height)
                    : CGRect(x: strip.minX, y: start + offset, width: strip.width, height: length)
                commands.append(.fill(segment, side.color, radius: radius))
            }
        }
        if radius > 0 { commands.append(.restore) }
    }
}

private struct BorderSide: Equatable {
    let width: Double
    let style: String
    let color: Color

    var pattern: BorderPattern? { BorderPattern(rawValue: style) }
}

/// CSS Backgrounds §3.2 leaves spacing to the renderer. Keep both ends
/// painted, distributing the remaining length over the gaps.
private enum BorderPattern: String {
    case dotted, dashed

    func segments(
        length: Double,
        thickness: Double,
        scale: Double,
        visible: ClosedRange<Double>,
        emit: (Double, Double, Double) -> Void
    ) {
        let pixels = thickness * scale
        let thinDash = self == .dashed && pixels <= 2
        let mark = self == .dotted ? thickness : thickness * (thinDash ? 3 : 2)
        let gap = thinDash ? 2 * thickness : thickness
        // On hairlines a round cap would leave no fully covered center pixel.
        let radius = self == .dotted && pixels > 3 ? thickness / 2 : 0
        guard length >= 2 * mark else {
            emit(0, radius > 0 ? min(length, mark) : length, radius)
            return
        }

        let squareDots = self == .dotted && radius == 0
        let idealStep = mark + gap
        let remaining = length - mark
        let intervals: Double
        if squareDots {
            // Leave a whole number of device pixels in each gap. Keep the
            // interior pitch constant and divide the remainder between the ends.
            intervals = floor((remaining + 2 * floor(pixels / 2) / scale) / idealStep)
        } else if self == .dashed {
            intervals = (remaining / idealStep).rounded()
        } else {
            // Choose the number of intervals that distorts the nominal gap least.
            let fewer = max(1, floor(remaining / idealStep))
            let more = fewer + 1
            intervals = remaining / fewer - idealStep < idealStep - remaining / more ? fewer : more
        }
        guard intervals > 0, intervals.isFinite else {
            emit(0, length, 0)
            return
        }

        let size = self == .dotted ? mark : min(mark, length / (2 + gap / mark))
        let step = squareDots ? idealStep : (length - size) / intervals
        let offset = squareDots ? ((remaining - intervals * step) * scale / 2).rounded() / scale : 0
        // Skip offscreen cells without walking the hidden part of a long edge.
        guard step > 0, step.isFinite else { return }
        let first = max(0, floor((visible.lowerBound - offset) / step) - 1)
        let last = min(intervals, ceil((visible.upperBound - offset) / step) + 1)
        guard first <= last else { return }
        // The rasterizer caps either device dimension at 16,384 pixels.
        let count = Int(min(16_384, last - first + 1))
        for index in 0..<count {
            let cell = first + Double(index)
            if cell == 0 {
                let extra = squareDots ? max(0, offset - floor(pixels / 2) / scale) : 0
                emit(0, size + extra, radius)
            } else if cell == intervals {
                emit(length - size, size, radius)
            } else {
                emit(cell * step + offset, size, radius)
            }
        }
    }
}
