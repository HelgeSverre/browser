import Foundation

extension CharacterSet {
    static let cssWhitespace = CharacterSet(charactersIn: " \t\n\r\u{c}")
}

/// Scans CSS component values while preserving nested blocks, strings, and
/// escapes. Declaration parsing, selector values, and custom-property
/// substitution share this small structural layer.
enum CSSComponentScanner {
    static func splitTopLevel(_ text: String, separator: Character) -> [String] {
        var values: [String] = []
        var start = text.startIndex
        var index = text.startIndex
        var state = State()

        while index < text.endIndex {
            let character = text[index]
            let atTopLevel = state.consume(character)
            if atTopLevel, character == separator {
                values.append(String(text[start..<index]).trimmingCharacters(in: .cssWhitespace))
                start = text.index(after: index)
            }
            index = text.index(after: index)
        }

        let final = String(text[start...]).trimmingCharacters(in: .cssWhitespace)
        if !final.isEmpty { values.append(final) }
        return values
    }

    static func firstTopLevelColon(in text: String) -> String.Index? {
        var state = State()
        for index in text.indices {
            let character = text[index]
            if state.consume(character), character == ":" { return index }
        }
        return nil
    }

    static func matching(
        in text: String,
        from open: String.Index,
        open opening: Character,
        close closing: Character
    )
        -> String.Index?
    {
        var state = State()
        var sawOpening = false
        for index in text[open...].indices {
            let character = text[index]
            let stackWasEmpty = state.blocks.isEmpty
            _ = state.consume(character)
            if index == open {
                guard character == opening else { return nil }
                sawOpening = true
                continue
            }
            if sawOpening, character == closing, stackWasEmpty == false, state.blocks.isEmpty {
                return index
            }
        }
        return nil
    }

    /// CSS Syntax, consume a declaration. Only custom properties may combine
    /// a top-level curly block with other component values.
    static func declarationValue(_ text: String, custom: Bool) -> (text: String, important: Bool)? {
        var state = State()
        let startsWithBlock = !custom && text.first == "{"
        for index in text.indices {
            let character = text[index]
            guard state.consume(character) else { continue }
            if character == "!" {
                let suffix = text[text.index(after: index)...].trimmingCharacters(in: .cssWhitespace)
                guard cssUnescapeIdentifier(suffix)?.lowercased() == "important" else { return nil }
                let value = text[..<index].trimmingCharacters(in: .cssWhitespace)
                return custom || !value.isEmpty ? (value, true) : nil
            }
            if !custom && index != text.startIndex
                && (character == "{" || (startsWithBlock && !isCSSWhitespace(character)))
            {
                return nil
            }
            if character == ";" || character == ")" || character == "]" || character == "}" { return nil }
        }
        return custom || !text.isEmpty ? (text, false) : nil
    }

    private struct State {
        var blocks: [Character] = []
        var quote: Character?
        var escaped = false

        /// Reports whether the character was structurally at the top level
        /// before this character was consumed.
        mutating func consume(_ character: Character) -> Bool {
            let wasTopLevel = quote == nil && !escaped && blocks.isEmpty
            if escaped {
                escaped = false
                return wasTopLevel
            }
            if character == "\\" {
                escaped = true
                return wasTopLevel
            }
            if let quote {
                if character == quote { self.quote = nil }
                return wasTopLevel
            }
            if character == "\"" || character == "'" {
                quote = character
                return wasTopLevel
            }
            switch character {
            case "(": blocks.append(")")
            case "[": blocks.append("]")
            case "{": blocks.append("}")
            default:
                if character == blocks.last { _ = blocks.popLast() }
            }
            return wasTopLevel
        }
    }
}

/// Decodes CSS escapes in an identifier. Callers validate the resulting name
/// for the grammar that owns it.
func cssUnescapeIdentifier(_ source: String) -> String? {
    guard source.utf8.contains(0x5C) else { return source }
    var output = ""
    var index = source.startIndex
    while index < source.endIndex {
        let character = source[index]
        guard character == "\\" else {
            output.append(character)
            index = source.index(after: index)
            continue
        }

        let escaped = source.index(after: index)
        guard escaped < source.endIndex, !isCSSNewline(source[escaped]) else { return nil }
        if let first = cssHexValue(source[escaped]) {
            var value = first
            var count = 1
            var cursor = source.index(after: escaped)
            while cursor < source.endIndex, count < 6, let digit = cssHexValue(source[cursor]) {
                value = value * 16 + digit
                count += 1
                cursor = source.index(after: cursor)
            }
            if cursor < source.endIndex, isCSSWhitespace(source[cursor]) {
                cursor = source.index(after: cursor)
            }
            let scalar = Unicode.Scalar(value == 0 ? 0xFFFD : value) ?? "\u{FFFD}"
            output.unicodeScalars.append(scalar)
            index = cursor
        } else {
            output.append(source[escaped])
            index = source.index(after: escaped)
        }
    }
    return output
}

private func cssHexValue(_ character: Character) -> UInt32? {
    guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return nil }
    switch scalar.value {
    case 48...57: return scalar.value - 48
    case 65...70: return scalar.value - 55
    case 97...102: return scalar.value - 87
    default: return nil
    }
}

private func isCSSWhitespace(_ character: Character) -> Bool {
    character == " " || character == "\t" || character == "\n" || character == "\r" || character == "\u{000C}"
}

private func isCSSNewline(_ character: Character) -> Bool {
    character == "\n" || character == "\r" || character == "\u{000C}"
}
