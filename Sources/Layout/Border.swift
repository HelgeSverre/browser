import CSS
import Foundation
import Graphics

extension Box {
    func cornerRadii(in size: CGSize, slice: InlineSlice = .whole) -> CornerRadii {
        guard hasBorderRadius, size.width > 0, size.height > 0 else { return .zero }
        func corner(_ key: String) -> CGSize {
            guard let value = style[key] else { return .zero }
            let pair = splitWhitespace(value)
            guard let horizontal = pair.first, let vertical = pair.last,
                let x = length(horizontal, size.width), let y = length(vertical, size.height)
            else { return .zero }
            return CGSize(width: max(0, x), height: max(0, y))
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
                color: resolvedColor(colorKey) ?? color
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
        paintBorderFrame(
            in: rect,
            top: top,
            right: right,
            bottom: bottom,
            left: left,
            radii: radii,
            viewport: viewport,
            scale: scale,
            commands: &commands
        )
    }
}

struct BorderSide: Equatable {
    let width: Double
    let style: String
    let color: Color

    var pattern: BorderPattern? { BorderPattern(rawValue: style) }
    var isDouble: Bool { style == "double" }
    var isBeveled: Bool { style == "groove" || style == "ridge" }
    var isSolidLike: Bool {
        style != "dotted" && style != "dashed" && style != "double" && style != "groove"
            && style != "ridge"
    }

    func shadedColor(isStartEdge: Bool) -> Color {
        guard style == "inset" || style == "outset" else { return color }
        let shades = borderShades(for: color)
        let dark = style == "inset" ? isStartEdge : !isStartEdge
        return dark ? shades.dark : shades.light
    }

    func splitColors(isStartEdge: Bool) -> (outer: Color, inner: Color) {
        let shades = borderShades(for: color)
        let outerDark = style == "groove" ? isStartEdge : !isStartEdge
        return outerDark ? (shades.dark, shades.light) : (shades.light, shades.dark)
    }
}

/// Derives distinct light and dark shades for `groove`, `ridge`, `inset`, and `outset`,
/// keeping black, white, and alpha channels visually distinguishable.
private func borderShades(for color: Color) -> (light: Color, dark: Color) {
    let maxChannel = max(color.x, max(color.y, color.z))
    if maxChannel <= 0.1 {
        return (Color(0.5, 0.5, 0.5, color.w), color)
    }
    let rgb = SIMD3(color.x, color.y, color.z)
    let dark = rgb * 0.5
    let light = rgb + (SIMD3<Float>(repeating: 1) - rgb) * 0.5
    return (Color(light.x, light.y, light.z, color.w), Color(dark.x, dark.y, dark.z, color.w))
}

func paintBorderFrame(
    in rect: CGRect,
    top: BorderSide,
    right: BorderSide,
    bottom: BorderSide,
    left: BorderSide,
    radii: CornerRadii,
    viewport: CGRect,
    scale: Double,
    commands: inout [DrawCommand]
) {
    if top == right, top == bottom, top == left {
        switch top.style {
        case "double":
            let pixels = top.width * scale
            guard pixels >= 3 else {
                commands.append(.stroke(rect, top.color, width: top.width, radii: radii))
                return
            }
            let band = max(1, floor(pixels / 3)) / scale
            commands.append(.stroke(rect, top.color, width: band, radii: radii))
            let innerOffset = top.width - band
            let innerRect = rect.insetBy(dx: innerOffset, dy: innerOffset)
            if !innerRect.isEmpty {
                let innerRadii = radii.inset(from: rect, to: innerRect)
                commands.append(.stroke(innerRect, top.color, width: band, radii: innerRadii))
            }
            return
        case "groove", "ridge":
            let outerWidth = (top.width * scale / 2).rounded() / scale
            let innerWidth = top.width - outerWidth
            guard outerWidth > 0, innerWidth > 0 else {
                let single = BorderSide(
                    width: top.width,
                    style: top.style == "groove" ? "inset" : "outset",
                    color: top.color
                )
                paintBorderFrame(
                    in: rect,
                    top: single,
                    right: single,
                    bottom: single,
                    left: single,
                    radii: radii,
                    viewport: viewport,
                    scale: scale,
                    commands: &commands
                )
                return
            }
            let outerStyle = top.style == "groove" ? "inset" : "outset"
            let innerStyle = top.style == "groove" ? "outset" : "inset"
            let outerSide = BorderSide(width: outerWidth, style: outerStyle, color: top.color)
            paintBorderFrame(
                in: rect,
                top: outerSide,
                right: outerSide,
                bottom: outerSide,
                left: outerSide,
                radii: radii,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
            let innerRect = rect.insetBy(dx: outerWidth, dy: outerWidth)
            if !innerRect.isEmpty {
                let innerRadii = radii.inset(from: rect, to: innerRect)
                let innerSide = BorderSide(width: innerWidth, style: innerStyle, color: top.color)
                paintBorderFrame(
                    in: innerRect,
                    top: innerSide,
                    right: innerSide,
                    bottom: innerSide,
                    left: innerSide,
                    radii: innerRadii,
                    viewport: viewport,
                    scale: scale,
                    commands: &commands
                )
            }
            return
        case "inset", "outset":
            let (light, dark) = borderShades(for: top.color)
            let startColor = top.style == "inset" ? dark : light
            let endColor = top.style == "inset" ? light : dark
            paintBorderFrame(
                in: rect,
                top: BorderSide(width: top.width, style: "solid", color: startColor),
                right: BorderSide(width: top.width, style: "solid", color: endColor),
                bottom: BorderSide(width: top.width, style: "solid", color: endColor),
                left: BorderSide(width: top.width, style: "solid", color: startColor),
                radii: radii,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
            return
        case "dotted", "dashed":
            break
        default:
            commands.append(.stroke(rect, top.color, width: top.width, radii: radii))
            return
        }
    }

    let resolvedTop = BorderSide(
        width: top.width,
        style: top.style,
        color: top.shadedColor(isStartEdge: true)
    )
    let resolvedRight = BorderSide(
        width: right.width,
        style: right.style,
        color: right.shadedColor(isStartEdge: false)
    )
    let resolvedBottom = BorderSide(
        width: bottom.width,
        style: bottom.style,
        color: bottom.shadedColor(isStartEdge: false)
    )
    let resolvedLeft = BorderSide(
        width: left.width,
        style: left.style,
        color: left.shadedColor(isStartEdge: true)
    )

    if radii != .zero { commands.append(.clip(rect, radii: radii)) }
    let solid = [resolvedTop, resolvedRight, resolvedBottom, resolvedLeft].allSatisfy(\.isSolidLike)
    let border = Edges(
        top: resolvedTop.width,
        right: resolvedRight.width,
        bottom: resolvedBottom.width,
        left: resolvedLeft.width
    )
    let inner = solid ? rect.inset(by: border) : rect
    if solid {
        let innerRadii = radii.inset(from: rect, to: inner)
        // Continue the diagonal join through the curved area between
        // the two straight strips, without painting over the padding.
        for (index, sides) in [
            (resolvedTop, resolvedLeft), (resolvedTop, resolvedRight),
            (resolvedBottom, resolvedRight), (resolvedBottom, resolvedLeft),
        ].enumerated() {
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
    let cornerPairs = [
        (resolvedTop, resolvedLeft), (resolvedTop, resolvedRight),
        (resolvedBottom, resolvedRight), (resolvedBottom, resolvedLeft),
    ]
    let innerBox = rect.inset(by: border)
    let cornerInnerRadii =
        radii != .zero && !innerBox.isEmpty ? radii.inset(from: rect, to: innerBox) : .zero
    var cornerArcs = [false, false, false, false]
    if !solid, radii != .zero, !innerBox.isEmpty {
        for (index, sides) in cornerPairs.enumerated() {
            let (horizontal, vertical) = sides
            let rx = Double(radii.x[index])
            let ry = Double(radii.y[index])
            guard rx > vertical.width, ry > horizontal.width,
                horizontal.width > 0, vertical.width > 0,
                horizontal.color.w > 0,
                let pattern = horizontal.pattern,
                horizontal.style == vertical.style,
                horizontal.color == vertical.color
            else { continue }
            cornerArcs[index] = true
            paintPatternedCornerArc(
                index: index,
                rect: rect,
                innerRect: innerBox,
                radii: radii,
                innerRadii: cornerInnerRadii,
                horizontalWidth: horizontal.width,
                verticalWidth: vertical.width,
                color: horizontal.color,
                pattern: pattern,
                viewport: viewport,
                scale: scale,
                commands: &commands
            )
        }
    }
    for (edge, side) in [
        (CGRectEdge.minYEdge, resolvedTop), (.maxXEdge, resolvedRight),
        (.maxYEdge, resolvedBottom), (.minXEdge, resolvedLeft),
    ] {
        guard side.width > 0, side.color.w > 0 else { continue }
        let horizontal = edge == .minYEdge || edge == .maxYEdge
        let edgeBox: CGRect
        if horizontal {
            let startCorner = edge == .minYEdge ? 0 : 3
            let endCorner = edge == .minYEdge ? 1 : 2
            let startTrim = cornerArcs[startCorner] ? CGFloat(radii.x[startCorner]) : 0
            let endTrim = cornerArcs[endCorner] ? CGFloat(radii.x[endCorner]) : 0
            edgeBox = CGRect(
                x: inner.minX + startTrim,
                y: rect.minY,
                width: max(0, inner.width - startTrim - endTrim),
                height: rect.height
            )
        } else {
            let startCorner = edge == .minXEdge ? 0 : 1
            let endCorner = edge == .minXEdge ? 3 : 2
            let startTrim = cornerArcs[startCorner] ? CGFloat(radii.y[startCorner]) : 0
            let endTrim = cornerArcs[endCorner] ? CGFloat(radii.y[endCorner]) : 0
            edgeBox = CGRect(
                x: rect.minX,
                y: inner.minY + startTrim,
                width: rect.width,
                height: max(0, inner.height - startTrim - endTrim)
            )
        }
        guard !edgeBox.isEmpty else { continue }
        let strip = edgeBox.divided(atDistance: side.width, from: edge).slice
        if side.isDouble, side.width * scale >= 3 {
            let band = max(1, floor(side.width * scale / 3)) / scale
            let outerStrip = strip.divided(atDistance: band, from: edge).slice
            let opposite: CGRectEdge =
                switch edge {
                case .minYEdge: .maxYEdge
                case .maxYEdge: .minYEdge
                case .minXEdge: .maxXEdge
                case .maxXEdge: .minXEdge
                }
            let innerStrip = strip.divided(atDistance: band, from: opposite).slice
            commands.append(.fill(outerStrip, side.color, radius: 0))
            commands.append(.fill(innerStrip, side.color, radius: 0))
        } else if side.isBeveled {
            let outerWidth = (side.width * scale / 2).rounded() / scale
            let isStart = edge == .minYEdge || edge == .minXEdge
            let (outerColor, innerColor) = side.splitColors(isStartEdge: isStart)
            let split = strip.divided(atDistance: outerWidth, from: edge)
            if !split.slice.isEmpty { commands.append(.fill(split.slice, outerColor, radius: 0)) }
            if !split.remainder.isEmpty { commands.append(.fill(split.remainder, innerColor, radius: 0)) }
        } else {
            commands.appendBorder(
                strip,
                color: side.color,
                pattern: side.pattern,
                isHorizontal: horizontal,
                viewport: viewport,
                scale: scale
            )
        }
    }
    if radii != .zero { commands.append(.restore) }
}

/// Paints dotted or dashed marks spaced evenly by arc length along one rounded corner quadrant.
/// Emits `.fill` dots and `.group`-transformed dashes clipped between the outer and inner curves,
/// keeping Software and Metal rendering identical without new draw commands.
private func paintPatternedCornerArc(
    index: Int,
    rect: CGRect,
    innerRect: CGRect,
    radii: CornerRadii,
    innerRadii: CornerRadii,
    horizontalWidth: Double,
    verticalWidth: Double,
    color: Color,
    pattern: BorderPattern,
    viewport: CGRect,
    scale: Double,
    commands: inout [DrawCommand]
) {
    let rx = Double(radii.x[index])
    let ry = Double(radii.y[index])
    let isLeft = index == 0 || index == 3
    let isTop = index < 2
    let cornerRect = CGRect(
        x: isLeft ? rect.minX : rect.maxX - rx,
        y: isTop ? rect.minY : rect.maxY - ry,
        width: rx,
        height: ry
    )
    guard cornerRect.intersects(viewport) else { return }

    // Centerline quarter-ellipse midpoint between outer (rx, ry) and inner (rx - wV, ry - wH).
    let semiX = rx - verticalWidth / 2
    let semiY = ry - horizontalWidth / 2
    guard semiX > 0, semiY > 0 else { return }

    let sampleCount = 32
    var arcLengths = [Double](repeating: 0, count: sampleCount + 1)
    var prevX = 0.0
    var prevY = semiY
    for step in 1...sampleCount {
        let t = (Double(step) / Double(sampleCount)) * (.pi / 2)
        let px = semiX * sin(t)
        let py = semiY * cos(t)
        arcLengths[step] = arcLengths[step - 1] + hypot(px - prevX, py - prevY)
        prevX = px
        prevY = py
    }
    let totalLength = arcLengths[sampleCount]
    guard totalLength > 0 else { return }

    func angle(forArcLength s: Double) -> Double {
        let clamped = min(max(s, 0), totalLength)
        for i in 1...sampleCount where arcLengths[i] >= clamped {
            let span = arcLengths[i] - arcLengths[i - 1]
            let fraction = span > 0 ? (clamped - arcLengths[i - 1]) / span : 0
            return ((Double(i - 1) + fraction) / Double(sampleCount)) * (.pi / 2)
        }
        return .pi / 2
    }

    let nominalThickness = (horizontalWidth + verticalWidth) / 2
    let pixels = nominalThickness * scale
    let thinDash = pattern == .dashed && pixels <= 2
    let nominalMark = pattern == .dotted ? nominalThickness : nominalThickness * (thinDash ? 3 : 2)
    let nominalGap = thinDash ? 2 * nominalThickness : nominalThickness
    let pitch = nominalMark + nominalGap
    let count = max(1, Int(((totalLength - nominalGap) / pitch).rounded()))
    let rawGap = (totalLength - Double(count) * nominalMark) / Double(count + 1)
    let markLength = rawGap >= 0 ? nominalMark : totalLength / Double(count)
    let gapLength = max(0, rawGap)

    let centerX = isLeft ? Double(rect.minX) + rx : Double(rect.maxX) - rx
    let centerY = isTop ? Double(rect.minY) + ry : Double(rect.maxY) - ry
    let sx = isLeft ? -1.0 : 1.0
    let sy = isTop ? -1.0 : 1.0

    commands.append(.clip(cornerRect, radius: 0))
    commands.append(.clipOut(innerRect, radii: innerRadii.only(index)))
    for i in 0..<count {
        let s = gapLength + markLength / 2 + Double(i) * (markLength + gapLength)
        let t = angle(forArcLength: s)
        let sinT = sin(t)
        let cosT = cos(t)
        let cx = centerX + sx * semiX * sinT
        let cy = centerY + sy * semiY * cosT
        let localThickness = hypot(horizontalWidth * cosT, verticalWidth * sinT)
        if pattern == .dotted {
            let radius = localThickness * scale > 3 ? localThickness / 2 : 0
            let dotRect = CGRect(
                x: cx - localThickness / 2,
                y: cy - localThickness / 2,
                width: localThickness,
                height: localThickness
            )
            commands.append(.fill(dotRect, color, radius: radius))
        } else {
            let tangentAngle = atan2(-sy * semiY * sinT, sx * semiX * cosT)
            let c = cos(tangentAngle)
            let sn = sin(tangentAngle)
            let dashHeight = max(horizontalWidth, verticalWidth)
            let localDash = CGRect(
                x: -markLength / 2,
                y: -dashHeight / 2,
                width: markLength,
                height: dashHeight
            )
            let affine = CGAffineTransform(a: c, b: sn, c: -sn, d: c, tx: cx, ty: cy)
            let halfW = (markLength * abs(c) + dashHeight * abs(sn)) / 2
            let halfH = (markLength * abs(sn) + dashHeight * abs(c)) / 2
            let worldBounds = CGRect(
                x: cx - halfW,
                y: cy - halfH,
                width: halfW * 2,
                height: halfH * 2
            ).insetBy(dx: -1, dy: -1)
            var effects = GroupEffects(opacity: 1)
            effects.transform = Transform3D(affine)
            effects.localBounds = localDash
            commands.append(
                .group(
                    bounds: worldBounds,
                    effects: effects,
                    commands: [.fill(localDash, color, radius: 0)]
                )
            )
        }
    }
    commands.append(.restore)
    commands.append(.restore)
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
