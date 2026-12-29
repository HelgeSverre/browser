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
                drawEmphasis(run, in: layout)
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

    /// CSS Text Decoration 4 §2.5 `text-decoration-skip-ink` keyword.
    fileprivate enum SVGDecorationSkipInk: String, CaseIterable {
        case auto
        case none
        case all

        init(_ raw: String?) {
            let keyword = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self =
                Self.allCases.first { keyword.caseInsensitiveCompare($0.rawValue) == .orderedSame }
                ?? .auto
        }
    }

    /// CSS Text Decoration 4 §2.3 `text-underline-position` keyword/combination.
    fileprivate enum SVGUnderlinePosition: Equatable {
        case auto
        case fromFont
        case under
        case left
        case right
        case fromFontLeft
        case fromFontRight
        case underLeft
        case underRight

        enum VerticalSide: Equatable {
            case left
            case right
        }

        var isFromFont: Bool {
            self == .fromFont || self == .fromFontLeft || self == .fromFontRight
        }

        var isUnder: Bool {
            self == .under || self == .underLeft || self == .underRight
        }

        var verticalSide: VerticalSide? {
            switch self {
            case .left, .fromFontLeft, .underLeft: return .left
            case .right, .fromFontRight, .underRight: return .right
            default: return nil
            }
        }

        init(_ raw: String?) {
            guard let raw else {
                self = .auto
                return
            }
            let tokens = splitWhitespace(raw)
            guard !tokens.isEmpty, tokens.count <= 2 else {
                self = .auto
                return
            }
            var hasAuto = false
            var hasFromFont = false
            var hasUnder = false
            var side: VerticalSide?
            for token in tokens {
                if token.caseInsensitiveCompare("auto") == .orderedSame {
                    hasAuto = true
                } else if token.caseInsensitiveCompare("from-font") == .orderedSame {
                    guard !hasFromFont, !hasUnder else {
                        self = .auto
                        return
                    }
                    hasFromFont = true
                } else if token.caseInsensitiveCompare("under") == .orderedSame {
                    guard !hasUnder, !hasFromFont else {
                        self = .auto
                        return
                    }
                    hasUnder = true
                } else if token.caseInsensitiveCompare("left") == .orderedSame {
                    guard side == nil else {
                        self = .auto
                        return
                    }
                    side = .left
                } else if token.caseInsensitiveCompare("right") == .orderedSame {
                    guard side == nil else {
                        self = .auto
                        return
                    }
                    side = .right
                } else {
                    self = .auto
                    return
                }
            }
            if hasAuto {
                self = .auto
                return
            }
            switch (hasFromFont, hasUnder, side) {
            case (true, false, .left): self = .fromFontLeft
            case (true, false, .right): self = .fromFontRight
            case (true, false, nil): self = .fromFont
            case (false, true, .left): self = .underLeft
            case (false, true, .right): self = .underRight
            case (false, true, nil): self = .under
            case (false, false, .left): self = .left
            case (false, false, .right): self = .right
            default: self = .auto
            }
        }
    }

    /// CSS Text Decoration 4 §2. The element that declares a line also paints it below all of its text.
    private func drawDecorations(_ kinds: [Decoration], of layout: SVGTextLayout, bounds: CGRect) {
        let scale = max(hypot(context.ctm.c, context.ctm.d), .leastNormalMagnitude)
        var visibleUnits = [Bool](repeating: false, count: layout.content.units.count)
        for run in layout.content.runs where isVisible(run.style) {
            for index in run.range where index < visibleUnits.count {
                visibleUnits[index] = true
            }
        }
        for (_, style, range) in layout.content.elements.reversed() where !range.isEmpty {
            guard let declared = style["text-decoration-line"] ?? style["text-decoration"], isVisible(style)
            else { continue }
            let lines = splitWhitespace(declared.lowercased())
            let decorationStyle = decorationPaintStyle(style)
            let lineStyle = DecorationStyle(style["text-decoration-style"])
            let skipInk = SVGDecorationSkipInk(style["text-decoration-skip-ink"])
            let underlinePosition = SVGUnderlinePosition(style["text-underline-position"])
            lazy var rangeGlyphs: [SVGTextLayout.Glyph] = layout.glyphs.filter { glyph in
                let index = glyph.character
                return range.contains(index) && index < visibleUnits.count && visibleUnits[index]
                    && layout.characters[index].isRendered
            }
            lazy var inkOutline: CGPath? = {
                guard !rangeGlyphs.isEmpty else { return nil }
                let outline = layout.outline(of: rangeGlyphs)
                return outline.isEmpty ? nil : outline
            }()
            for kind in kinds where lines.contains(kind.rawValue) {
                // CSS Text Decoration 4 §2.5: `skip-ink: all` suppresses underline/overline, never line-through.
                if kind != .strike, skipInk == .all, !rangeGlyphs.isEmpty {
                    continue
                }
                let metrics = frame(of: kind, style: style, underlinePosition: underlinePosition)
                let path = layout.line(
                    range,
                    (metrics.top, metrics.thickness),
                    style: lineStyle,
                    kind: kind,
                    scale: scale,
                    underlinePosition: underlinePosition,
                    verticalUnderlineOffset: metrics.verticalUnderlineOffset,
                    inkOutline: (kind != .strike && skipInk == .auto) ? inkOutline : nil
                )
                guard !path.isEmpty else { continue }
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

    /// The top of a line relative to the baseline, its thickness, and vertical underline offset, as whole bitmap pixels.
    private func frame(
        of kind: Decoration,
        style: ComputedStyle,
        underlinePosition: SVGUnderlinePosition
    ) -> (top: Double, thickness: Double, verticalUnderlineOffset: Double) {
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
            let explicitOffset: Double?
            if !rawOffset.isEmpty, rawOffset != "auto",
                let offset = lengths.resolve(rawOffset, basis: size)?.layoutUnit()
            {
                explicitOffset = offset
            } else {
                explicitOffset = nil
            }
            let metrics = cascade.metrics(scale: 1)
            let top: Double
            if underlinePosition.isFromFont {
                let fontOffset = -CTFontGetUnderlinePosition(cascade.primary)
                top = ((fontOffset + (explicitOffset ?? 0)) * scale).rounded() / scale
            } else if underlinePosition.isUnder {
                top = ((metrics.descent + (explicitOffset ?? 0)) * scale).rounded() / scale
            } else if let explicitOffset {
                top = (explicitOffset * scale).rounded() / scale
            } else {
                top = max(1, (pixels / 2).rounded(.up)) / scale
            }
            let verticalOffset = explicitOffset.map { ($0 * scale).rounded() / scale } ?? 0
            return (top, thickness, verticalOffset)
        case .overline: return (-cascade.metrics(scale: 1).ascent, thickness, 0)
        case .strike: return (-CTFontGetXHeight(cascade.primary) * 0.35, thickness, 0)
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
        scale: Double = 1,
        underlinePosition: SVGRenderer.SVGUnderlinePosition = .auto,
        verticalUnderlineOffset: Double = 0,
        inkOutline: CGPath? = nil
    ) -> CGPath {
        if writingMode.isVertical {
            return verticalLine(
                range,
                frame,
                style: style,
                kind: kind,
                scale: scale,
                underlinePosition: underlinePosition,
                verticalUnderlineOffset: verticalUnderlineOffset,
                inkOutline: inkOutline
            )
        }
        let path = CGMutablePath()
        var pending: CGRect?
        func emit(_ rect: CGRect, transform: CGAffineTransform? = nil) {
            guard rect.width > 0, rect.height > 0 else { return }
            if let inkOutline {
                let targetOutline: CGPath
                if let transform {
                    var inv = transform.inverted()
                    targetOutline = inkOutline.copy(using: &inv) ?? inkOutline
                } else {
                    targetOutline = inkOutline
                }
                let band = decorationBand(
                    for: rect.minY...rect.maxY,
                    thickness: rect.height,
                    style: style,
                    kind: kind,
                    scale: scale,
                    flipDirection: false
                )
                let pad = max(1.0 / scale, rect.height)
                let gaps = svgDecorationInkGaps(
                    in: targetOutline,
                    verticalBand: false,
                    band: band,
                    pad: pad,
                    clip: rect.minX...rect.maxX
                )
                for seg in subtractInkGaps(gaps, from: rect.minX...rect.maxX) {
                    let segRect = CGRect(
                        x: seg.lowerBound,
                        y: rect.minY,
                        width: seg.upperBound - seg.lowerBound,
                        height: rect.height
                    )
                    guard segRect.width > 0 else { continue }
                    let segment = decorationPath(for: segRect, style: style, kind: kind, scale: scale)
                    if let transform {
                        path.addPath(segment, transform: transform)
                    } else {
                        path.addPath(segment)
                    }
                }
                return
            }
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

    /// Vertical text decoration line (underline on line-under edge or `left`/`right` per
    /// `text-underline-position`, overline on opposite edge, line-through down the central axis)
    /// running along the vertical inline progression.
    private func verticalLine(
        _ range: Range<Int>,
        _ frame: (top: Double, thickness: Double),
        style: SVGRenderer.DecorationStyle,
        kind: SVGRenderer.Decoration,
        scale: Double,
        underlinePosition: SVGRenderer.SVGUnderlinePosition,
        verticalUnderlineOffset: Double,
        inkOutline: CGPath?
    ) -> CGPath {
        let path = CGMutablePath()
        var pending: CGRect?
        func emitVerticalSegment(_ rect: CGRect) {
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
        func emitVertical(_ rect: CGRect) {
            guard rect.width > 0, rect.height > 0 else { return }
            if let inkOutline {
                let band = decorationBand(
                    for: rect.minX...rect.maxX,
                    thickness: rect.width,
                    style: style,
                    kind: kind,
                    scale: scale,
                    flipDirection: true
                )
                let pad = max(1.0 / scale, rect.width)
                let gaps = svgDecorationInkGaps(
                    in: inkOutline,
                    verticalBand: true,
                    band: band,
                    pad: pad,
                    clip: rect.minY...rect.maxY
                )
                for seg in subtractInkGaps(gaps, from: rect.minY...rect.maxY) {
                    let segRect = CGRect(
                        x: rect.minX,
                        y: seg.lowerBound,
                        width: rect.width,
                        height: seg.upperBound - seg.lowerBound
                    )
                    emitVerticalSegment(segRect)
                }
                return
            }
            emitVerticalSegment(rect)
        }
        func flush() {
            if let pending { emitVertical(pending) }
            pending = nil
        }
        let visible = range.map { characters[$0] }.filter { $0.startsCluster && $0.isRendered }
        let overIsRight = writingMode != .sidewaysLR
        // CSS Text Decoration 4 §2.3: explicit `left`/`right` places underline on that physical side;
        // if that puts underline on the over side, overline moves to the opposite side.
        let underlineOnRight: Bool
        switch underlinePosition.verticalSide {
        case .left: underlineOnRight = false
        case .right: underlineOnRight = true
        case nil: underlineOnRight = !overIsRight
        }
        for character in visible.sorted(by: { $0.origin.y < $1.origin.y }) {
            let halfExtent = max(character.ascent + character.descent, character.inlineWidth) / 2
            let xOffset: Double
            switch kind {
            case .strike:
                xOffset = -frame.thickness / 2
            case .underline:
                if underlineOnRight {
                    xOffset = halfExtent + verticalUnderlineOffset
                } else {
                    xOffset = -halfExtent - frame.thickness - verticalUnderlineOffset
                }
            case .overline:
                if underlineOnRight {
                    xOffset = -halfExtent - frame.thickness
                } else {
                    xOffset = halfExtent
                }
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

/// Computes the full cross-axis band covered by a decoration style (including double/wavy spread).
private func decorationBand(
    for base: ClosedRange<Double>,
    thickness: Double,
    style: SVGRenderer.DecorationStyle,
    kind: SVGRenderer.Decoration,
    scale: Double,
    flipDirection: Bool
) -> ClosedRange<Double> {
    switch style {
    case .solid, .dotted, .dashed:
        return base
    case .double:
        let spread = (thickness * scale + 1) / scale
        let shiftPositive = (kind == .overline) == flipDirection
        if shiftPositive {
            return base.lowerBound...(base.upperBound + spread)
        }
        return (base.lowerBound - spread)...base.upperBound
    case .wavy:
        let thicknessPx = max(1, thickness * scale)
        let reach = (0.5 + (3 * thicknessPx + 0.5).rounded()) / scale
        let spread = (thicknessPx + 1) / scale
        let mid = (base.lowerBound + base.upperBound) / 2
        let centerOffset: Double
        switch kind {
        case .strike: centerOffset = 0
        case .overline: centerOffset = flipDirection ? spread : -spread
        case .underline: centerOffset = flipDirection ? -spread : spread
        }
        let waveMid = mid + centerOffset
        // Cubic Bezier with symmetric opposite control points ±reach peaks at (√3 / 6) * reach ≈ 0.289 * reach.
        let halfSpan = reach * 0.3 + thickness / 2
        return (waveMid - halfSpan)...(waveMid + halfSpan)
    }
}

/// Computes merged inline intervals where `path` (in SVG user space) intersects the cross-axis `band`,
/// expanded by `pad` and clamped to `clip`.
private func svgDecorationInkGaps(
    in path: CGPath,
    verticalBand: Bool,
    band: ClosedRange<Double>,
    pad: Double,
    clip: ClosedRange<Double>
) -> [ClosedRange<Double>] {
    let bounds = path.boundingBoxOfPath
    guard !bounds.isNull, !bounds.isEmpty else { return [] }
    let pathCrossMin = verticalBand ? bounds.minX : bounds.minY
    let pathCrossMax = verticalBand ? bounds.maxX : bounds.maxY
    guard pathCrossMax >= band.lowerBound, pathCrossMin <= band.upperBound else { return [] }

    var raw: [ClosedRange<Double>] = []
    let scanlines = [band.lowerBound, (band.lowerBound + band.upperBound) / 2, band.upperBound]
    var crossings: [[(inline: Double, dir: Int)]] = [[], [], []]
    var current = CGPoint.zero
    var subpathStart = CGPoint.zero

    func recordSegment(_ a: CGPoint, _ b: CGPoint) {
        let ca = verticalBand ? a.x : a.y
        let cb = verticalBand ? b.x : b.y
        let ia = verticalBand ? a.y : a.x
        let ib = verticalBand ? b.y : b.x
        let loC = min(ca, cb)
        let hiC = max(ca, cb)
        guard hiC >= band.lowerBound, loC <= band.upperBound else { return }
        if ca == cb {
            raw.append(min(ia, ib)...max(ia, ib))
            return
        }
        let dc = cb - ca
        let t0 = max(0.0, min(1.0, (band.lowerBound - ca) / dc))
        let t1 = max(0.0, min(1.0, (band.upperBound - ca) / dc))
        let i0 = ia + (ib - ia) * t0
        let i1 = ia + (ib - ia) * t1
        raw.append(min(i0, i1)...max(i0, i1))
        for idx in 0..<scanlines.count {
            let s = scanlines[idx]
            if (ca <= s && cb > s) || (cb <= s && ca > s) {
                let t = (s - ca) / dc
                crossings[idx].append((ia + (ib - ia) * t, cb > ca ? 1 : -1))
            }
        }
    }

    path.applyWithBlock { pointer in
        let element = pointer.pointee
        let points = element.points
        switch element.type {
        case .moveToPoint:
            current = points[0]
            subpathStart = current
        case .addLineToPoint:
            recordSegment(current, points[0])
            current = points[0]
        case .addQuadCurveToPoint:
            let p0 = current
            let p1 = points[0]
            let p2 = points[1]
            var prev = p0
            for step in 1...8 {
                let t = Double(step) / 8.0
                let u = 1.0 - t
                let next = CGPoint(
                    x: u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
                    y: u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y
                )
                recordSegment(prev, next)
                prev = next
            }
            current = p2
        case .addCurveToPoint:
            let p0 = current
            let p1 = points[0]
            let p2 = points[1]
            let p3 = points[2]
            var prev = p0
            for step in 1...8 {
                let t = Double(step) / 8.0
                let u = 1.0 - t
                let next = CGPoint(
                    x: u * u * u * p0.x + 3 * u * u * t * p1.x + 3 * u * t * t * p2.x + t * t * t * p3.x,
                    y: u * u * u * p0.y + 3 * u * u * t * p1.y + 3 * u * t * t * p2.y + t * t * t * p3.y
                )
                recordSegment(prev, next)
                prev = next
            }
            current = p3
        case .closeSubpath:
            if current != subpathStart { recordSegment(current, subpathStart) }
            current = subpathStart
        @unknown default:
            break
        }
    }

    for list in crossings where list.count >= 2 {
        let sorted = list.sorted { $0.inline < $1.inline }
        var winding = 0
        for idx in 0..<(sorted.count - 1) {
            winding += sorted[idx].dir
            if winding != 0, sorted[idx + 1].inline > sorted[idx].inline {
                raw.append(sorted[idx].inline...sorted[idx + 1].inline)
            }
        }
    }

    var clipped: [ClosedRange<Double>] = []
    clipped.reserveCapacity(raw.count)
    for interval in raw {
        let lo = max(clip.lowerBound, interval.lowerBound - pad)
        let hi = min(clip.upperBound, interval.upperBound + pad)
        if hi > lo { clipped.append(lo...hi) }
    }
    return mergeInkGaps(clipped)
}

private func mergeInkGaps(_ intervals: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
    guard intervals.count > 1 else { return intervals }
    let sorted = intervals.sorted { $0.lowerBound < $1.lowerBound }
    var merged = [sorted[0]]
    for next in sorted.dropFirst() {
        let last = merged[merged.count - 1]
        if next.lowerBound <= last.upperBound {
            merged[merged.count - 1] = last.lowerBound...max(last.upperBound, next.upperBound)
        } else {
            merged.append(next)
        }
    }
    return merged
}

private func subtractInkGaps(
    _ gaps: [ClosedRange<Double>],
    from range: ClosedRange<Double>
) -> [ClosedRange<Double>] {
    guard !gaps.isEmpty else { return [range] }
    var result: [ClosedRange<Double>] = []
    var cursor = range.lowerBound
    for gap in gaps {
        if gap.lowerBound > cursor {
            result.append(cursor...min(gap.lowerBound, range.upperBound))
        }
        cursor = max(cursor, gap.upperBound)
        if cursor >= range.upperBound { break }
    }
    if cursor < range.upperBound {
        result.append(cursor...range.upperBound)
    }
    return result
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
