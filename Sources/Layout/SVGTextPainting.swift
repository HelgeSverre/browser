import CSS
import CoreGraphics
import CoreText
import DOM
import Foundation
import Graphics

extension SVGRenderer {
    /// SVG 2 §11. Paints the characters where `SVGTextLayout` places them.
    func drawText(_ node: Node, style: [String: String]) {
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
        style: [String: String],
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
        // Glyph outlines point up.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)

        func show(_ font: CTFont, _ ids: [CGGlyph], _ positions: [CGPoint]) {
            guard font.hasColorGlyphs else {
                CTFontDrawGlyphs(font, ids, positions, ids.count, context)
                return
            }
            context.saveGState()
            context.setAlpha(CGFloat(color.w))
            CTFontDrawGlyphs(font, ids, positions, ids.count, context)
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
            let y = glyph.offset.y + character.baseline
            guard character.rotation == 0, character.stretch == 1 else {
                flush()
                context.saveGState()
                context.concatenate(character.space)
                context.scaleBy(x: character.stretch, y: 1)
                show(glyph.font, [glyph.id], [CGPoint(x: glyph.offset.x, y: -y)])
                context.restoreGState()
                continue
            }
            if font !== glyph.font {
                flush()
                font = glyph.font
            }
            ids.append(glyph.id)
            positions.append(CGPoint(x: character.origin.x + glyph.offset.x, y: -(character.origin.y + y)))
        }
        flush()
    }

    // MARK: Decorations

    private enum Decoration: String {
        case underline
        case overline
        case strike = "line-through"
    }

    /// CSS Text Decoration 4 §2. The element that declares a line also paints it below all of its text.
    private func drawDecorations(_ kinds: [Decoration], of layout: SVGTextLayout, bounds: CGRect) {
        for (_, style, range) in layout.content.elements.reversed() where !range.isEmpty {
            guard let declared = style["text-decoration-line"] ?? style["text-decoration"], isVisible(style)
            else { continue }
            let lines = splitWhitespace(declared.lowercased())
            for kind in kinds where lines.contains(kind.rawValue) {
                let path = layout.line(range, frame(of: kind, style: style))
                paint(style) {
                    fill(path, style: style, bounds: bounds)
                } stroke: {
                    stroke(path, of: nil, style: style, bounds: bounds)
                }
            }
        }
    }

    /// The top of a line relative to the baseline, and its thickness, as whole bitmap pixels.
    private func frame(of kind: Decoration, style: [String: String]) -> (top: Double, thickness: Double) {
        let size = fragment.fontSize(style)
        let cascade = Box.cascade(style: style, size: size, fonts: fragment.fonts)
        let scale = max(hypot(context.ctm.c, context.ctm.d), .leastNormalMagnitude)
        let pixels = size * scale / 10
        let thickness = max(1, pixels.rounded(.down)) / scale
        switch kind {
        case .underline: return (max(1, (pixels / 2).rounded(.up)) / scale, thickness)
        case .overline: return (-cascade.metrics(scale: 1).ascent, thickness)
        case .strike: return (-CTFontGetXHeight(cascade.primary) * 0.35, thickness)
        }
    }
}

extension SVGTextLayout {
    fileprivate func outline(of glyphs: [Glyph]) -> CGPath {
        let path = CGMutablePath()
        for glyph in glyphs {
            let character = characters[glyph.character]
            var transform = CGAffineTransform(
                a: 1,
                b: 0,
                c: 0,
                d: -1,
                tx: glyph.offset.x,
                ty: glyph.offset.y + character.baseline
            )
            .concatenating(CGAffineTransform(scaleX: character.stretch, y: 1))
            .concatenating(character.space)
            if let outline = CTFontCreatePathForGlyph(glyph.font, glyph.id, &transform) {
                path.addPath(outline)
            }
        }
        return path
    }

    /// A line along the characters of a range. Adjacent parts join without a seam.
    fileprivate func line(_ range: Range<Int>, _ frame: (top: Double, thickness: Double)) -> CGPath {
        let path = CGMutablePath()
        var pending: CGRect?
        func flush() {
            if let pending { path.addRect(pending) }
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
                path.addRect(part, transform: character.space)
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
}

extension CTFont {
    fileprivate var hasColorGlyphs: Bool { CTFontGetSymbolicTraits(self).contains(.traitColorGlyphs) }
}
