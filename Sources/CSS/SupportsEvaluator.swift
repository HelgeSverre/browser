import DOM
import Foundation
import Platform

extension StyleSheet {
    /// The one-argument form of CSS.supports takes a supports condition, or a
    /// bare declaration that is evaluated as if it were enclosed in parentheses.
    package static func supports(_ source: String) -> Bool {
        supportsCondition(source) ?? supportsCondition("(" + source + ")") ?? false
    }

    /// CSS Conditional 3 §6. Returns nil when the text is not a valid
    /// `<supports-condition>`, which makes an `@supports` rule ignored.
    /// Unknown parenthesized or functional tests parse as false.
    package static func supportsCondition(_ source: String) -> Bool? {
        guard NativeStackLimit().hasSpace else { return nil }
        let text = source.trimmingASCIIWhitespace()
        var index = text.startIndex
        func skipWhitespace() {
            while index < text.endIndex, isCSSWhitespace(text[index]) { index = text.index(after: index) }
        }
        // Consumes a keyword followed by whitespace.
        func keyword(_ word: String) -> Bool {
            guard String(text[index...].prefix(word.count)).asciiLowercased == word else { return false }
            let next = text.index(index, offsetBy: word.count)
            guard next < text.endIndex, isCSSWhitespace(text[next]) else { return false }
            index = next
            return true
        }
        func inParens() -> Bool? {
            skipWhitespace()
            guard index < text.endIndex else { return nil }
            var name = ""
            if text[index] != "(" {
                let start = index
                while index < text.endIndex,
                    text[index].isLetter || text[index].isNumber || text[index] == "-"
                {
                    index = text.index(after: index)
                }
                name = String(text[start..<index]).asciiLowercased
                guard !name.isEmpty, index < text.endIndex, text[index] == "(" else { return nil }
            }
            guard let close = matchingParen(in: text, from: index) else { return nil }
            let inner = String(text[text.index(after: index)..<close])
            index = text.index(after: close)
            switch name {
            case "":
                if let nested = supportsCondition(inner) { return nested }
                return firstTopLevelColon(inner) != nil && supportsDeclaration(inner)
            case "selector": return ElementSelector.supports(inner)
            case "font-format": return supportsIdent(inner).map(FontFaceSource.supportsFormat) ?? false
            case "font-tech": return supportsIdent(inner).map(FontFaceSource.supportsTechnology) ?? false
            case "at-rule": return supportsAtRule(inner).map(supportedAtRules.contains) ?? false
            default: return false
            }
        }
        if keyword("not") {
            guard let operand = inParens() else { return nil }
            skipWhitespace()
            return index == text.endIndex ? !operand : nil
        }
        guard var result = inParens() else { return nil }
        var combinator: String?
        while true {
            skipWhitespace()
            if index == text.endIndex { return result }
            guard let word = ["and", "or"].first(where: keyword), combinator ?? word == word,
                let operand = inParens()
            else { return nil }
            combinator = word
            result = word == "and" ? result && operand : result || operand
        }
    }

    /// At-rules implemented by the cascade and stylesheet parser. `@charset` is excluded per
    /// CSS Conditional 5, and `@page` is CSSOM-only rather than implemented in layout.
    private static let supportedAtRules: Set<String> = [
        "@import", "@namespace", "@layer", "@media", "@container", "@supports",
        "@scope", "@starting-style", "@font-face", "@keyframes", "@-webkit-keyframes", "@property",
        "@counter-style", "@position-try",
    ]

    /// Parses a single `<ident-token>` inside `@supports` functions like `font-format()` / `font-tech()`.
    private static func supportsIdent(_ raw: String) -> String? {
        let trimmed = CSSComponentScanner.strippingComments(raw, separator: " ").trimmingCSSWhitespace()
        return singleCSSIdentifier(trimmed[...])
    }

    /// Parses a single `<at-keyword-token>` inside `@supports at-rule()`.
    private static func supportsAtRule(_ raw: String) -> String? {
        let trimmed = CSSComponentScanner.strippingComments(raw, separator: " ").trimmingCSSWhitespace()
        guard trimmed.utf8.first == 0x40 else { return nil }
        return singleCSSIdentifier(trimmed.dropFirst()).map { "@" + $0 }
    }

    private static func singleCSSIdentifier(_ source: Substring) -> String? {
        guard let first = source.first else { return nil }
        // CSS Syntax §4.3.10: an identifier cannot start with a digit, "--" is valid, lone "-" is not.
        if first.isASCII && first.isNumber { return nil }
        if first == "-", source.count == 1 { return nil }
        var output = ""
        var index = source.startIndex
        while index < source.endIndex {
            let character = source[index]
            if character == "\\" {
                guard let escaped = cssEscape(in: source, at: index) else { return nil }
                output.append(escaped.character)
                index = escaped.end
            } else if !character.isASCII || character.isLetter || character.isNumber
                || character == "-" || character == "_"
            {
                output.append(character)
                index = source.index(after: index)
            } else {
                return nil
            }
        }
        return output.isEmpty ? nil : output.asciiLowercased
    }

    private static func supportsDeclaration(_ source: String) -> Bool {
        let text = source.trimmingASCIIWhitespaceSlice()
        guard let index = CSSComponentScanner.firstTopLevelColon(in: text) else { return false }
        let property = text[..<index].trimmingASCIIWhitespace()
        let value = String(text[text.index(after: index)...])
        return propertyValue(value, for: property) != nil
    }
}
