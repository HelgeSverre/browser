import CSS
import Foundation
import Graphics

extension Box {
    func cornerRadii(in size: CGSize, slice: InlineSlice = .whole) -> CornerRadii {
        // CSS Backgrounds §4.4. Radii do not apply to a table with collapsed borders.
        guard hasBorderRadius, !hasCollapsedBorders, size.width > 0, size.height > 0 else { return .zero }
        func corner(_ key: String) -> CGSize {
            guard let value = style[key] else { return .zero }
            let pair = splitWhitespace(value)
            guard let horizontal = pair.first, let vertical = pair.last,
                let x = length(horizontal, size.width), let y = length(vertical, size.height)
            else { return .zero }
            return CGSize(width: x, height: y)
        }
        return CornerRadii(
            topLeft: slice.start ? corner("border-top-left-radius") : .zero,
            topRight: slice.end ? corner("border-top-right-radius") : .zero,
            bottomRight: slice.end ? corner("border-bottom-right-radius") : .zero,
            bottomLeft: slice.start ? corner("border-bottom-left-radius") : .zero
        ).fitted(to: size)
    }

    /// CSS Values §6 snaps positive widths to at least one device pixel.
    func borderWidth(styleKey: String, widthKey: String, scale: Double) -> Double {
        guard let rawStyle = style[styleKey], !rawStyle.isEmpty,
            rawStyle != "none", rawStyle != "hidden"
        else { return 0 }
        let borderStyle = rawStyle.lowercased()
        guard borderStyle != "none", borderStyle != "hidden" else { return 0 }
        let value = style[widthKey] ?? ""
        let width: Double =
            switch value {
            case "", "medium": 3
            case "thin": 1
            case "thick": 5
            default:
                switch value.lowercased() {
                case "thin": 1
                case "medium": 3
                case "thick": 5
                default: lengths.resolve(value, basis: 0) ?? 0
                }
            }
        return width > 0 ? max(1, floor(width * scale)) / scale : 0
    }

    /// CSS Values §6 snaps positive widths to at least one device pixel.
    func borderWidth(_ prefix: String, scale: Double) -> Double {
        if prefix == "outline" {
            return borderWidth(styleKey: "outline-style", widthKey: "outline-width", scale: scale)
        }
        return borderWidth(styleKey: prefix + "-style", widthKey: prefix + "-width", scale: scale)
    }

    func paintBorder(
        in rect: CGRect,
        radii: CornerRadii,
        slice: InlineSlice = .whole,
        viewport: CGRect,
        scale: Double,
        commands: inout [DrawCommand]
    ) {
        let border = slice.edges(self.border)
        guard border.horizontal + border.vertical > 0 else { return }
        func side(styleKey: String, colorKey: String, width: Double) -> BorderSide {
            BorderSide(
                width: width,
                style: self[styleKey].lowercased(),
                color: parseColor(self[colorKey]) ?? color
            )
        }
        let top = side(styleKey: "border-top-style", colorKey: "border-top-color", width: border.top)
        let right = side(styleKey: "border-right-style", colorKey: "border-right-color", width: border.right)
        let bottom = side(
            styleKey: "border-bottom-style",
            colorKey: "border-bottom-color",
            width: border.bottom
        )
        let left = side(styleKey: "border-left-style", colorKey: "border-left-color", width: border.left)
        if top.pattern == nil, top == right, top == bottom, top == left {
            commands.append(.stroke(rect, top.color, width: top.width, radii: radii))
            return
        }

        if radii != .zero { commands.append(.clip(rect, radii: radii)) }
        let solid = [top, right, bottom, left].allSatisfy { $0.pattern == nil }
        let inner = solid ? rect.inset(by: border) : rect
        if solid {
            let innerRadii = radii.inset(from: rect, to: inner)
            // Continue the diagonal join through the curved area between
            // the two straight strips, without painting over the padding.
            for (index, sides) in [(top, left), (top, right), (bottom, right), (bottom, left)].enumerated() {
                let (horizontal, vertical) = sides
                guard horizontal.width > 0 || vertical.width > 0 else { continue }
                let isLeft = index == 0 || index == 3
                let isTop = index < 2
                func join(_ corner: CGRect) {
                    guard !corner.isEmpty, corner.intersects(viewport) else { return }
                    if horizontal.color == vertical.color || horizontal.width == 0 || vertical.width == 0 {
                        let color = horizontal.width == 0 ? vertical.color : horizontal.color
                        if color.w > 0 { commands.append(.fill(corner, color, radius: 0)) }
                        return
                    }
                    // An upward normal gives the upper side a pixel-center
                    // tie, matching half-pixel snapping toward increasing y.
                    let above = isTop ? horizontal.color : vertical.color
                    let below = isTop ? vertical.color : horizontal.color
                    if let gradient = Gradient(
                        origin: SIMD2(
                            (isLeft ? inner.minX : inner.maxX) - corner.minX,
                            (isTop ? inner.minY : inner.maxY) - corner.minY
                        ),
                        direction: SIMD2(
                            isLeft == isTop ? horizontal.width : -horizontal.width,
                            -vertical.width
                        ),
                        repeating: false,
                        stops: [(0, below.premultiplied), (0, above.premultiplied)]
                    ) {
                        commands.append(.gradient(gradient, corner))
                    }
                }
                join(
                    CGRect(
                        x: isLeft ? rect.minX : inner.maxX,
                        y: isTop ? rect.minY : inner.maxY,
                        width: vertical.width,
                        height: horizontal.width
                    )
                )
                let rx = CGFloat(innerRadii.x[index])
                let ry = CGFloat(innerRadii.y[index])
                guard rx > 0, ry > 0 else { continue }
                let area = CGRect(
                    x: isLeft ? inner.minX : inner.maxX - rx,
                    y: isTop ? inner.minY : inner.maxY - ry,
                    width: rx,
                    height: ry
                )
                guard area.intersects(viewport) else { continue }
                commands.append(.clipOut(inner, radii: innerRadii.only(index)))
                join(area)
                commands.append(.restore)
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
            commands.appendBorder(
                strip,
                color: side.color,
                pattern: side.pattern,
                isHorizontal: horizontal,
                viewport: viewport,
                scale: scale
            )
        }
        if radii != .zero { commands.append(.restore) }
    }
}

extension [DrawCommand] {
    /// Fills one straight strip of a border, solid or in its pattern.
    mutating func appendBorder(
        _ strip: CGRect,
        color: Color,
        pattern: BorderPattern?,
        isHorizontal: Bool,
        viewport: CGRect,
        scale: Double
    ) {
        let visible = strip.intersection(viewport)
        guard !visible.isEmpty else { return }
        guard let pattern else {
            append(.fill(strip, color, radius: 0))
            return
        }
        let start = isHorizontal ? strip.minX : strip.minY
        let lower = (isHorizontal ? visible.minX : visible.minY) - start
        let upper = (isHorizontal ? visible.maxX : visible.maxY) - start
        pattern.segments(
            length: isHorizontal ? strip.width : strip.height,
            thickness: isHorizontal ? strip.height : strip.width,
            scale: scale,
            visible: lower...upper
        ) { offset, length, radius in
            let segment =
                isHorizontal
                ? CGRect(x: start + offset, y: strip.minY, width: length, height: strip.height)
                : CGRect(x: strip.minX, y: start + offset, width: strip.width, height: length)
            append(.fill(segment, color, radius: radius))
        }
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
enum BorderPattern: String {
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
        guard let count = Int(exactly: last - first + 1) else { return }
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
