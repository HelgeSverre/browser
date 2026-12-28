import CSS
import DOM
import Foundation

/// CSS Text 3 §2.1. White space stays as it is, because it collapses after the transformation.
package struct TextTransform: Equatable {
    private enum Mapping { case none, uppercase, lowercase, capitalize }

    private let mapping: Mapping
    private let fullWidth: Bool
    private let fullSizeKana: Bool
    /// The language, if its letters change case in their own way.
    private let language: String?

    package init(_ style: String, of element: @autoclosure () -> Node?) {
        self.init(TextTransformKind(style), of: element())
    }

    init(_ kind: TextTransformKind, of element: @autoclosure () -> Node?) {
        self.init(kind, language: element().flatMap(contentLanguage))
    }

    init(_ kind: TextTransformKind, language: @autoclosure () -> String?) {
        mapping =
            switch kind.caseTransform {
            case .uppercase: .uppercase
            case .lowercase: .lowercase
            case .capitalize: .capitalize
            case .none: .none
            }
        fullWidth = kind.fullWidth
        fullSizeKana = kind.fullSizeKana
        guard mapping != .none,
            let primary = language()?.prefix(while: { $0 != "-" }),
            ["az", "el", "lt", "nl", "tr"].contains(primary)
        else {
            self.language = nil
            return
        }
        self.language = String(primary)
    }

    private var locale: Locale { Locale(identifier: language ?? "en") }

    /// `continuesWord` tells whether the text before it ends inside a word.
    package func apply(to text: String, continuesWord: Bool = false) -> String {
        var result: String
        switch mapping {
        case .none: result = text
        case .uppercase:
            if let language {
                result = language == "el" ? greekUppercase(text) : text.uppercased(with: locale)
            } else {
                result = text.uppercased()
            }
        case .lowercase:
            // Only the locale's mapping knows the final sigma.
            if language != nil || text.unicodeScalars.contains("\u{3A3}") {
                result = text.lowercased(with: locale)
            } else {
                result = text.lowercased()
            }
        case .capitalize:
            result = capitalized(text, continuesWord: continuesWord)
        }
        if fullWidth { result = Self.toFullWidth(result) }
        if fullSizeKana { result = Self.toFullSizeKana(result) }
        return result
    }

    private func capitalized(_ text: String, continuesWord: Bool) -> String {
        var result = ""
        var insideWord = continuesWord
        var remaining = text[...]
        while let character = remaining.popFirst() {
            if insideWord {
                result.append(character)
            } else {
                result += titlecase(character)
                // Dutch capitalizes the digraph as a whole.
                if language == "nl", character.base == "i", let next = remaining.first, next.base == "j",
                    (character.decomposed.count == 1) == (next.decomposed.count == 1)
                {
                    result += titlecase(remaining.removeFirst())
                }
            }
            insideWord = character.endsInsideWord(after: insideWord)
        }
        return result
    }

    private func titlecase(_ character: Character) -> String {
        let scalars = character.unicodeScalars
        if scalars.first == "i", language == "tr" || language == "az" {
            return "\u{130}" + String(String.UnicodeScalarView(scalars.dropFirst()))
        }
        guard let first = scalars.first, first.properties.changesWhenTitlecased else {
            return String(character)
        }
        return first.properties.titlecaseMapping + String(String.UnicodeScalarView(scalars.dropFirst()))
    }

    /// Greek capitals lose their accents. A vowel that an accent separated from the one before it
    /// needs a dialytika instead, and the word ή keeps its accent.
    private func greekUppercase(_ text: String) -> String {
        let characters = Array(text.precomposedStringWithCanonicalMapping)
        var result = ""
        var pending = ""
        for (index, character) in characters.enumerated() {
            let previous = index > 0 ? characters[index - 1] : " "
            if character == "ή", !previous.isLetter,
                index + 1 == characters.count || !characters[index + 1].isLetter
            {
                result += pending.uppercased(with: locale) + "Ή"
                pending = ""
            } else if "άέήίόύώ".contains(previous), character == "ι" || character == "υ" {
                pending += character == "ι" ? "ϊ" : "ϋ"
            } else {
                pending.append(character)
            }
        }
        return result + pending.uppercased(with: locale)
    }

    /// Whether a letter after this text belongs to a word that started in it or before it.
    package static func endsInsideWord(_ text: String, after insideWord: Bool = false) -> Bool {
        text.reduce(insideWord) { $1.endsInsideWord(after: $0) }
    }

    // MARK: - CSS Text 3 §2.1.2 full-width & §2.1.3 full-size-kana

    private static func toFullWidth(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            let value = scalar.value
            if value == 0x0020 {
                output.append(UnicodeScalar(0x3000)!)
                index += 1
            } else if value >= 0x0021 && value <= 0x007E {
                output.append(UnicodeScalar(value + 0xFEE0)!)
                index += 1
            } else if let mapped = wideSymbolMap[value] {
                output.append(mapped)
                index += 1
            } else if value >= 0xFF61 && value <= 0xFF9F {
                let nextValue = index + 1 < scalars.count ? scalars[index + 1].value : 0
                if nextValue == 0xFF9E, let voiced = halfwidthKatakanaVoiced[value] {
                    output.append(voiced)
                    index += 2
                } else if nextValue == 0xFF9F, let semiVoiced = halfwidthKatakanaSemiVoiced[value] {
                    output.append(semiVoiced)
                    index += 2
                } else {
                    output.append(halfwidthKatakanaBase[Int(value - 0xFF61)])
                    index += 1
                }
            } else if let jamo = halfwidthHangulJamo(value) {
                output.append(jamo)
                index += 1
            } else {
                output.append(scalar)
                index += 1
            }
        }
        return String(output)
    }

    private static func toFullSizeKana(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        output.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            output.append(smallKanaMap[scalar.value] ?? scalar)
        }
        return String(output)
    }

    private static func halfwidthHangulJamo(_ value: UInt32) -> UnicodeScalar? {
        switch value {
        case 0xFFA0: return UnicodeScalar(0x3164)
        case 0xFFA1...0xFFBE: return UnicodeScalar(value - 0xCE70)
        case 0xFFC2...0xFFC7: return UnicodeScalar(value - 0xCE73)
        case 0xFFCA...0xFFCF: return UnicodeScalar(value - 0xCE75)
        case 0xFFD2...0xFFD7: return UnicodeScalar(value - 0xCE77)
        case 0xFFDA...0xFFDC: return UnicodeScalar(value - 0xCE79)
        default: return nil
        }
    }

    /// Non-ASCII Unicode `<wide>` and `<narrow>` inverse symbol mappings.
    private static let wideSymbolMap: [UInt32: UnicodeScalar] = [
        0x00A2: "\u{FFE0}", 0x00A3: "\u{FFE1}", 0x00AC: "\u{FFE2}", 0x00AF: "\u{FFE3}",
        0x00A6: "\u{FFE4}", 0x00A5: "\u{FFE5}", 0x20A9: "\u{FFE6}",
        0x2985: "\u{FF5F}", 0x2986: "\u{FF60}",
        0xFFE8: "\u{2502}", 0xFFE9: "\u{2190}", 0xFFEA: "\u{2191}", 0xFFEB: "\u{2192}",
        0xFFEC: "\u{2193}", 0xFFED: "\u{25A0}", 0xFFEE: "\u{25CB}",
    ]

    /// Halfwidth CJK punctuation and Katakana (`U+FF61`..`U+FF9F`) to fullwidth equivalents.
    private static let halfwidthKatakanaBase: [UnicodeScalar] = [
        "\u{3002}", "\u{300C}", "\u{300D}", "\u{3001}", "\u{30FB}", "\u{30F2}", "\u{30A1}", "\u{30A3}",
        "\u{30A5}", "\u{30A7}", "\u{30A9}", "\u{30E3}", "\u{30E5}", "\u{30E7}", "\u{30C3}", "\u{30FC}",
        "\u{30A2}", "\u{30A4}", "\u{30A6}", "\u{30A8}", "\u{30AA}", "\u{30AB}", "\u{30AD}", "\u{30AF}",
        "\u{30B1}", "\u{30B3}", "\u{30B5}", "\u{30B7}", "\u{30B9}", "\u{30BB}", "\u{30BD}", "\u{30BF}",
        "\u{30C1}", "\u{30C4}", "\u{30C6}", "\u{30C8}", "\u{30CA}", "\u{30CB}", "\u{30CC}", "\u{30CD}",
        "\u{30CE}", "\u{30CF}", "\u{30D2}", "\u{30D5}", "\u{30D8}", "\u{30DB}", "\u{30DE}", "\u{30DF}",
        "\u{30E0}", "\u{30E1}", "\u{30E2}", "\u{30E4}", "\u{30E6}", "\u{30E8}", "\u{30E9}", "\u{30EA}",
        "\u{30EB}", "\u{30EC}", "\u{30ED}", "\u{30EF}", "\u{30F3}", "\u{3099}", "\u{309A}",
    ]

    /// Halfwidth Katakana + `U+FF9E` (dakuten) precomposed fullwidth Katakana.
    private static let halfwidthKatakanaVoiced: [UInt32: UnicodeScalar] = [
        0xFF66: "\u{30FA}",  // ｦﾞ -> ヺ
        0xFF73: "\u{30F4}",  // ｳﾞ -> ヴ
        0xFF76: "\u{30AC}", 0xFF77: "\u{30AE}", 0xFF78: "\u{30B0}", 0xFF79: "\u{30B2}", 0xFF7A: "\u{30B4}",
        0xFF7B: "\u{30B6}", 0xFF7C: "\u{30B8}", 0xFF7D: "\u{30BA}", 0xFF7E: "\u{30BC}", 0xFF7F: "\u{30BE}",
        0xFF80: "\u{30C0}", 0xFF81: "\u{30C2}", 0xFF82: "\u{30C5}", 0xFF83: "\u{30C7}", 0xFF84: "\u{30C9}",
        0xFF8A: "\u{30D0}", 0xFF8B: "\u{30D3}", 0xFF8C: "\u{30D6}", 0xFF8D: "\u{30D9}", 0xFF8E: "\u{30DC}",
        0xFF9C: "\u{30F7}",  // ﾜﾞ -> ヷ
    ]

    /// Halfwidth Katakana + `U+FF9F` (handakuten) precomposed fullwidth Katakana.
    private static let halfwidthKatakanaSemiVoiced: [UInt32: UnicodeScalar] = [
        0xFF8A: "\u{30D1}", 0xFF8B: "\u{30D4}", 0xFF8C: "\u{30D7}", 0xFF8D: "\u{30DA}", 0xFF8E: "\u{30DD}",
    ]

    /// CSS Text 3 §2.1.3 small Kana -> full-size Kana mapping table.
    private static let smallKanaMap: [UInt32: UnicodeScalar] = [
        // Hiragana
        0x3041: "\u{3042}", 0x3043: "\u{3044}", 0x3045: "\u{3046}", 0x3047: "\u{3048}", 0x3049: "\u{304A}",
        0x3063: "\u{3064}", 0x3083: "\u{3084}", 0x3085: "\u{3086}", 0x3087: "\u{3088}", 0x308E: "\u{308F}",
        0x3095: "\u{304B}", 0x3096: "\u{3051}",
        // Small Kana Extension (Hiragana)
        0x1B132: "\u{3053}", 0x1B150: "\u{3090}", 0x1B151: "\u{3091}", 0x1B152: "\u{3092}",
        // Katakana
        0x30A1: "\u{30A2}", 0x30A3: "\u{30A4}", 0x30A5: "\u{30A6}", 0x30A7: "\u{30A8}", 0x30A9: "\u{30AA}",
        0x30C3: "\u{30C4}", 0x30E3: "\u{30E4}", 0x30E5: "\u{30E6}", 0x30E7: "\u{30E8}", 0x30EE: "\u{30EF}",
        0x30F5: "\u{30AB}", 0x30F6: "\u{30B1}",
        // Katakana Phonetic Extensions
        0x31F0: "\u{30AF}", 0x31F1: "\u{30B7}", 0x31F2: "\u{30B9}", 0x31F3: "\u{30C8}",
        0x31F4: "\u{30CC}", 0x31F5: "\u{30CF}", 0x31F6: "\u{30D2}", 0x31F7: "\u{30D5}",
        0x31F8: "\u{30D8}", 0x31F9: "\u{30DB}", 0x31FA: "\u{30E0}", 0x31FB: "\u{30E9}",
        0x31FC: "\u{30EA}", 0x31FD: "\u{30EB}", 0x31FE: "\u{30EC}", 0x31FF: "\u{30ED}",
        // Small Kana Extension (Katakana)
        0x1B155: "\u{30B3}", 0x1B164: "\u{30F0}", 0x1B165: "\u{30F1}", 0x1B166: "\u{30F2}",
        0x1B167: "\u{30F3}",
        // Halfwidth Katakana
        0xFF67: "\u{FF71}", 0xFF68: "\u{FF72}", 0xFF69: "\u{FF73}", 0xFF6A: "\u{FF74}",
        0xFF6B: "\u{FF75}", 0xFF6C: "\u{FF94}", 0xFF6D: "\u{FF95}", 0xFF6E: "\u{FF96}",
        0xFF6F: "\u{FF82}",
    ]
}

extension Character {
    fileprivate var base: Unicode.Scalar? { decomposed.first }

    fileprivate var decomposed: String.UnicodeScalarView {
        String(self).decomposedStringWithCanonicalMapping.unicodeScalars
    }

    fileprivate func endsInsideWord(after insideWord: Bool) -> Bool {
        if isASCII { return isLetter || isNumber || (self == "'" || self == "_") && insideWord }
        guard let scalar = unicodeScalars.first else { return insideWord }
        switch scalar {
        case "\u{B7}", "\u{2019}", "\u{2027}": return insideWord
        case "\u{200B}": return false
        default: break
        }
        if scalar.properties.generalCategory == .format { return insideWord }
        guard
            isLetter || isNumber || scalar.properties.changesWhenTitlecased || scalar.properties.isLowercase
                || scalar.properties.isUppercase
        else { return false }
        return !isIdeographic
    }
}

extension Box {
    var textTransform: TextTransform {
        TextTransform(textTransformKind, language: contentLanguage)
    }
}

extension Engine {
    /// Tell each text whether it continues a word that started in the text before it, through the
    /// boundaries of inline boxes. Text changes can move a word start into a later sibling.
    func markWordStarts(in box: Box) {
        var insideWord = false
        markWordStarts(in: box, insideWord: &insideWord)
    }

    private func markWordStarts(in box: Box, insideWord: inout Bool) {
        for child in box.children {
            if child.node.tag == "#text" {
                child.continuesWord = insideWord
                insideWord = TextTransform.endsInsideWord(child.node.data, after: insideWord)
            } else if child.outOfFlow {
                markWordStarts(in: child)
            } else if box.blockifiesChildren {
                insideWord = false
                markWordStarts(in: child)
            } else if floatSide(of: child) != nil {
                markWordStarts(in: child)
            } else if child.isInlineContainer {
                markWordStarts(in: child, insideWord: &insideWord)
            } else if !child.isWordBreakOpportunity {
                insideWord = false
                markWordStarts(in: child, insideWord: &insideWord)
                let childDisplay = child.displayKind
                if child.isReplaced || !(childDisplay == .inline || childDisplay.isInlinePrefixed) {
                    insideWord = false
                }
            }
        }
    }
}
