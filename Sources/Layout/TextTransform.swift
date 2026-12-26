import CSS
import DOM
import Foundation

/// CSS Text 3 §2.1. White space stays as it is, because it collapses after the transformation.
package struct TextTransform: Equatable {
    private enum Mapping { case none, uppercase, lowercase, capitalize }

    private let mapping: Mapping
    /// The language, if its letters change case in their own way.
    private let language: String?

    package init(_ style: String, of element: @autoclosure () -> Node?) {
        self.init(TextTransformKind(style), of: element())
    }

    init(_ kind: TextTransformKind, of element: @autoclosure () -> Node?) {
        mapping =
            switch kind {
            case .uppercase: .uppercase
            case .lowercase: .lowercase
            case .capitalize: .capitalize
            default: .none
            }
        guard mapping != .none,
            let language = element().flatMap(contentLanguage)?.prefix(while: { $0 != "-" }),
            ["az", "el", "lt", "nl", "tr"].contains(language)
        else {
            self.language = nil
            return
        }
        self.language = String(language)
    }

    private var locale: Locale { Locale(identifier: language ?? "en") }

    /// `continuesWord` tells whether the text before it ends inside a word.
    package func apply(to text: String, continuesWord: Bool = false) -> String {
        switch mapping {
        case .none: return text
        case .uppercase:
            guard let language else { return text.uppercased() }
            return language == "el" ? greekUppercase(text) : text.uppercased(with: locale)
        case .lowercase:
            // Only the locale's mapping knows the final sigma.
            guard language != nil || text.unicodeScalars.contains("\u{3A3}") else { return text.lowercased() }
            return text.lowercased(with: locale)
        case .capitalize: return capitalized(text, continuesWord: continuesWord)
        }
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
        TextTransform(textTransformKind, of: node.elementAncestors.first)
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
