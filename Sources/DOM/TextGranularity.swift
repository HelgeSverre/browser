import Foundation

/// Shared boundaries for rendered text and editable values. All positions
/// are DOM UTF-16 offsets, including the endpoints of a selection.
package enum TextGranularity: Sendable {
    case character, word, paragraph

    package func range(containing offset: Int, in text: String) -> Range<Int> {
        let string = text as NSString
        let position = min(max(0, offset), string.length)
        guard string.length > 0 else { return 0..<0 }
        if self == .paragraph {
            let paragraph = string.paragraphRange(for: NSRange(location: position, length: 0))
            return paragraph.location..<NSMaxRange(paragraph)
        }
        let hit = min(position, string.length - 1)
        let cluster = string.rangeOfComposedCharacterSequence(at: hit)
        if self == .word {
            if let word = Self.word(at: hit, in: string, backward: nil) { return word }
            if let scalar = UnicodeScalar(string.character(at: hit)),
                CharacterSet.whitespaces.contains(scalar)
            {
                // Double-click selects adjoining spaces and tabs, but not a line break.
                let other = CharacterSet.whitespaces.inverted
                let before = string.rangeOfCharacter(
                    from: other,
                    options: .backwards,
                    range: NSRange(location: 0, length: hit)
                )
                let after = string.rangeOfCharacter(
                    from: other,
                    options: [],
                    range: NSRange(location: hit, length: string.length - hit)
                )
                let start = before.location == NSNotFound ? 0 : NSMaxRange(before)
                let end = after.location == NSNotFound ? string.length : after.location
                return start..<end
            }
        }
        return cluster.location..<NSMaxRange(cluster)
    }

    package func destination(from offset: Int, in text: String, backward: Bool) -> Int {
        let string = text as NSString
        let position = min(max(0, offset), string.length)
        let edge = backward ? 0 : string.length
        guard position != edge else { return edge }
        switch self {
        case .character:
            let cluster = string.rangeOfComposedCharacterSequence(at: backward ? position - 1 : position)
            return backward ? cluster.location : NSMaxRange(cluster)
        case .word:
            guard let word = Self.word(at: position, in: string, backward: backward) else { return edge }
            return backward ? word.lowerBound : word.upperBound
        case .paragraph:
            // Up targets the preceding start. Down stops before the paragraph
            // terminator and crosses it when already at the end of the text.
            var start = 0
            var end = 0
            var contentsEnd = 0
            string.getParagraphStart(
                &start,
                end: &end,
                contentsEnd: &contentsEnd,
                for: NSRange(location: backward ? position - 1 : position, length: 0)
            )
            if backward { return start }
            if position >= contentsEnd {
                string.getParagraphStart(
                    nil,
                    end: nil,
                    contentsEnd: &contentsEnd,
                    for: NSRange(location: end, length: 0)
                )
            }
            return contentsEnd
        }
    }

    /// Foundation clips words to the requested range. Start near the hit
    /// and grow only when a word or a run of separators reaches the edge.
    private static func word(at offset: Int, in text: NSString, backward: Bool?) -> Range<Int>? {
        var radius = 64
        while true {
            let lower = max(0, offset - radius)
            let upper = min(text.length, offset + radius)
            let window = text.rangeOfComposedCharacterSequences(
                for: NSRange(location: lower, length: upper - lower)
            )
            var match: Range<Int>?
            var options: NSString.EnumerationOptions = [.byWords, .substringNotRequired]
            if backward == true { options.insert(.reverse) }
            text.enumerateSubstrings(in: window, options: options) { _, range, _, stop in
                let word = range.location..<NSMaxRange(range)
                switch backward {
                case true: guard word.lowerBound < offset else { return }
                case false: guard word.upperBound > offset else { return }
                case nil: guard word.contains(offset) else { return }
                }
                match = word
                stop.pointee = true
            }
            let needsStart =
                window.location > 0
                && (match?.lowerBound == window.location || (match == nil && backward == true))
            let needsEnd =
                NSMaxRange(window) < text.length
                && (match?.upperBound == NSMaxRange(window) || (match == nil && backward == false))
            if !needsStart && !needsEnd { return match }
            radius *= 2
        }
    }
}
