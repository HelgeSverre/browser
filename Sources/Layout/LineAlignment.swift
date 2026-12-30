import CSS
import Foundation
import Graphics

/// How the lines of a block divide the room they leave (CSS Text 3 §6).
struct LineAlignment {
    enum Position { case left, center, right, justify }

    enum Justification {
        case none
        /// Between words, and around the characters of scripts without spaces.
        case auto
        case interWord, interCharacter
    }

    let line: Position
    /// For the last line and the lines before a forced break.
    let last: Position
    let justification: Justification
    let isRightToLeft: Bool
    let isPlaintext: Bool
    private let lineAlign: TextAlign
    private let lastAlign: TextAlign?

    init(_ box: Box) {
        let rtl = box.directionKind.isRTL
        let plaintext = box.unicodeBidiKind == .plaintext
        let lineAlign = box.textAlignKind
        let rawLast = box["text-align-last"].trimmingCharacters(in: .whitespacesAndNewlines)
        let lastAlign: TextAlign? =
            (rawLast.isEmpty || rawLast.asciiLowercased == "auto") ? nil : TextAlign(rawLast)
        let justification: Justification =
            switch box["text-justify"] {
            case "none": .none
            case "inter-word": .interWord
            case "inter-character": .interCharacter
            default: .auto
            }
        self.init(
            lineAlign: lineAlign,
            lastAlign: lastAlign,
            justification: justification,
            isRightToLeft: rtl,
            isPlaintext: plaintext
        )
    }

    private init(
        lineAlign: TextAlign,
        lastAlign: TextAlign?,
        justification: Justification,
        isRightToLeft: Bool,
        isPlaintext: Bool
    ) {
        self.lineAlign = lineAlign
        self.lastAlign = lastAlign
        self.justification = justification
        self.isRightToLeft = isRightToLeft
        self.isPlaintext = isPlaintext
        func position(_ keyword: TextAlign) -> Position {
            switch keyword {
            case .left, .webkitLeft: .left
            case .right, .webkitRight: .right
            case .center, .webkitCenter: .center
            case .justify: .justify
            case .end: isRightToLeft ? .left : .right
            case .start, .matchParent: isRightToLeft ? .right : .left
            }
        }
        line = position(lineAlign)
        last =
            if let lastAlign {
                position(lastAlign)
            } else {
                line == .justify ? position(.start) : line
            }
    }

    func withParagraphDirection(rtl: Bool) -> LineAlignment {
        guard rtl != isRightToLeft else { return self }
        return LineAlignment(
            lineAlign: lineAlign,
            lastAlign: lastAlign,
            justification: justification,
            isRightToLeft: rtl,
            isPlaintext: isPlaintext
        )
    }

    /// Whether the last line needs to know that nothing follows it.
    var distinguishesLastLine: Bool { line != last }

    /// The room to the left of the text. Text that is too long keeps its start edge
    /// and continues past the other one (CSS Text 3 §6.1).
    func offset(of room: Double, isLast: Bool) -> Double {
        guard room > 0 else { return isRightToLeft ? room : 0 }
        return switch isLast ? last : line {
        case .left, .justify: 0
        case .center: room / 2
        case .right: room
        }
    }
}

extension LineAlignment.Justification {
    /// Whether room can go between two adjoining characters. An atomic inline has none.
    fileprivate func expands(after left: Character, before right: Character?) -> Bool {
        switch self {
        case .none: false
        case .interCharacter: true
        case .interWord: left.isWordSeparator
        case .auto: left.isWordSeparator || left.isIdeographic || right?.isIdeographic == true
        }
    }

    /// Spread the room over the text of a line. Each character with room after it gets the
    /// room as letter spacing, so everything that measures or paints the text sees it.
    /// Returns nil for a line without a place for it.
    func distribute(
        _ room: Double,
        over items: [InlineItem],
        maxInset: Double = 0,
        measure: (InlineItem) -> Double
    ) -> (items: [InlineItem], inset: Double)? {
        guard self != .none, room > 0,
            let last = items.lastIndex(where: { !$0.isEdge && !$0.isPreservedSpace })
        else { return nil }
        var segments: [(run: InlineTextRun, width: Double, count: Int)] = []
        var result: [(item: InlineItem, segment: Int?)] = []
        var room = room
        for (index, item) in items.enumerated() {
            guard index <= last, case .text(let run) = item else {
                result.append((item, nil))
                continue
            }
            let next = index == last ? nil : items[(index + 1)...].first { !$0.isEdge }
            var pieces: [(end: Int, count: Int, expands: Bool)] = []
            let characters = Array(run.text)
            var end = 0
            for (offset, character) in characters.enumerated() {
                let isLast = offset + 1 == characters.count
                var following: Character?
                if !isLast {
                    following = characters[offset + 1]
                } else if case .text(let next)? = next {
                    following = next.text.first
                }
                let expands = !(isLast && next == nil) && expands(after: character, before: following)
                end += character.utf8.count
                if pieces.last?.expands == expands {
                    pieces[pieces.count - 1].end = end
                    pieces[pieces.count - 1].count += 1
                } else {
                    pieces.append((end, 1, expands))
                }
            }
            guard pieces.contains(where: \.expands) else {
                result.append((item, nil))
                continue
            }
            room += measure(item)
            var start = 0
            for piece in pieces {
                let part = run.part(start..<piece.end)
                start = piece.end
                guard piece.expands else {
                    room -= measure(.text(part))
                    result.append((.text(part), nil))
                    continue
                }
                // Letter spacing separates ligatures, so measure the pieces with some.
                let count = Double(piece.count)
                let width =
                    piece.count == 1
                    ? measure(.text(part)) : measure(.text(part.spaced(by: 1))) - count
                room -= width
                result.append((.text(part), segments.count))
                segments.append((part, width, piece.count))
            }
        }
        let count = segments.reduce(0) { $0 + $1.count }
        guard count > 0, room > 0 else { return nil }
        // Space-around reserves one extra share split between the two ends.
        let inset = maxInset > 0 ? min(maxInset, room / (2 * Double(count + 1))) : 0
        let share = (room - 2 * inset) / Double(count)
        let items = result.map { item, segment in
            guard let segment else { return item }
            let (run, width, count) = segments[segment]
            return .text(run.spaced(by: share, advanceWidth: width + share * Double(count)))
        }
        return (items, inset)
    }
}

extension InlineTextRun {
    /// This text with more room after each character.
    fileprivate func spaced(by room: Double, advanceWidth: Double? = nil) -> InlineTextRun {
        InlineTextRun(
            text: text,
            kind: kind,
            box: box,
            context: context,
            breakBefore: breakBefore,
            spacing: TextSpacing(letter: spacing.letter + room, word: spacing.word),
            advanceWidth: box.fontCascade.singleFont(for: text) == nil ? nil : advanceWidth
        )
    }
}

extension Character {
    fileprivate var isWordSeparator: Bool { self == " " || self == "\u{A0}" || self == "\t" }

    /// Ideographs, kana and the symbols set solid with them. Hangul separates words with spaces.
    var isIdeographic: Bool {
        guard let scalar = unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x2E80...0x312F, 0x3190...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F,
            0xFF00...0xFF9F, 0x1F200...0x1F9FF, 0x20000...0x3FFFF:
            return true
        default:
            return false
        }
    }
}
