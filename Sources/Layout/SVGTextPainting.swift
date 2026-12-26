import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics

extension SVGRenderer {
    /// SVG 2 §11. Paints the characters where `SVGTextLayout` places them.
    func drawText(_ node: Node, style: ComputedStyle) {
        let layout = SVGTextLayout(node, style: style, in: fragment)
        // Paint servers cover the box of the whole text, not of the element that uses them.
        guard let bounds = layout.bounds(of: node) else { return }
        let content = layout.content
        var owners = [Int](repeating: 0, count: content.units.count)
        for (position, run) in content.runs.enumerated() {
            for index in run.range { owners[index] = position }
        }
        var glyphs = [[SVGTextLayout.Glyph]](repeating: [], count: content.runs.count)
        for glyph in layout.glyphs where layout.characters[glyph.character].isRendered {
            glyphs[owners[glyph.character]].append(glyph)
        }
        var opacities = [Float](repeating: 1, count: content.runs.count)
        for (element, style, range) in content.elements where element !== node && !range.isEmpty {
            let opacity = svgOpacity(style["opacity"])
            guard opacity < 1 else { continue }
            for position in owners[range.lowerBound]...owners[range.upperBound - 1] {
                opacities[position] *= opacity
            }
        }
        drawDecorations([.underline, .overline], of: layout, bounds: bounds)
        for (position, run) in content.runs.enumerated() where isVisible(run.style) {
            composite(opacities[position]) {
                draw(glyphs[position], of: layout, style: run.style, bounds: bounds)
            }
        }
        drawDecorations([.strike], of: layout, bounds: bounds)
    }

    private func draw(
        _ glyphs: [SVGTextLayout.Glyph],
        of layout: SVGTextLayout,
        style: ComputedStyle,
        bounds: CGRect
    ) {
        guard !glyphs.isEmpty else { return }
        var style = style
        // The rule applies to shapes. Glyphs that overlap do not cut holes in each other.
        style["fill-rule"] = nil
        lazy var outline = layout.outline(of: glyphs)
        paint(style) {
            let opacity = svgOpacity(style["fill-opacity"])
            switch brush("fill", style: style, bounds: bounds) {
            case .none: return
            case .color(let color): show(glyphs, of: layout, color: color.multiplied(by: opacity))
            default:
                fill(outline, style: style, bounds: bounds)
                // A glyph with colors of its own has no outline to paint.
                let colored = glyphs.filter { $0.font.hasColorGlyphs }
                show(colored, of: layout, color: Color(0, 0, 0, opacity))
            }
        } stroke: {
            guard (style["stroke"] ?? "none") != "none" else { return }
            stroke(outline, of: nil, style: style, bounds: bounds)
        }
    }

    /// Draws glyphs through Core Text, which also paints fonts with colors.
    private func show(_ glyphs: [SVGTextLayout.Glyph], of layout: SVGTextLayout, color: Color) {
        guard !glyphs.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldSubpixelPositionFonts(true)
        context.setShouldSubpixelQuantizeFonts(false)
        context.setShouldSmoothFonts(false)
        context.setFillColor(color.cgColor)
        context.textMatrix = .identity

        func show(_ font: CTFont, _ ids: [CGGlyph], _ positions: [CGPoint]) {
            context.saveGState()
            // Glyph outlines point up.
            context.scaleBy(x: 1, y: -1)
            if font.hasColorGlyphs { context.setAlpha(CGFloat(color.w)) }
            GlyphStyle(font).draw(ids, of: font, at: positions, color: color.cgColor, in: context)
            context.restoreGState()
        }

        var font: CTFont?
        var ids: [CGGlyph] = []
        var positions: [CGPoint] = []
        func flush() {
            if let font, !ids.isEmpty { show(font, ids, positions) }
            ids.removeAll(keepingCapacity: true)
            positions.removeAll(keepingCapacity: true)
        }
        for glyph in glyphs {
            let character = layout.characters[glyph.character]
            let localX =
                glyph.offset.x - (character.isVertical && character.isUpright ? character.inlineWidth / 2 : 0)
            let localY = glyph.offset.y + character.baseline
            guard character.rotation == 0, character.stretch == 1 else {
                flush()
                context.saveGState()
                context.concatenate(character.space)
                let scaleX = (character.isVertical && character.isUpright) ? 1.0 : character.stretch
                let scaleY = (character.isVertical && character.isUpright) ? character.stretch : 1.0
                context.scaleBy(x: scaleX, y: scaleY)
                show(glyph.font, [glyph.id], [CGPoint(x: localX, y: -localY)])
                context.restoreGState()
                continue
            }
            if font !== glyph.font {
                flush()
                font = glyph.font
            }
            ids.append(glyph.id)
            positions.append(CGPoint(x: character.origin.x + localX, y: -(character.origin.y + localY)))
        }
        flush()
    }

    // MARK: Decorations

    fileprivate enum Decoration: String {
        case underline
        case overline
        case strike = "line-through"
    }

    fileprivate enum DecorationStyle: String {
        case solid, double, dotted, dashed, wavy

        init(_ raw: String?) {
            guard let raw else {
                self = .solid
                return
            }
            self = Self(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .solid
        }
    }

    /// CSS Text Decoration 4 §2. The element that declares a line also paints it below all of its text.
    private func drawDecorations(_ kinds: [Decoration], of layout: SVGTextLayout, bounds: CGRect) {
        let scale = max(hypot(context.ctm.c, context.ctm.d), .leastNormalMagnitude)
        for (_, style, range) in layout.content.elements.reversed() where !range.isEmpty {
            guard let declared = style["text-decoration-line"] ?? style["text-decoration"], isVisible(style)
            else { continue }
            let lines = splitWhitespace(declared.lowercased())
            let decorationStyle = decorationPaintStyle(style)
            let lineStyle = DecorationStyle(style["text-decoration-style"])
            for kind in kinds where lines.contains(kind.rawValue) {
                let path = layout.line(
                    range,
                    frame(of: kind, style: style),
                    style: lineStyle,
                    kind: kind,
                    scale: scale
                )
                paint(decorationStyle) {
                    fill(path, style: decorationStyle, bounds: bounds)
                } stroke: {
                    stroke(path, of: nil, style: decorationStyle, bounds: bounds)
                }
            }
        }
    }

    /// Applies `text-decoration-color` when set to a valid explicit color; otherwise
    /// falls back to the element's own `fill`/`stroke` (including `currentcolor`).
    private func decorationPaintStyle(_ style: ComputedStyle) -> ComputedStyle {
        guard let raw = style["text-decoration-color"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty, raw.lowercased() != "currentcolor"
        else { return style }
        let ink = style["color"].flatMap(parseColor) ?? resources.currentColor
        guard parseColor(raw, currentColor: ink) != nil else { return style }
        var resolved = style
        resolved["fill"] = raw
        if let stroke = resolved["stroke"], stroke != "none" {
            resolved["stroke"] = raw
        }
        return resolved
    }

    /// The top of a line relative to the baseline, and its thickness, as whole bitmap pixels.
    private func frame(of kind: Decoration, style: ComputedStyle) -> (top: Double, thickness: Double) {
        let size = fragment.fontSize(style)
        let cascade = Box.cascade(style: style, size: size, fonts: fragment.fonts)
        let lengths = fragment.lengths(style)
        let scale = max(hypot(context.ctm.c, context.ctm.d), .leastNormalMagnitude)
        let pixels = size * scale / 10
        let thickness: Double
        let requested =
            style["text-decoration-thickness"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if requested == "from-font", CTFontGetUnderlineThickness(cascade.primary) > 0 {
            thickness = max(1, (CTFontGetUnderlineThickness(cascade.primary) * scale).rounded()) / scale
        } else if !requested.isEmpty, requested != "auto",
            let resolved = lengths.resolve(requested, basis: size)?.layoutUnit(), resolved >= 0
        {
            thickness = max(1, (resolved * scale).rounded()) / scale
        } else {
            thickness = max(1, pixels.rounded(.down)) / scale
        }
        switch kind {
        case .underline:
            let rawOffset =
                style["text-underline-offset"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            let top: Double
            if !rawOffset.isEmpty, rawOffset != "auto",
                let offset = lengths.resolve(rawOffset, basis: size)?.layoutUnit()
            {
                top = (offset * scale).rounded() / scale
            } else {
                top = max(1, (pixels / 2).rounded(.up)) / scale
            }
            return (top, thickness)
        case .overline: return (-cascade.metrics(scale: 1).ascent, thickness)
        case .strike: return (-CTFontGetXHeight(cascade.primary) * 0.35, thickness)
        }
    }
}

extension SVGTextLayout {
    func outline(of glyphs: [Glyph]) -> CGPath {
        let path = CGMutablePath()
        for glyph in glyphs {
            let character = characters[glyph.character]
            let localX =
                glyph.offset.x - (character.isVertical && character.isUpright ? character.inlineWidth / 2 : 0)
            let localY = glyph.offset.y + character.baseline
            let scaleX = (character.isVertical && character.isUpright) ? 1.0 : character.stretch
            let scaleY = (character.isVertical && character.isUpright) ? character.stretch : 1.0
            let transform = CGAffineTransform(
                a: 1,
                b: 0,
                c: 0,
                d: -1,
                tx: localX,
                ty: localY
            )
            .concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
            .concatenating(character.space)
            if let outline = GlyphStyle(glyph.font).outline(of: glyph.id, in: glyph.font) {
                path.addPath(outline, transform: transform)
            }
        }
        return path
    }

    /// A line along the characters of a range. Adjacent parts join without a seam.
    fileprivate func line(
        _ range: Range<Int>,
        _ frame: (top: Double, thickness: Double),
        style: SVGRenderer.DecorationStyle = .solid,
        kind: SVGRenderer.Decoration = .underline,
        scale: Double = 1
    ) -> CGPath {
        if writingMode.isVertical {
            return verticalLine(range, frame, style: style, kind: kind, scale: scale)
        }
        let path = CGMutablePath()
        var pending: CGRect?
        func emit(_ rect: CGRect, transform: CGAffineTransform? = nil) {
            let segment = decorationPath(for: rect, style: style, kind: kind, scale: scale)
            if let transform {
                path.addPath(segment, transform: transform)
            } else {
                path.addPath(segment)
            }
        }
        func flush() {
            if let pending { emit(pending) }
            pending = nil
        }
        let visible = range.map { characters[$0] }.filter { $0.startsCluster && $0.isRendered }
        for character in visible.sorted(by: { $0.origin.x < $1.origin.x }) {
            let part = CGRect(
                x: 0,
                y: character.baseline + frame.top,
                width: character.advance,
                height: frame.thickness
            )
            guard character.rotation == 0 else {
                emit(part, transform: character.space)
                continue
            }
            let placed = part.offsetBy(dx: character.origin.x, dy: character.origin.y)
            if let line = pending, line.minY == placed.minY, abs(line.maxX - placed.minX) < 0.01 {
                pending = line.union(placed)
            } else {
                flush()
                pending = placed
            }
        }
        flush()
        return path
    }

    /// Vertical text decoration line (underline on line-under edge, overline on line-over edge,
    /// line-through down the central axis) running along the vertical inline progression.
    private func verticalLine(
        _ range: Range<Int>,
        _ frame: (top: Double, thickness: Double),
        style: SVGRenderer.DecorationStyle,
        kind: SVGRenderer.Decoration,
        scale: Double
    ) -> CGPath {
        let path = CGMutablePath()
        var pending: CGRect?
        func emitVertical(_ rect: CGRect) {
            guard rect.width > 0, rect.height > 0 else { return }
            let horizontal = CGRect(x: 0, y: 0, width: rect.height, height: rect.width)
            let segment = decorationPath(for: horizontal, style: style, kind: kind, scale: scale)
            // Rotate +90° clockwise around top-right of `rect` so horizontal [0..span] x [0..thickness]
            // maps onto vertical [rect.minX..rect.maxX] x [rect.minY..rect.maxY].
            let transform = CGAffineTransform(
                a: 0,
                b: 1,
                c: -1,
                d: 0,
                tx: rect.maxX,
                ty: rect.minY
            )
            path.addPath(segment, transform: transform)
        }
        func flush() {
            if let pending { emitVertical(pending) }
            pending = nil
        }
        let visible = range.map { characters[$0] }.filter { $0.startsCluster && $0.isRendered }
        let overIsRight = writingMode != .sidewaysLR
        for character in visible.sorted(by: { $0.origin.y < $1.origin.y }) {
            let halfExtent = max(character.ascent + character.descent, character.inlineWidth) / 2
            let xOffset: Double
            switch kind {
            case .strike:
                xOffset = -frame.thickness / 2
            case .overline:
                xOffset = overIsRight ? halfExtent : -halfExtent - frame.thickness
            case .underline:
                xOffset = overIsRight ? -halfExtent - frame.thickness : halfExtent
            }
            let placed = CGRect(
                x: character.origin.x + xOffset,
                y: character.origin.y,
                width: frame.thickness,
                height: character.advance
            )
            if let line = pending, abs(line.minX - placed.minX) < 0.01, abs(line.maxY - placed.minY) < 0.01 {
                pending = line.union(placed)
            } else {
                flush()
                pending = placed
            }
        }
        flush()
        return path
    }
}

private func decorationPath(
    for rect: CGRect,
    style: SVGRenderer.DecorationStyle,
    kind: SVGRenderer.Decoration,
    scale: Double
) -> CGPath {
    let path = CGMutablePath()
    guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0,
        scale.isFinite, scale > 0
    else { return path }

    switch style {
    case .solid:
        path.addRect(rect)

    case .double:
        path.addRect(rect)
        let spread = (rect.height * scale + 1) / scale
        path.addRect(rect.offsetBy(dx: 0, dy: kind == .overline ? -spread : spread))

    case .dotted, .dashed:
        let widthPx = max(1, (rect.height * scale).rounded())
        let size = widthPx / scale
        let isDotted = style == .dotted
        let dash = (isDotted ? widthPx : widthPx * (widthPx >= 3 ? 2 : 3)) / scale
        let gap = (isDotted || widthPx >= 3 ? widthPx : widthPx * 2) / scale
        let step = dash + gap
        let isRound = isDotted && widthPx > 3
        let top = rect.midY - size / 2
        guard step.isFinite, step > 0 else {
            path.addRect(rect)
            return path
        }
        var offset = 0.0
        while offset < rect.width {
            let length = min(dash, rect.width - offset)
            let x = rect.minX + offset
            guard x.isFinite, length > 0 else { break }
            let mark = CGRect(x: x, y: top, width: length, height: size)
            if isRound {
                if length >= size * 0.99 {
                    path.addEllipse(in: mark)
                } else {
                    path.addRoundedRect(in: mark, cornerWidth: length / 2, cornerHeight: size / 2)
                }
            } else {
                path.addRect(mark)
            }
            let next = offset + step
            guard next > offset else { break }
            offset = next
        }

    case .wavy:
        let thicknessPx = max(1, rect.height * scale)
        let idealPeriod = (1 + 2 * (2 * thicknessPx + 0.5).rounded()) / scale
        let reach = (0.5 + (3 * thicknessPx + 0.5).rounded()) / scale
        guard idealPeriod.isFinite, idealPeriod > 0, reach.isFinite else {
            path.addRect(rect)
            return path
        }
        let rawPeriods = (rect.width / idealPeriod).rounded()
        guard rawPeriods.isFinite, rawPeriods < Double(Int.max / 2) else {
            path.addRect(rect)
            return path
        }
        let count = max(1, Int(rawPeriods))
        let period = rect.width / Double(count)
        let spread = (thicknessPx + 1) / scale
        let midY =
            switch kind {
            case .strike: rect.midY
            case .overline: rect.midY - spread
            case .underline: rect.midY + spread
            }
        let center = CGMutablePath()
        center.move(to: CGPoint(x: rect.minX, y: midY))
        for i in 0..<count {
            let x0 = rect.minX + Double(i) * period
            center.addCurve(
                to: CGPoint(x: x0 + period, y: midY),
                control1: CGPoint(x: x0 + period * 0.5, y: midY + reach),
                control2: CGPoint(x: x0 + period * 0.5, y: midY - reach)
            )
        }
        return center.copy(
            strokingWithWidth: rect.height,
            lineCap: .butt,
            lineJoin: .round,
            miterLimit: 2
        )
    }

    return path
}

extension CTFont {
    fileprivate var hasColorGlyphs: Bool { CTFontGetSymbolicTraits(self).contains(.traitColorGlyphs) }
}
