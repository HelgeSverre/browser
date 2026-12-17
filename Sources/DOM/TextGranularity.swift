import Foundation

/// Shared boundaries for rendered text and editable values. All positions
/// are DOM UTF-16 offsets, including the endpoints of a selection.
package enum TextGranularity: Sendable {
    case character, word, paragraph

    package func range(containing offset: Int, in text: String) -> Range<Int> {
        range(containing: offset, in: text as NSString)
    }

    package func range(containing offset: Int, in string: NSString) -> Range<Int> {
        let position = min(max(0, offset), string.length)
        guard string.length > 0 else { return 0..<0 }
        if self == .paragraph {
            let paragraph = string.paragraphRange(for: NSRange(location: position, length: 0))
            return paragraph.location..<NSMaxRange(paragraph)
        }
        let hit = min(position, string.length - 1)
        if self == .word {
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
                let spaces = string.rangeOfComposedCharacterSequences(for: NSRange(start..<end))
                return spaces.location..<NSMaxRange(spaces)
            }
            if let word = Self.word(.containing, offset: hit, in: string) { return word }
        }
        return Self.cluster(at: hit, in: string)
    }

    package func destination(from offset: Int, in text: String, backward: Bool) -> Int {
        let string = text as NSString
        let position = min(max(0, offset), string.length)
        let edge = backward ? 0 : string.length
        guard position != edge else { return edge }
        switch self {
        case .character:
            let cluster = Self.cluster(at: backward ? position - 1 : position, in: string)
            return backward ? cluster.lowerBound : cluster.upperBound
        case .word:
            guard let word = Self.word(backward ? .previous : .next, offset: position, in: string) else {
                return edge
            }
            return backward ? word.lowerBound : word.upperBound
        case .paragraph:
            // Up targets the preceding start. Down stops before the paragraph
            // terminator and crosses it when already at the paragraph end.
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

    private static func cluster(at index: Int, in text: NSString) -> Range<Int> {
        // NSString reports CR and LF separately, but together they form a
        // single grapheme and a single hard break.
        if text.character(at: index) == 13, index + 1 < text.length, text.character(at: index + 1) == 10 {
            return index..<(index + 2)
        }
        if text.character(at: index) == 10, index > 0, text.character(at: index - 1) == 13 {
            return (index - 1)..<(index + 1)
        }
        let range = text.rangeOfComposedCharacterSequence(at: index)
        return range.location..<NSMaxRange(range)
    }

    private enum WordSearch { case previous, containing, next }

    /// Foundation clips words to the requested range. Start near the hit
    /// and grow only when a word or a run of separators reaches the edge.
    private static func word(_ search: WordSearch, offset: Int, in text: NSString) -> Range<Int>? {
        var options: NSString.EnumerationOptions = [.byWords, .substringNotRequired]
        if search == .previous { options.insert(.reverse) }
        var radius = 64
        while true {
            let lower = max(0, offset - radius)
            let upper = min(text.length, offset + radius)
            let window = text.rangeOfComposedCharacterSequences(
                for: NSRange(location: lower, length: upper - lower)
            )
            var match: Range<Int>?
            text.enumerateSubstrings(in: window, options: options) { _, range, _, stop in
                let word = range.location..<NSMaxRange(range)
                switch search {
                case .previous: guard word.lowerBound < offset else { return }
                case .next: guard word.upperBound > offset else { return }
                case .containing: guard word.contains(offset) else { return }
                }
                match = word
                stop.pointee = true
            }
            if let match {
                // Include context beyond a possible joiner such as an apostrophe.
                let reachesStart = lower > 0 && match.lowerBound <= lower + 1
                let reachesEnd = upper < text.length && match.upperBound >= upper - 1
                if !reachesStart && !reachesEnd { return match }
            } else if search == .containing || (search == .previous ? lower == 0 : upper == text.length) {
                return nil
            }
            radius *= 2
        }
    }
}
