import CoreText
import Foundation
import ObjectiveC

/// CSS Fonts 4 §2.8. What text needs in addition to its font when the family has no face or glyphs for
/// the requested style.
package struct FontSynthesis: Hashable, Sendable {
    /// The width that emboldening adds to a stem.
    package var boldness: CGFloat = 0
    /// How far a point one unit above the baseline moves to the right.
    package var slant: CGFloat = 0
    /// The slant of upright glyphs that Core Text substitutes when the font itself is slanted.
    package var fallbackSlant: CGFloat = 0
    /// The size of small capitals as a fraction of the requested size, for a font that is reduced by it and
    /// draws every letter as a capital.
    package var capitalScale: CGFloat?
    /// The size of synthesized subscript/superscript glyphs as a fraction of the requested size,
    /// preserving the surrounding line height (CSS Fonts 4 §6.5).
    package var positionScale: CGFloat?
    /// Baseline shift in points (positive raises superscript, negative lowers subscript) in Y-up coordinates.
    package var baselineOffset: CGFloat = 0
    package var disablesKerning = false

    package init() {}

    /// Large text gets relatively thinner strokes. Skia and the browsers that use it take the same amounts.
    package static func boldness(size: CGFloat) -> CGFloat {
        let (small, large): (CGFloat, CGFloat) = (9, 36)
        let progress = (min(large, max(small, size)) - small) / (large - small)
        return size * (1 / 24 + (1 / 32 - 1 / 24) * progress)
    }

    fileprivate var changesGlyphs: Bool {
        boldness != 0 || slant != 0 || fallbackSlant != 0 || baselineOffset != 0
    }
}

/// Core Text drops unknown descriptor attributes, so the synthesis is attached to the font object. It is
/// set before the font is shared and never changes.
private final class AttachedSynthesis: NSObject, Sendable {
    let value: FontSynthesis
    init(_ value: FontSynthesis) { self.value = value }
}

private enum SynthesisKey {
    nonisolated(unsafe) static let association = UnsafeRawPointer(
        UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
    )
    /// Keeps the synthesis on runs for which Core Text substitutes another font.
    static var attribute: NSString { "FontSynthesis" }
}

private func attachedSynthesis(_ font: CTFont) -> AttachedSynthesis? {
    objc_getAssociatedObject(font, SynthesisKey.association) as? AttachedSynthesis
}

package func fontSynthesis(of font: CTFont) -> FontSynthesis? { attachedSynthesis(font)?.value }

/// Makes the font measure and draw with the synthesis. No other owner may have the font object yet.
package func attach(_ synthesis: FontSynthesis, to font: CTFont) -> CTFont {
    guard synthesis != FontSynthesis() else { return font }
    objc_setAssociatedObject(
        font,
        SynthesisKey.association,
        AttachedSynthesis(synthesis),
        .OBJC_ASSOCIATION_RETAIN
    )
    return font
}

/// The height of a line of text above and below its baseline. Small capitals and synthesized sub/super share it with the text around.
package func lineExtent(of font: CTFont) -> (ascent: CGFloat, descent: CGFloat) {
    let synthesis = fontSynthesis(of: font)
    let scale = (synthesis?.capitalScale ?? 1) * (synthesis?.positionScale ?? 1)
    return (CTFontGetAscent(font) / scale, CTFontGetDescent(font) / scale)
}

/// Core Text considers fonts equal that differ only in their synthesis.
package func haveEqualShapes(_ first: CTFont, _ second: CTFont) -> Bool {
    first == second && fontSynthesis(of: first) == fontSynthesis(of: second)
}

extension NSMutableDictionary {
    /// Adds what shaping and drawing need to know, and returns the text to shape.
    func addSynthesis(of font: CTFont, to text: String, keepsLength: Bool) -> String {
        guard let attached = attachedSynthesis(font) else { return text }
        if attached.value.disablesKerning { self[kCTKernAttributeName as NSString] = 0 }
        if attached.value.changesGlyphs { self[SynthesisKey.attribute] = attached }
        guard attached.value.capitalScale != nil else { return text }
        return keepsLength ? text.uppercasedKeepingLength : text.uppercased()
    }
}

extension String {
    /// Capitals with the same UTF-16 offsets. The few letters without such a capital stay as they are.
    fileprivate var uppercasedKeepingLength: String {
        String(
            String.UnicodeScalarView(
                unicodeScalars.flatMap { scalar -> [Unicode.Scalar] in
                    if scalar == "\u{DF}" { return ["\u{1E9E}"] }
                    let capitals = Array(scalar.properties.uppercaseMapping.unicodeScalars)
                    let length = capitals.reduce(0) { $0 + $1.utf16.count }
                    return length == scalar.utf16.count ? capitals : [scalar]
                }
            )
        )
    }
}

/// The part of a synthesis that changes how the glyphs of one run look.
package struct GlyphStyle: Hashable, Sendable {
    /// The miter limit of the emboldening stroke.
    private static let miterLimit: CGFloat = 4

    package fileprivate(set) var boldness: CGFloat = 0
    package fileprivate(set) var slant: CGFloat = 0
    package fileprivate(set) var baselineOffset: CGFloat = 0

    package var isPlain: Bool { boldness == 0 && slant == 0 && baselineOffset == 0 }

    fileprivate init() {}

    private static func hasColor(_ font: CTFont) -> Bool {
        CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
    }

    /// The style of glyphs from the font itself.
    package init(_ font: CTFont) {
        if let synthesis = fontSynthesis(of: font) { apply(synthesis, to: font) }
    }

    /// The style of a shaped run, whose font can be a substitute for the requested one.
    package init(_ run: CTRun, font: CTFont) {
        let attributes = CTRunGetAttributes(run) as NSDictionary
        guard let attached = attributes[SynthesisKey.attribute] as? AttachedSynthesis else { return }
        apply(attached.value, to: font)
        if slant == 0, attached !== attachedSynthesis(font),
            !CTFontGetSymbolicTraits(font).contains(.traitItalic)
        {
            slant = attached.value.fallbackSlant
        }
    }

    private mutating func apply(_ synthesis: FontSynthesis, to font: CTFont) {
        slant = synthesis.slant
        baselineOffset = synthesis.baselineOffset
        // The colors of a glyph have no outline to thicken.
        if synthesis.boldness != 0, !Self.hasColor(font) { boldness = synthesis.boldness }
    }

    /// Conservative bounds, in the Y-up coordinates of the glyph, of what has the given bounds unstyled.
    package func bounds(_ rect: CGRect) -> CGRect {
        guard !isPlain, !rect.isNull, !rect.isEmpty else { return rect }
        let shifted = rect.offsetBy(dx: 0, dy: baselineOffset)
        let shifts = [shifted.minY * slant, shifted.maxY * slant]
        let left = shifted.minX + min(shifts[0], shifts[1])
        let right = shifted.maxX + max(shifts[0], shifts[1])
        let reach = boldness / 2 * Self.miterLimit
        return CGRect(x: left, y: shifted.minY, width: right - left, height: shifted.height)
            .insetBy(dx: -reach, dy: -reach)
    }

    /// The outline of a glyph at the origin, in Y-up coordinates.
    package func outline(of glyph: CGGlyph, in font: CTFont) -> CGPath? {
        var skew = CGAffineTransform(a: 1, b: 0, c: slant, d: 1, tx: 0, ty: baselineOffset)
        guard let path = CTFontCreatePathForGlyph(font, glyph, &skew) else { return nil }
        guard boldness != 0 else { return path }
        let stroke = path.copy(
            strokingWithWidth: boldness,
            lineCap: .butt,
            lineJoin: .miter,
            miterLimit: Self.miterLimit
        )
        return path.union(stroke, using: .winding)
    }

    /// Draws glyphs at baseline positions into a Y-up context.
    package func draw(
        _ glyphs: [CGGlyph],
        of font: CTFont,
        at positions: [CGPoint],
        color: CGColor,
        in context: CGContext
    ) {
        guard !isPlain else { return CTFontDrawGlyphs(font, glyphs, positions, glyphs.count, context) }
        if boldness != 0, color.alpha < 1 {
            // A fill and a stroke would add up where they overlap.
            context.setFillColor(color)
            for (glyph, position) in zip(glyphs, positions) {
                var placement = CGAffineTransform(translationX: position.x, y: position.y)
                guard let path = outline(of: glyph, in: font)?.copy(using: &placement) else { continue }
                context.addPath(path)
                context.fillPath()
            }
            return
        }
        context.saveGState()
        let matrix = context.textMatrix
        if boldness != 0 {
            context.setTextDrawingMode(.fillStroke)
            context.setStrokeColor(color)
            context.setLineWidth(boldness)
            context.setLineCap(.butt)
            context.setLineJoin(.miter)
            context.setMiterLimit(Self.miterLimit)
        }
        context.textMatrix = CGAffineTransform(a: 1, b: 0, c: slant, d: 1, tx: 0, ty: 0)
        // The text matrix also applies to the positions, which must not slant.
        let upright = positions.map {
            let y = $0.y + baselineOffset
            return CGPoint(x: $0.x - y * slant, y: y)
        }
        CTFontDrawGlyphs(font, glyphs, upright, glyphs.count, context)
        context.restoreGState()
        context.textMatrix = matrix
    }
}

private func forEachRun(in line: CTLine, _ body: (CTRun, CTFont, GlyphStyle) -> Void) {
    for run in CTLineGetGlyphRuns(line) as! [CTRun] where CTRunGetGlyphCount(run) > 0 {
        guard let value = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] else { continue }
        let font = value as! CTFont
        body(run, font, GlyphStyle(run, font: font))
    }
}

extension GlyphStyle {
    /// The largest style of any run in the line.
    static func envelope(of line: CTLine) -> GlyphStyle {
        var result = GlyphStyle()
        forEachRun(in: line) { _, _, style in
            result.boldness = max(result.boldness, style.boldness)
            if abs(style.slant) > abs(result.slant) { result.slant = style.slant }
            if abs(style.baselineOffset) > abs(result.baselineOffset) {
                result.baselineOffset = style.baselineOffset
            }
        }
        return result
    }

    /// Conservative bounds in CSS coordinates, around text that starts at the given baseline point.
    func bounds(_ rect: CGRect, baseline: CGPoint) -> CGRect {
        let local = CGRect(
            x: rect.minX - baseline.x,
            y: baseline.y - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        let styled = bounds(local)
        // A line can hold slanted and upright runs.
        return rect.union(
            CGRect(
                x: baseline.x + styled.minX,
                y: baseline.y - styled.maxY,
                width: styled.width,
                height: styled.height
            )
        )
    }
}

/// The bounds of the glyph outlines, in Y-up coordinates from the origin of the line.
package func outlineBounds(of line: CTLine) -> CGRect {
    guard !GlyphStyle.envelope(of: line).isPlain else {
        return CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    }
    let flipped = glyphPath(line, at: .zero).boundingBoxOfPath
    guard !flipped.isNull else { return flipped }
    return CGRect(x: flipped.minX, y: -flipped.maxY, width: flipped.width, height: flipped.height)
}

/// A font that draws the glyphs of a run on its own. A substituted font needs the synthetic style of the
/// font it stands in for.
package func drawingFont(of run: CTRun) -> CTFont {
    let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
    let style = GlyphStyle(run, font: font)
    guard style != GlyphStyle(font) else { return font }
    var synthesis = FontSynthesis()
    synthesis.boldness = style.boldness
    synthesis.slant = style.slant
    synthesis.baselineOffset = style.baselineOffset
    return attach(
        synthesis,
        to: CTFontCreateWithFontDescriptor(CTFontCopyFontDescriptor(font), CTFontGetSize(font), nil)
    )
}

/// Draws a line whose runs can have a synthetic style, with the baseline at the origin of a Y-up context.
/// The given color must be the foreground color of the line.
package func drawStyledLine(_ line: CTLine, color: CGColor, in context: CGContext) {
    context.setFillColor(color)
    forEachRun(in: line) { run, font, style in
        guard !style.isPlain else {
            context.textMatrix = .identity
            context.textPosition = .zero
            return CTRunDraw(run, context, CFRange())
        }
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(), &glyphs)
        CTRunGetPositions(run, CFRange(), &positions)
        style.draw(glyphs, of: font, at: positions, color: color, in: context)
    }
}
