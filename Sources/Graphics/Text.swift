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

/// Measurement, line breaking and painting must use the same shaping settings.
package func attributedText(
    _ text: String,
    font: CTFont,
    spacing: TextSpacing,
    color: CGColor? = nil
) -> NSAttributedString {
    // Build Core Text's attributes directly to avoid bridging a Swift dictionary for each run.
    let attributes = NSMutableDictionary(object: font, forKey: kCTFontAttributeName as NSString)
    // Core Text tracking adds advance after each grapheme, including a final one.
    if spacing.letter != 0 { attributes[kCTTrackingAttributeName as NSString] = spacing.letter }
    if let color { attributes[kCTForegroundColorAttributeName as NSString] = color }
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
    let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    guard !ink.isNull, !ink.isEmpty else { return advance }
    return advance.union(
        CGRect(
            x: origin.x + ink.minX,
            y: origin.y - ink.maxY,
            width: ink.width,
            height: ink.height
        )
    )
}
