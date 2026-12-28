import CSS
import CoreText
import DOM
import Foundation

/// Minimum character counts for automatic hyphenation (CSS Text 4 §5.3).
struct HyphenateLimitChars: Equatable, Hashable {
    let word: Int
    let before: Int
    let after: Int

    static let auto = Self(word: 5, before: 2, after: 2)

    init(_ value: String) {
        let tokens = value.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty, tokens.count <= 3 else {
            self = .auto
            return
        }
        func parse(_ token: Substring, fallback: Int) -> Int {
            if token.lowercased() == "auto" { return fallback }
            guard let number = Int(token), number >= 1 else { return fallback }
            return number
        }
        let word = parse(tokens[0], fallback: 5)
        let before = tokens.count >= 2 ? parse(tokens[1], fallback: 2) : 2
        let after = tokens.count == 3 ? parse(tokens[2], fallback: 2) : before
        self.init(word: word, before: before, after: after)
    }

    private init(word: Int, before: Int, after: Int) {
        self.word = word
        self.before = before
        self.after = after
    }
}

struct LineBreakCacheKey: Hashable {
    let text: String
    let rules: LineBreakRules
    let includeAutoHyphens: Bool
}

/// The soft wrap opportunities inside a text (CSS Text §5). Unicode's line breaking
/// rules supply them, and `word-break`, `line-break` and `hyphens` add or remove some.
struct LineBreakRules: Equatable, Hashable {
    private enum Strictness: String, Hashable { case normal, loose, strict }

    private struct ImmutableLocale: @unchecked Sendable {
        let value: CFLocale
    }

    private static let normalLocale = ImmutableLocale(
        value: CFLocaleCreate(nil, CFLocaleIdentifier("und@lb=normal" as CFString))!
    )
    private static let looseLocale = ImmutableLocale(
        value: CFLocaleCreate(nil, CFLocaleIdentifier("und@lb=loose" as CFString))!
    )
    private static let strictLocale = ImmutableLocale(
        value: CFLocaleCreate(nil, CFLocaleIdentifier("und@lb=strict" as CFString))!
    )

    private static func locale(for strictness: Strictness) -> CFLocale {
        switch strictness {
        case .normal: normalLocale.value
        case .loose: looseLocale.value
        case .strict: strictLocale.value
        }
    }

    private let wraps: Bool
    /// Each preserved space takes room and allows a break after it.
    private let breaksSpaces: Bool
    private let breaksAnywhere: Bool
    private let hyphenates: Bool
    private let hyphenatesAuto: Bool
    private let hyphenLanguage: String?
    private let hyphenLimit: HyphenateLimitChars
    private let wordBreak: WordBreak
    private let strictness: Strictness
    /// CSS Text §5.3 relaxes more punctuation in Chinese and Japanese text.
    private let isChineseOrJapanese: Bool

    init(_ box: Box, wraps: Bool, breaksSpaces: Bool) {
        self.wraps = wraps
        self.breaksSpaces = breaksSpaces
        guard wraps else {
            breaksAnywhere = false
            hyphenates = false
            hyphenatesAuto = false
            hyphenLanguage = nil
            hyphenLimit = .auto
            wordBreak = .normal
            strictness = .normal
            isChineseOrJapanese = false
            return
        }
        let rawWordBreak = box.wordBreakKind
        wordBreak = (rawWordBreak == .breakAll || rawWordBreak == .keepAll) ? rawWordBreak : .normal
        let lineBreak = box["line-break"]
        breaksAnywhere = lineBreak == "anywhere"
        let explicitHyphens = box["hyphens"]
        hyphenates = explicitHyphens != "none" && !breaksAnywhere
        let wantsAutoHyphens = explicitHyphens == "auto" && !breaksAnywhere
        let explicitStrictness = Strictness(rawValue: lineBreak)
        let needsLanguage =
            wantsAutoHyphens || (explicitStrictness != nil && explicitStrictness != .strict)
        let language = needsLanguage ? box.contentLanguage : nil
        hyphenatesAuto = wantsAutoHyphens && !(language?.isEmpty ?? true)
        hyphenLanguage = hyphenatesAuto ? language : nil
        hyphenLimit = hyphenatesAuto ? HyphenateLimitChars(box["hyphenate-limit-chars"]) : .auto
        if let explicit = explicitStrictness {
            strictness = explicit
            let primary = language?.prefix { $0 != "-" }
            isChineseOrJapanese = explicit != .strict && (primary == "ja" || primary == "zh")
        } else {
            strictness = .normal
            isChineseOrJapanese = false
        }
    }

    /// The UTF-8 offsets inside the text where a line can end, in ascending order,
    /// along with the subset of those offsets introduced by automatic hyphenation.
    func opportunities(in text: String, includeAutoHyphens: Bool = true) -> (
        breaks: [Int], autoHyphens: [Int]
    ) {
        guard wraps else { return ([], []) }
        if breaksAnywhere { return (text.characterBoundaries(in: 0..<text.utf8.count), []) }
        if wordBreak != .breakAll, Self.isUnbreakable(text) {
            guard includeAutoHyphens, hyphenatesAuto else { return ([], []) }
            let auto = autoHyphenOffsets(in: text)
            return (auto, auto)
        }
        if wordBreak != .breakAll, !isChineseOrJapanese,
            let ascii = Self.asciiOpportunities(
                in: text,
                includeHyphenBreaks: !(includeAutoHyphens && hyphenatesAuto)
            )
        {
            guard includeAutoHyphens, hyphenatesAuto else { return (ascii, []) }
            let auto = autoHyphenOffsets(in: text)
            guard !auto.isEmpty else { return (ascii, []) }
            return Self.merge(ascii, withAutoHyphens: auto)
        }
        let scalars = Array(text.unicodeScalars)
        var allowed = boundaries(of: scalars.map(resolvingPunctuation))
        for index in scalars.indices where allowed[index] {
            allowed[index] = permits(index, in: scalars, followsASCIIRules: true)
        }
        // CSS Text §5.2: a hyphen after an alphanumeric prefix also breaks before
        // digits, where Unicode would keep a signed number together.
        for index in scalars.indices.dropLast() where scalars[index] == "-" && scalars[index + 1].isDigit {
            allowed[index + 1] = Self.endsPrefix(index, in: scalars)
        }
        if breaksSpaces {
            for index in scalars.indices.dropFirst() where scalars[index - 1].isPreservedSpace {
                allowed[index] = true
            }
        }
        if wordBreak == .breakAll {
            // Letters and digits break like ideographs, which leaves the rules
            // for the punctuation around them in place.
            let ideographs = boundaries(
                of: scalars.map { $0.isWordUnit && !$0.isEastAsian ? "一" : resolvingPunctuation($0) }
            )
            // The break is between letters, so a cluster of several scalars stays whole.
            var index = 0
            for character in text {
                if ideographs[index], !allowed[index] {
                    allowed[index] = permits(index, in: scalars, followsASCIIRules: false)
                }
                index += character.unicodeScalars.count
            }
        }
        var result: [Int] = []
        var offset = 0
        for (index, scalar) in scalars.enumerated() {
            if allowed[index] { result.append(offset) }
            offset += scalar.utf8.count
        }
        guard includeAutoHyphens, hyphenatesAuto else { return (result, []) }
        let auto = autoHyphenOffsets(in: text)
        guard !auto.isEmpty else { return (result, []) }
        return Self.merge(result, withAutoHyphens: auto)
    }

    private static func merge(_ regular: [Int], withAutoHyphens auto: [Int]) -> ([Int], [Int]) {
        if regular.isEmpty { return (auto, auto) }
        var combined: [Int] = []
        var autoOnly: [Int] = []
        combined.reserveCapacity(regular.count + auto.count)
        var i = 0
        var j = 0
        while i < regular.count && j < auto.count {
            if regular[i] < auto[j] {
                combined.append(regular[i])
                i += 1
            } else if auto[j] < regular[i] {
                combined.append(auto[j])
                autoOnly.append(auto[j])
                j += 1
            } else {
                combined.append(regular[i])
                i += 1
                j += 1
            }
        }
        while i < regular.count {
            combined.append(regular[i])
            i += 1
        }
        while j < auto.count {
            combined.append(auto[j])
            autoOnly.append(auto[j])
            j += 1
        }
        return (combined, autoOnly)
    }

    /// Computes automatic hyphenation break offsets (UTF-8) using CoreFoundation
    /// for each maximal alphabetic word run in `text`.
    private func autoHyphenOffsets(in text: String) -> [Int] {
        guard hyphenatesAuto, wordBreak != .breakAll, let language = hyphenLanguage else { return [] }
        // CSS Text 4 §5.4: soft hyphens take precedence within a word.
        if text.utf8.contains(0xC2), text.contains("\u{AD}") { return [] }
        let locale = Locale(identifier: language) as CFLocale
        guard CFStringIsHyphenationAvailableForLocale(locale) else { return [] }
        let cfText = text as CFString
        let characters = Array(text)
        var utf16Offsets: [Int] = []
        var utf8Offsets: [Int] = []
        utf16Offsets.reserveCapacity(characters.count + 1)
        utf8Offsets.reserveCapacity(characters.count + 1)
        var u16 = 0
        var u8 = 0
        for character in characters {
            utf16Offsets.append(u16)
            utf8Offsets.append(u8)
            u16 += character.utf16.count
            u8 += character.utf8.count
        }
        utf16Offsets.append(u16)
        utf8Offsets.append(u8)

        var result: [Int] = []
        var start = 0
        while start < characters.count {
            guard characters[start].unicodeScalars.first?.properties.isAlphabetic == true else {
                start += 1
                continue
            }
            var end = start + 1
            while end < characters.count,
                characters[end].unicodeScalars.first.map({
                    $0.properties.isAlphabetic || $0.isMark
                }) == true
            {
                end += 1
            }
            let wordLength = end - start
            if wordLength >= hyphenLimit.word {
                let rangeStart = utf16Offsets[start]
                let rangeEnd = utf16Offsets[end]
                let wordRange = CFRangeMake(rangeStart, rangeEnd - rangeStart)
                var found: [Int] = []
                var cursor = rangeEnd
                var charCursor = end
                while cursor > rangeStart {
                    let loc = CFStringGetHyphenationLocationBeforeIndex(
                        cfText,
                        cursor,
                        wordRange,
                        0,
                        locale,
                        nil
                    )
                    if loc == kCFNotFound || loc <= rangeStart { break }
                    cursor = loc
                    while charCursor > start, utf16Offsets[charCursor] > loc { charCursor -= 1 }
                    guard utf16Offsets[charCursor] == loc else { continue }
                    let before = charCursor - start
                    let after = end - charCursor
                    if before >= hyphenLimit.before && after >= hyphenLimit.after {
                        found.append(utf8Offsets[charCursor])
                    }
                }
                result.append(contentsOf: found.reversed())
            }
            start = end
        }
        return result
    }

    /// Whether a line can end between two texts in different boxes. Only the
    /// characters around the boundary decide, so a long paragraph is not segmented again.
    func allowsBreak(between left: String, and right: String) -> Bool {
        let context = 16
        let start = String(left.suffix(context))
        return opportunities(in: start + String(right.prefix(context)), includeAutoHyphens: false).breaks
            .contains(start.utf8.count)
    }

    /// Fast exact line-break offsets for pure printable non-space ASCII words when
    /// `word-break != break-all` and CJK punctuation rules do not apply:
    /// - If no `-`, `?`, `(`, `[`, or `{` appears, `permits` forbids every interior break.
    /// - If only `[A-Za-z0-9-]` appear, breaks fall strictly after a `-` run that is both
    ///   preceded and followed by an ASCII alphanumeric character.
    static func asciiOpportunities(in text: String, includeHyphenBreaks: Bool = true) -> [Int]? {
        var hasHyphen = false
        var onlyAlnumOrHyphen = true
        for byte in text.utf8 {
            guard byte >= 0x21 && byte <= 0x7E else { return nil }
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
                break
            case UInt8(ascii: "-"):
                hasHyphen = true
            case UInt8(ascii: "?"), UInt8(ascii: "("), UInt8(ascii: "["), UInt8(ascii: "{"):
                return nil
            default:
                onlyAlnumOrHyphen = false
            }
        }
        if !hasHyphen { return [] }
        guard includeHyphenBreaks, onlyAlnumOrHyphen else { return nil }
        var breaks: [Int] = []
        var sawAlnum = false
        var prevWasHyphen = false
        var index = 0
        for byte in text.utf8 {
            let isAlnum =
                (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
            if isAlnum {
                if prevWasHyphen && sawAlnum { breaks.append(index) }
                sawAlnum = true
                prevWasHyphen = false
            } else {
                prevWasHyphen = true
            }
            index += 1
        }
        return breaks
    }

    /// Reject the common words of alphabetic scripts without segmenting them.
    private static func isUnbreakable(_ text: String) -> Bool {
        var previous: UInt8 = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x21...0x7E:
                let byte = UInt8(truncatingIfNeeded: scalar.value)
                switch previous {
                case UInt8(ascii: "-"), UInt8(ascii: "?"): return false
                case 0, UInt8(ascii: "/"): break
                default:
                    if scalar.isASCIIOpener, !(Unicode.Scalar(previous).isASCIIAlphanumeric) { return false }
                }
                previous = byte
            // Latin, Greek, Cyrillic, Hebrew and Arabic letters, their combining
            // marks, the nonbreaking space and curly quotes.
            case 0xA0, 0xC0...0x24F, 0x300...0x52F, 0x5D0...0x5EA, 0x620...0x65F, 0x2018...0x201F:
                switch previous {
                case UInt8(ascii: "-"), UInt8(ascii: "?"), UInt8(ascii: "|"), UInt8(ascii: "/"),
                    UInt8(ascii: "!"), UInt8(ascii: "}"):
                    return false
                default: previous = 0
                }
            default: return false
            }
        }
        return true
    }

    /// Unicode's boundaries as a flag for each scalar that can start a line.
    private func boundaries(of scalars: [Unicode.Scalar]) -> [Bool] {
        var result = [Bool](repeating: false, count: scalars.count)
        let text = String(String.UnicodeScalarView(scalars))
        // CSS allows breaks before small kana unless line-break is strict.
        guard
            let tokenizer = CFStringTokenizerCreate(
                nil,
                text as CFString,
                CFRangeMake(0, text.utf16.count),
                kCFStringTokenizerUnitLineBreak,
                Self.locale(for: strictness)
            )
        else { return result }
        var index = 0
        var offset = 0
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let end = token.location + token.length
            while index < scalars.count, offset < end {
                offset += scalars[index].utf16.count
                index += 1
            }
            if index < scalars.count, offset == end { result[index] = true }
        }
        return result
    }

    /// CSS Text §5.3 lets these break like ideographs in Chinese and Japanese text.
    private func resolvingPunctuation(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        guard isChineseOrJapanese, !scalar.isASCII else { return scalar }
        switch scalar {
        case "〜", "゠": return "一"
        case "・", "：", "；", "･", "‼", "⁇", "⁈", "⁉", "！", "？",  // centered punctuation
            "％", "￠", "°", "‰", "′", "″", "℃", "℉",  // suffixes
            "￥", "＄", "￡", "￦", "€", "±", "№":  // prefixes
            return strictness == .loose ? "一" : scalar
        default: return scalar
        }
    }

    /// Apply the rules that depend on CSS or the characters around a Unicode boundary.
    private func permits(_ index: Int, in scalars: [Unicode.Scalar], followsASCIIRules: Bool) -> Bool {
        guard index > 0 else { return false }
        let left = scalars[index - 1]
        let right = scalars[index]
        if left.isPreservedSpace { return true }
        if right.isPreservedSpace { return false }
        if left == "\u{AD}" { return hyphenates }
        if left.isHyphen { return Self.endsPrefix(index - 1, in: scalars) }
        if left.isCurlyQuote || right.isCurlyQuote {
            // UAX #14 LB19a: quotes only break next to East Asian text on both sides.
            let before = left.isCurlyQuote && index > 1 ? scalars[index - 2] : left
            let after = right.isCurlyQuote && index + 1 < scalars.count ? scalars[index + 1] : right
            return before.isEastAsian && after.isEastAsian
        }
        // URLs, paths and abbreviations stay whole, as in other browsers. CSS leaves
        // these rules to the browser, and Unicode allows a break after each slash.
        if followsASCIIRules, left.isASCII, right.isASCII {
            return left == "?"
                || right.isASCIIOpener && left != "/" && !left.isASCIIAlphanumeric
        }
        if wordBreak == .keepAll, left.isWordUnit || left.isMark, right.isWordUnit {
            // Dictionary breaks in scripts without spaces stay available.
            return left.isDictionaryScript && right.isDictionaryScript
        }
        return true
    }

    /// Keep an initial hyphen or minus sign with the text that follows it.
    private static func endsPrefix(_ hyphen: Int, in scalars: [Unicode.Scalar]) -> Bool {
        guard let last = scalars[..<hyphen].last(where: { !$0.isHyphen }) else { return false }
        return last.properties.isAlphabetic || last.isDigit || last.isMark
    }
}

extension Box {
    /// CSS Text §5.4. Breaks from `line-break: anywhere` never hyphenate.
    var hyphenatesAtSoftHyphens: Bool {
        self["hyphens"] != "none" && self["line-break"] != "anywhere"
    }

    /// The text that a line shows after a break at a soft hyphen.
    var hyphenText: String {
        let value = self["hyphenate-character"]
        if !value.isEmpty, value != "auto", let string = cssStrings(in: value).first { return string }
        var hyphen: UniChar = 0x2010
        var glyph: CGGlyph = 0
        return CTFontGetGlyphsForCharacters(fontCascade.primary, &hyphen, &glyph, 1) ? "\u{2010}" : "-"
    }

    /// A `wbr` element allows a line break even where white space does not wrap.
    var isWordBreakOpportunity: Bool {
        node.tag == "wbr" && node.namespace == .html && isInlineContainer
    }
}

extension String {
    /// Whether a line that ends here shows a hyphen.
    var endsWithSoftHyphen: Bool { utf8.count >= 2 && utf8.suffix(2).elementsEqual([0xC2, 0xAD]) }

    /// Whether a soft hyphen starts at this UTF-8 offset.
    func hasSoftHyphen(at offset: Int) -> Bool {
        offset >= 0 && utf8.dropFirst(offset).starts(with: [0xC2, 0xAD])
    }

    /// WJ, ZWJ and GL characters other than the nonbreaking space also hold on to
    /// an adjacent image or inline block (CSS Text §5.1).
    var startsWithGlue: Bool { unicodeScalars.first?.isGlue == true }
    var endsWithGlue: Bool { unicodeScalars.last?.isGlue == true }

    func slice(_ range: Range<Int>) -> String {
        if range == 0..<utf8.count { return self }
        return String(
            self[
                utf8.index(
                    startIndex,
                    offsetBy: range.lowerBound
                )..<utf8.index(
                    startIndex,
                    offsetBy: range.upperBound
                )
            ]
        )
    }

    /// The UTF-8 offsets between the grapheme clusters inside a range.
    func characterBoundaries(in range: Range<Int>) -> [Int] {
        var result: [Int] = []
        var offset = range.lowerBound
        for character in slice(range) {
            if offset > range.lowerBound { result.append(offset) }
            offset += character.utf8.count
        }
        return result
    }
}

extension Unicode.Scalar {
    fileprivate var isASCIIAlphanumeric: Bool {
        switch value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
        default: false
        }
    }

    fileprivate var isASCIIOpener: Bool { self == "(" || self == "[" || self == "{" }

    fileprivate var isPreservedSpace: Bool { self == " " || self == "\t" }

    fileprivate var isHyphen: Bool { self == "-" || self == "\u{2010}" }

    fileprivate var isCurlyQuote: Bool { (0x2018...0x201F).contains(value) }

    fileprivate var isDigit: Bool { properties.generalCategory == .decimalNumber }

    fileprivate var isMark: Bool {
        switch properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    fileprivate var isGlue: Bool {
        switch value {
        case 0x34F, 0x2007, 0x200D, 0x2011, 0x202F, 0x2060, 0xFEFF: true
        default: false
        }
    }

    /// Letters, digits and ASCII symbols with the line breaking class AL.
    fileprivate var isWordUnit: Bool {
        if isASCII { return isASCIIAlphanumeric || "#&*<=>@^_`~".unicodeScalars.contains(self) }
        switch properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber, .letterNumber, .otherNumber:
            return true
        default: return false
        }
    }

    /// Wide and fullwidth characters.
    fileprivate var isEastAsian: Bool {
        switch value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xA960...0xA97F, 0xAC00...0xD7A3, 0xF900...0xFAFF,
            0xFE30...0xFE6F, 0xFF00...0xFFE6, 0x1F300...0x1FAFF, 0x20000...0x3FFFF:
            true
        default: false
        }
    }

    /// Thai, Lao, Myanmar, Khmer and the related scripts that Unicode breaks with a dictionary.
    fileprivate var isDictionaryScript: Bool {
        switch value {
        case 0xE00...0xEFF, 0x1000...0x109F, 0x1780...0x17FF, 0x1950...0x19DF, 0x1A20...0x1AAF,
            0xA9E0...0xA9FF, 0xAA60...0xAADF:
            true
        default: false
        }
    }
}
