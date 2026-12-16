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
    _ text: String, font: CTFont, spacing: TextSpacing, color: CGColor? = nil
) -> NSAttributedString {
    var attributes: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font]
    // Core Text tracking adds advance after each grapheme, including a final one.
    if spacing.letter != 0 { attributes[.init(kCTTrackingAttributeName as String)] = spacing.letter }
    if let color { attributes[.init(kCTForegroundColorAttributeName as String)] = color }
    guard spacing.word != 0, text.unicodeScalars.contains(where: wordSeparators.contains) else {
        return NSAttributedString(string: text, attributes: attributes)
    }

    let attributed = NSMutableAttributedString(string: text, attributes: attributes)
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
