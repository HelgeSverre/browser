import Foundation

/// CSS Syntax preprocessing occurs before tokenization. Swift strings
/// already repair malformed UTF-16, leaving the null and newline conversions
/// that can affect selector parsing.
enum CSSInput {
    static func preprocess(_ source: String) -> String {
        guard source.utf8.contains(where: { $0 == 0 || $0 == 13 || $0 == 12 }) else { return source }
        var result = String.UnicodeScalarView()
        let scalars = Array(source.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            switch scalar.value {
            case 0:
                result.append("\u{FFFD}")
            case 0x0D:
                result.append("\n")
                if index + 1 < scalars.count, scalars[index + 1].value == 0x0A { index += 1 }
            case 0x0C:
                result.append("\n")
            default:
                result.append(scalar)
            }
            index += 1
        }
        return String(result)
    }
}

extension CharacterSet {
    static let cssWhitespace = CharacterSet(charactersIn: " \t\n\r\u{c}")
}

extension StringProtocol {
    /// An odd run of backslashes escapes the next space or tab, making it
    /// part of the last token instead of whitespace between tokens.
    func trimmingCSSWhitespace() -> String { String(trimmingCSSWhitespaceSlice()) }

    fileprivate func trimmingCSSWhitespaceSlice() -> SubSequence {
        let content = drop(while: isCSSWhitespace)
        var end = content.endIndex
        while end > content.startIndex {
            let index = content.index(before: end)
            guard isCSSWhitespace(content[index]) else { break }
            if content[..<index].reversed().prefix(while: { $0 == "\\" }).count % 2 == 1 { break }
            end = index
        }
        return content[..<end]
    }
}

extension String {
    /// Returns the closing slash, or endIndex for an unterminated comment.
    func cssCommentEnd(startingAt start: Index) -> Index? {
        let slash = index(after: start)
        guard slash < endIndex, self[slash] == "*" else { return nil }
        var cursor = index(after: slash)
        while cursor < endIndex {
            guard self[cursor] == "*" else {
                cursor = index(after: cursor)
                continue
            }
            let next = index(after: cursor)
            if next < endIndex, self[next] == "/" { return next }
            cursor = next
        }
        return endIndex
    }
}

/// Scans CSS component values while preserving nested blocks, strings, and
/// escapes. Declaration parsing, selector values, and custom-property
/// substitution share this small structural layer.
enum CSSComponentScanner {
    static func splitTopLevel(_ text: String, separator: Character, keepEmptyLast: Bool = false) -> [String] {
        splitSlices(text, separator: separator, keepEmptyLast: keepEmptyLast).map(String.init)
    }

    private static func splitSlices(_ text: String, separator: Character, keepEmptyLast: Bool = false)
        -> [Substring]
    {
        var values: [Substring] = []
        var start = text.startIndex
        var index = text.startIndex
        var state = State()

        while index < text.endIndex {
            let character = text[index]
            let atTopLevel = state.consume(text, at: index)
            if atTopLevel, character == separator {
                values.append(text[start..<index].trimmingCSSWhitespaceSlice())
                start = text.index(after: index)
            }
            index = text.index(after: index)
        }

        let final = text[start...].trimmingCSSWhitespaceSlice()
        if keepEmptyLast || !final.isEmpty { values.append(final) }
        return values
    }

    static func ruleBoundary(in text: String, from start: String.Index) -> String.Index? {
        var state = State()
        for index in text[start...].indices {
            if state.consume(text, at: index), text[index] == "{" || text[index] == ";" {
                return index
            }
        }
        return nil
    }

    static func strippingComments(_ text: String, separator: String = " ") -> String {
        guard text.utf8.contains(0x2F), text.contains("/*") else { return text }
        var result = ""
        var state = State()
        var start = text.startIndex
        var index = start
        while index < text.endIndex {
            _ = state.consume(text, at: index)
            if let close = state.commentEnd {
                result += text[start..<index]
                if close == text.endIndex { return result }
                result += separator
                index = text.index(after: close)
                start = index
            } else {
                index = text.index(after: index)
            }
        }
        result += text[start...]
        return result
    }

    /// The nesting selector can occur inside a functional pseudo-class.
    /// Ampersands in quoted text, attributes, comments and escapes are inert.
    static func containsNestingSelector(_ text: String) -> Bool {
        guard text.utf8.contains(0x26) else { return false }
        var state = State()
        for index in text.indices {
            let escaped = state.escaped
            _ = state.consume(text, at: index)
            if text[index] == "&", !escaped, state.quote == nil, state.commentEnd == nil,
                !state.blocks.contains("]")
            {
                return true
            }
        }
        return false
    }

    enum StyleBlockItem {
        case declarations(Substring)
        case rule(prelude: String, body: Substring)
    }

    /// A rule ends at its closing brace. A declaration, including a custom
    /// property containing blocks, consumes through the next top-level semicolon.
    static func styleBlock(_ text: String) -> [StyleBlockItem] {
        guard text.utf8.contains(0x7B) else { return [.declarations(text[...])] }
        var items: [StyleBlockItem] = []
        var run = text.startIndex
        var start = run
        var index = start
        var state = State()
        var declaration = false
        while index < text.endIndex {
            let character = text[index]
            if state.consume(text, at: index) {
                if character == ";" {
                    start = text.index(after: index)
                    declaration = false
                } else if character == "{", !declaration {
                    let prelude = strippingComments(String(text[start..<index])).trimmingCSSWhitespace()
                    // A complete curly block can be the whole value of an
                    // ordinary property. Only custom values may mix it with
                    // other top-level tokens.
                    declaration =
                        Selector.startsWithCustomProperty(prelude)
                        || (prelude.last == ":" && firstTopLevelColon(in: prelude) == prelude.indices.last)
                    if !declaration {
                        if run < start { items.append(.declarations(text[run..<start])) }
                        let end = matching(in: text, from: index, open: "{", close: "}") ?? text.endIndex
                        let body = text[text.index(after: index)..<end]
                        items.append(.rule(prelude: prelude, body: body))
                        index = end == text.endIndex ? end : text.index(after: end)
                        run = index
                        start = index
                        state = State()
                        continue
                    }
                }
            }
            index = text.index(after: index)
        }
        if run < text.endIndex { items.append(.declarations(text[run...])) }
        return items
    }

    /// An at-rule ending in a block consumes no trailing semicolon. Continue
    /// scanning the same declaration-list item after its matching brace.
    static func declarationItems(in text: String) -> [Substring] {
        let items = splitSlices(text, separator: ";")
        guard text.utf8.contains(0x40) || text.contains("/*") else { return items }
        return items.compactMap { slice in
            let item = String(slice)
            var index = item.startIndex
            while index < item.endIndex {
                if isCSSWhitespace(item[index]) {
                    index = item.index(after: index)
                } else if item[index] == "/", let end = item.cssCommentEnd(startingAt: index) {
                    guard end < item.endIndex else { return nil }
                    index = item.index(after: end)
                } else if item[index] == "@" {
                    guard let open = ruleBoundary(in: item, from: index), item[open] == "{",
                        let end = matching(in: item, from: open, open: "{", close: "}")
                    else { return nil }
                    index = item.index(after: end)
                } else {
                    return slice.dropFirst(item.distance(from: item.startIndex, to: index))
                }
            }
            return nil
        }
    }

    static func firstTopLevelColon(in text: String) -> String.Index? {
        var state = State()
        for index in text.indices {
            let character = text[index]
            if state.consume(text, at: index), character == ":" { return index }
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
            _ = state.consume(text, at: index)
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
            let top = state.consume(text, at: index)
            guard !state.unmatchedClosing else { return nil }
            guard top else { continue }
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
        guard custom || !text.isEmpty else { return nil }
        // At EOF, strings and simple blocks are closed implicitly. A final
        // escape consumes U+FFFD, except inside a string where it is ignored.
        var completed = text
        if state.escaped {
            completed.removeLast()
            if state.quote == nil { completed.append("\u{FFFD}") }
        }
        if let quote = state.quote { completed.append(quote) }
        completed.append(contentsOf: state.blocks.reversed())
        return (completed, false)
    }

    private struct State {
        var blocks: [Character] = []
        var quote: Character?
        var escaped = false
        var unmatchedClosing = false
        var commentEnd: String.Index?

        /// Reports whether the character was structurally at the top level
        /// before this character was consumed.
        mutating func consume(_ text: String, at index: String.Index) -> Bool {
            if let close = commentEnd {
                if index <= close { return false }
                commentEnd = nil
            }
            let character = text[index]
            if character == "/", !escaped, quote == nil, let end = text.cssCommentEnd(startingAt: index) {
                commentEnd = end
                return false
            }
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
            case ")", "]", "}":
                if character == blocks.last { blocks.removeLast() } else { unmatchedClosing = true }
            default: break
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

        guard let escaped = cssEscape(in: source, at: index) else { return nil }
        output.append(escaped.character)
        index = escaped.end
    }
    return output
}

/// Consumes a simple or hexadecimal escape and its optional whitespace terminator.
/// The caller handles newlines and EOF according to the token being consumed.
func cssEscape<Input: Collection>(in source: Input, at slash: Input.Index) -> (
    character: Character, end: Input.Index
)?
where Input.Element == Character {
    let start = source.index(after: slash)
    guard start != source.endIndex, !isCSSNewline(source[start]) else { return nil }
    guard var value = cssHexValue(source[start]) else {
        return (source[start], source.index(after: start))
    }
    var end = source.index(after: start)
    var count = 1
    while count < 6, end < source.endIndex, let digit = cssHexValue(source[end]) {
        value = value * 16 + digit
        count += 1
        end = source.index(after: end)
    }
    if end < source.endIndex, isCSSWhitespace(source[end]) { end = source.index(after: end) }
    let scalar = Unicode.Scalar(value == 0 ? 0xFFFD : value) ?? "\u{FFFD}"
    return (Character(scalar), end)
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

func isCSSWhitespace(_ character: Character) -> Bool {
    character == " " || character == "\t" || isCSSNewline(character)
}

func isCSSNewline(_ character: Character) -> Bool {
    character == "\n" || character == "\r" || character == "\r\n" || character == "\u{000C}"
}
