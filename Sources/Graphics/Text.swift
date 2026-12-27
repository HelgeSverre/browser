import CoreText
import Foundation

public struct TextSpacing: Sendable, Hashable {
    public let letter: Double
    public let word: Double

    public init(letter: Double = 0, word: Double = 0) {
        self.letter = letter
        self.word = word
    }
}

/// Measurement, line breaking and painting must use the same shaping settings. Synthetic capitals can be
/// longer than the letters they replace, unless the caller relies on the offsets in the text.
package func attributedText(
    _ source: String,
    font: CTFont,
    spacing: TextSpacing,
    color: CGColor? = nil,
    keepsLength: Bool = false
) -> NSAttributedString {
    // Build Core Text's attributes directly to avoid bridging a Swift dictionary for each run.
    let attributes = NSMutableDictionary(object: font, forKey: kCTFontAttributeName as NSString)
    // Core Text tracking adds advance after each grapheme, including a final one.
    if spacing.letter != 0 { attributes[kCTTrackingAttributeName as NSString] = spacing.letter }
    if let color { attributes[kCTForegroundColorAttributeName as NSString] = color }
    let text = attributes.addSynthesis(of: font, to: source, keepsLength: keepsLength)
    let base = CFAttributedStringCreate(nil, text as CFString, attributes) as NSAttributedString
    guard spacing.word != 0, text.unicodeScalars.contains(where: wordSeparators.contains) else {
        return base
    }

    let attributed = NSMutableAttributedString(attributedString: base)
    var offset = 0
    for scalar in text.unicodeScalars {
        let length = scalar.utf16.count
        if wordSeparators.contains(scalar) {
            attributed.addAttribute(
                .init(kCTTrackingAttributeName as String),
                value: spacing.letter + spacing.word,
                range: NSRange(location: offset, length: length)
            )
        }
        offset += length
    }
    return attributed
}

// CSS Text §7.1 applies word spacing to separators left after white-space processing.
private let wordSeparators: Set<Unicode.Scalar> = [
    " ", "\u{00A0}", "\u{1361}", "\u{10100}", "\u{10101}", "\u{1039F}", "\u{1091F}",
]

/// Bounds of a horizontal Core Text line in the top-left CSS coordinate system.
/// The typographic advance can exclude italic overhang and combining marks.
package func textBounds(_ line: CTLine, at origin: CGPoint) -> CGRect {
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    let advance = CGRect(
        x: origin.x,
        y: origin.y - ascent,
        width: max(0, width),
        height: max(0, ascent + descent + leading)
    )
    let ink = glyphInkBounds(in: line) ?? CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let bounds =
        ink.isNull || ink.isEmpty
        ? advance
        : advance.union(
            CGRect(
                x: origin.x + ink.minX,
                y: origin.y - ink.maxY,
                width: ink.width,
                height: ink.height
            )
        )
    let styled = GlyphStyle.envelope(of: line)
    return styled.isPlain ? bounds : styled.bounds(bounds, baseline: origin)
}

/// The outlines of a shaped Core Text line in the top-left CSS coordinate
/// system. Core Text glyph paths use a baseline-relative, Y-up coordinate
/// system, so each outline is flipped as it is placed at the Canvas baseline.
package func glyphPath(_ line: CTLine, at baseline: CGPoint) -> CGPath {
    let result = CGMutablePath()
    let runs = CTLineGetGlyphRuns(line) as NSArray
    for index in 0..<runs.count {
        let run = runs[index] as! CTRun
        let count = CTRunGetGlyphCount(run)
        guard count > 0,
            let fontValue = (CTRunGetAttributes(run) as NSDictionary).object(forKey: kCTFontAttributeName)
        else { continue }
        let font = fontValue as! CTFont
        let style = GlyphStyle(run, font: font)

        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
        CTRunGetPositions(run, CFRangeMake(0, count), &positions)
        let textMatrix = CTRunGetTextMatrix(run)
        for glyphIndex in 0..<count {
            guard let outline = style.outline(of: glyphs[glyphIndex], in: font) else { continue }
            let position = positions[glyphIndex]
            var transform = CGAffineTransform(
                a: textMatrix.a,
                b: -textMatrix.b,
                c: textMatrix.c,
                d: -textMatrix.d,
                tx: baseline.x + position.x,
                ty: baseline.y - position.y
            )
            if let placed = outline.copy(using: &transform) {
                result.addPath(placed)
            }
        }
    }
    return result
}

/// Fast glyph bounding box using font metrics instead of extracting vector paths.
/// Returns `nil` when any run has a non-identity matrix or color glyphs so the
/// caller falls back to Core Text's path bounds.
private func glyphInkBounds(in line: CTLine) -> CGRect? {
    let runs = CTLineGetGlyphRuns(line) as NSArray
    var union = CGRect.null
    for index in 0..<runs.count {
        let run = runs[index] as! CTRun
        let count = CTRunGetGlyphCount(run)
        guard count > 0 else { continue }
        guard CTRunGetTextMatrix(run).isIdentity,
            let fontValue = (CTRunGetAttributes(run) as NSDictionary).object(forKey: kCTFontAttributeName)
        else { return nil }
        let font = fontValue as! CTFont
        guard CTFontGetMatrix(font).isIdentity,
            !CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        else { return nil }
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        var rects = [CGRect](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRangeMake(0, count), &glyphs)
        CTRunGetPositions(run, CFRangeMake(0, count), &positions)
        _ = CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, &rects, count)
        for i in 0..<count {
            let rect = rects[i]
            guard !rect.isNull, !rect.isEmpty else { continue }
            union = union.union(rect.offsetBy(dx: positions[i].x, dy: positions[i].y))
        }
    }
    return union
}
