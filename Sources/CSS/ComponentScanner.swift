import Foundation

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
                values.append(String(text[start..<index]).trimmingCharacters(in: .whitespacesAndNewlines))
                start = text.index(after: index)
            }
            index = text.index(after: index)
        }

        let final = String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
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

    static func topLevelExclamation(in text: String) -> String.Index? {
        var result: String.Index?
        var state = State()
        for index in text.indices {
            let character = text[index]
            if state.consume(character), character == "!" {
                guard result == nil else { return nil }
                result = index
            }
        }
        return result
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
            let scalar = value == 0 || value > 0x10FFFF ? UnicodeScalar(0xFFFD)! : UnicodeScalar(value)!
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
