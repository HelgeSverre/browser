import DOM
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

@inline(__always)
func isCSSWhitespaceByte(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C
}

@inline(__always)
func isCSSNewlineByte(_ byte: UInt8) -> Bool {
    byte == 0x0A || byte == 0x0D || byte == 0x0C
}

/// Fast rejection for the common case with no pending substitutions.
/// The resolver checks token boundaries and skips quoted strings and comments.
func containsSubstitutionFunction(_ value: String) -> Bool {
    let bytes = value.utf8
    var start = bytes.startIndex
    while let open = bytes[start...].firstIndex(of: 0x28) {
        if let name = bytes.index(open, offsetBy: -3, limitedBy: bytes.startIndex) {
            let prefix = bytes[name..<open]
            if isASCIIEqualIgnoringCase(prefix, "var") || isASCIIEqualIgnoringCase(prefix, "env") {
                return true
            }
        }
        start = bytes.index(after: open)
    }
    return false
}

@inline(__always)
func isASCIIEqualIgnoringCase(_ bytes: Substring.UTF8View, _ lowercaseASCII: StaticString) -> Bool {
    guard bytes.count == lowercaseASCII.utf8CodeUnitCount else { return false }
    return lowercaseASCII.withUTF8Buffer { target in
        var i = bytes.startIndex
        for j in 0..<target.count {
            let b = bytes[i]
            let folded = (b >= 0x41 && b <= 0x5A) ? b &+ 32 : b
            if folded != target[j] { return false }
            bytes.formIndex(after: &i)
        }
        return true
    }
}

/// Returns whether `haystack` contains `lowercaseNeedle` using ASCII case folding
/// without bridging to Foundation / `NSString`.
func containsASCIICaseInsensitive(_ haystack: Substring.UTF8View, _ lowercaseNeedle: StaticString) -> Bool {
    let needleCount = lowercaseNeedle.utf8CodeUnitCount
    guard needleCount > 0 else { return true }
    return lowercaseNeedle.withUTF8Buffer { needle in
        let first = needle[0]
        let firstUpper = (first >= 0x61 && first <= 0x7A) ? first &- 32 : first
        if let result = haystack.withContiguousStorageIfAvailable({ buf in
            guard buf.count >= needleCount, let base = buf.baseAddress else { return false }
            let lastStart = buf.count - needleCount
            var i = 0
            while i <= lastStart {
                let b = base[i]
                if b == first || b == firstUpper {
                    var j = 1
                    while j < needleCount {
                        let cb = base[i &+ j]
                        let folded = (cb >= 0x41 && cb <= 0x5A) ? cb &+ 32 : cb
                        if folded != needle[j] { break }
                        j &+= 1
                    }
                    if j == needleCount { return true }
                }
                i &+= 1
            }
            return false
        }) {
            return result
        }
        let hayCount = haystack.count
        guard hayCount >= needleCount else { return false }
        var index = haystack.startIndex
        let end = haystack.endIndex
        var remaining = hayCount
        while remaining >= needleCount {
            let b = haystack[index]
            if b == first || b == firstUpper {
                var cursor = haystack.index(after: index)
                var j = 1
                while j < needleCount, cursor < end {
                    let cb = haystack[cursor]
                    let folded = (cb >= 0x41 && cb <= 0x5A) ? cb &+ 32 : cb
                    if folded != needle[j] { break }
                    j &+= 1
                    haystack.formIndex(after: &cursor)
                }
                if j == needleCount { return true }
            }
            haystack.formIndex(after: &index)
            remaining -= 1
        }
        return false
    }
}

extension Substring {
    func trimmingASCIIWhitespaceSlice() -> Substring {
        let bytes = utf8
        var start = bytes.startIndex
        var end = bytes.endIndex
        while start < end, isCSSWhitespaceByte(bytes[start]) {
            bytes.formIndex(after: &start)
        }
        while end > start {
            let prev = bytes.index(before: end)
            guard isCSSWhitespaceByte(bytes[prev]) else { break }
            end = prev
        }
        return self[start..<end]
    }

    func trimmingASCIIWhitespace() -> String {
        String(trimmingASCIIWhitespaceSlice())
    }

    /// An odd run of backslashes escapes the next space or tab, making it
    /// part of the last token instead of whitespace between tokens.
    func trimmingCSSWhitespaceSlice() -> Substring {
        let bytes = utf8
        var start = bytes.startIndex
        var end = bytes.endIndex
        while start < end, isCSSWhitespaceByte(bytes[start]) {
            bytes.formIndex(after: &start)
        }
        while end > start {
            let prev = bytes.index(before: end)
            guard isCSSWhitespaceByte(bytes[prev]) else { break }
            var slashes = 0
            var cursor = prev
            while cursor > start {
                let before = bytes.index(before: cursor)
                guard bytes[before] == 0x5C else { break }
                slashes += 1
                cursor = before
            }
            if slashes & 1 == 1 { break }
            end = prev
        }
        return self[start..<end]
    }

    func trimmingCSSWhitespace() -> String {
        String(trimmingCSSWhitespaceSlice())
    }
}

extension String {
    func trimmingASCIIWhitespaceSlice() -> Substring {
        self[...].trimmingASCIIWhitespaceSlice()
    }

    func trimmingASCIIWhitespace() -> String {
        let slice = trimmingASCIIWhitespaceSlice()
        if slice.startIndex == startIndex && slice.endIndex == endIndex { return self }
        return String(slice)
    }

    func trimmingCSSWhitespace() -> String {
        let slice = self[...].trimmingCSSWhitespaceSlice()
        if slice.startIndex == startIndex && slice.endIndex == endIndex { return self }
        return String(slice)
    }

    /// Returns the closing slash, or endIndex for an unterminated comment.
    func cssCommentEnd(startingAt start: Index) -> Index? {
        cssCommentEndUTF8(in: self[...].utf8, startingAt: start)
    }
}

@inline(__always)
func cssCommentEndUTF8(in bytes: Substring.UTF8View, startingAt start: String.Index) -> String.Index? {
    let slash = bytes.index(after: start)
    let end = bytes.endIndex
    guard slash < end, bytes[slash] == 0x2A else { return nil }
    var cursor = bytes.index(after: slash)
    while cursor < end {
        if bytes[cursor] == 0x2A {
            let next = bytes.index(after: cursor)
            if next < end, bytes[next] == 0x2F { return next }
            cursor = next
        } else {
            bytes.formIndex(after: &cursor)
        }
    }
    return end
}

/// Scans CSS component values while preserving nested blocks, strings, and
/// escapes. Declaration parsing, selector values, and custom-property
/// substitution share this small structural layer.
enum CSSComponentScanner {
    static func splitTopLevel(_ text: String, separator: Character, keepEmptyLast: Bool = false) -> [String] {
        if let sepByte = separator.asciiValue {
            return splitSlices(text[...], separator: sepByte, keepEmptyLast: keepEmptyLast).map(String.init)
        }
        var values: [Substring] = []
        var start = text.startIndex
        var state = State()
        for index in text.indices {
            let (top, _) = state.consume(text, at: index)
            if top, text[index] == separator {
                values.append(text[start..<index].trimmingCSSWhitespaceSlice())
                start = text.index(after: index)
            }
        }
        let final = text[start...].trimmingCSSWhitespaceSlice()
        if keepEmptyLast || !final.isEmpty { values.append(final) }
        return values.map(String.init)
    }

    static func splitTopLevelWhitespace(_ text: String) -> [String] {
        var result: [String] = []
        let bytes = text[...].utf8
        var start: String.Index?
        var index = bytes.startIndex
        var state = State()
        while index < bytes.endIndex {
            let (top, byte) = state.consume(bytes, at: index)
            if let close = state.commentEnd {
                if state.blocks.isEmpty, state.quote == nil {
                    if let s = start {
                        result.append(String(text[s..<index]))
                        start = nil
                    }
                }
                if close == bytes.endIndex { break }
                index = bytes.index(after: close)
                state.commentEnd = nil
                continue
            }
            if top, isCSSWhitespaceByte(byte) {
                if let s = start {
                    result.append(String(text[s..<index]))
                    start = nil
                }
            } else if start == nil {
                start = index
            }
            bytes.formIndex(after: &index)
        }
        if let s = start { result.append(String(text[s...])) }
        return result
    }

    private static func splitSlices(_ text: Substring, separator: UInt8, keepEmptyLast: Bool = false)
        -> [Substring]
    {
        let bytes = text.utf8
        let end = bytes.endIndex
        var values: [Substring] = []
        var start = bytes.startIndex
        var index = start
        var state = State()
        while index < end {
            let (top, byte) = state.consume(bytes, at: index)
            if let close = state.commentEnd {
                if close == end { break }
                index = bytes.index(after: close)
                state.commentEnd = nil
                continue
            }
            if top, byte == separator {
                values.append(text[start..<index].trimmingCSSWhitespaceSlice())
                start = bytes.index(after: index)
            }
            bytes.formIndex(after: &index)
        }

        let final = text[start...].trimmingCSSWhitespaceSlice()
        if keepEmptyLast || !final.isEmpty { values.append(final) }
        return values
    }

    static func ruleBoundary(in text: String, from start: String.Index) -> String.Index? {
        ruleBoundary(in: text[...], from: start)
    }

    static func ruleBoundary(in text: Substring, from start: String.Index) -> String.Index? {
        let bytes = text.utf8
        let end = bytes.endIndex
        var state = State()
        var index = start
        while index < end {
            let (top, byte) = state.consume(bytes, at: index)
            if let close = state.commentEnd {
                if close == end { return nil }
                index = bytes.index(after: close)
                state.commentEnd = nil
                continue
            }
            if top, byte == 0x7B || byte == 0x3B { return index }
            bytes.formIndex(after: &index)
        }
        return nil
    }

    @inline(__always)
    private static func containsCommentStart(_ bytes: Substring.UTF8View) -> Bool {
        var i = bytes.startIndex
        let end = bytes.endIndex
        while i < end {
            if bytes[i] == 0x2F {
                let next = bytes.index(after: i)
                if next < end, bytes[next] == 0x2A { return true }
            }
            bytes.formIndex(after: &i)
        }
        return false
    }

    static func strippingComments(_ text: String, separator: String = " ") -> String {
        let slice = text[...]
        guard containsCommentStart(slice.utf8) else { return text }
        return String(strippingCommentsSlow(slice) { _, _, _ in separator })
    }

    static func strippingComments(_ text: Substring, separator: String = " ") -> Substring {
        guard containsCommentStart(text.utf8) else { return text }
        return strippingCommentsSlow(text) { _, _, _ in separator }[...]
    }

    /// CSS Syntax §4.3.2. A comment in a selector is no descendant combinator, but the tokens beside it
    /// stay apart. No selector contains the slash that keeps them so.
    static func strippingSelectorComments(_ text: Substring) -> Substring {
        guard containsCommentStart(text.utf8) else { return text }
        func isName(_ character: Character) -> Bool {
            !character.isASCII || character.isLetter || character.isNumber || character == "-"
                || character == "_"
        }
        return strippingCommentsSlow(text) { stripped, next, block in
            guard let previous = stripped.last, let next else { return "" }
            let joins =
                isName(previous) && (isName(next) || next == "\\" || next == "(")
                || previous == "#" && (isName(next) || next == "\\")
            guard joins else { return "" }
            return block == 0x5D || block == 0x29 && endsInTokenList(stripped) ? " " : "/"
        }[...]
    }

    /// Whether the open parenthesis takes a list of tokens, which whitespace may separate: the formula of
    /// an `:nth-*()` selector or the names of `::part()`.
    private static func endsInTokenList(_ text: String) -> Bool {
        var depth = 0
        guard
            let open = text.lastIndex(where: { character in
                if character == ")" { depth += 1 }
                if character == "(" { depth -= 1 }
                return depth < 0
            })
        else { return false }
        let name = text[..<open].reversed().prefix { $0.isLetter || $0 == "-" || $0 == ":" }
        let function = String(name.reversed()).asciiLowercased
        if function.hasSuffix("::part") { return true }
        guard function.contains(":nth-") else { return false }
        let words = text[text.index(after: open)...].split(whereSeparator: \.isWhitespace)
        return !words.dropLast().contains { $0.lowercased() == "of" }
    }

    /// The text before the block of a rule. `clean` removes what may precede the rule.
    static func rulePrelude(_ text: Substring, clean: (String) -> String = { $0 }) -> String {
        let prelude = clean(strippingComments(text).trimmingCSSWhitespace())
        guard prelude.utf8.first != 0x40, containsCommentStart(text.utf8) else { return prelude }
        return clean(strippingSelectorComments(text).trimmingCSSWhitespace())
    }

    private static func strippingCommentsSlow(
        _ text: Substring,
        separator: (_ stripped: String, _ next: Character?, _ block: UInt8?) -> String
    ) -> String {
        let bytes = text.utf8
        let end = bytes.endIndex
        var result = ""
        var state = State()
        var start = bytes.startIndex
        var index = start
        while index < end {
            _ = state.consume(bytes, at: index)
            if let close = state.commentEnd {
                result += text[start..<index]
                if close == end { return result }
                index = bytes.index(after: close)
                result += separator(result, index < end ? text[index] : nil, state.blocks.last)
                start = index
                state.commentEnd = nil
            } else {
                bytes.formIndex(after: &index)
            }
        }
        result += text[start...]
        return result
    }

    /// The nesting selector can occur inside a functional pseudo-class.
    /// Ampersands in quoted text, attributes, comments and escapes are inert.
    static func containsNestingSelector(_ text: String) -> Bool {
        let bytes = text[...].utf8
        guard bytes.contains(0x26) else { return false }
        let end = bytes.endIndex
        var state = State()
        var index = bytes.startIndex
        while index < end {
            let (_, byte) = state.consume(bytes, at: index)
            if let close = state.commentEnd {
                if close == end { return false }
                index = bytes.index(after: close)
                state.commentEnd = nil
                continue
            }
            if byte == 0x26, !state.blocks.contains(0x5D) { return true }
            bytes.formIndex(after: &index)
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
        styleBlock(text[...])
    }

    static func styleBlock(_ text: Substring) -> [StyleBlockItem] {
        let bytes = text.utf8
        guard bytes.contains(0x7B) else { return [.declarations(text)] }
        let end = bytes.endIndex
        var items: [StyleBlockItem] = []
        var run = bytes.startIndex
        var start = run
        var index = start
        var state = State()
        var declaration = false
        while index < end {
            let (top, byte) = state.consume(bytes, at: index)
            if let close = state.commentEnd {
                if close == end { break }
                index = bytes.index(after: close)
                state.commentEnd = nil
                continue
            }
            if top {
                if byte == 0x3B {
                    start = bytes.index(after: index)
                    declaration = false
                } else if byte == 0x7B, !declaration {
                    let prelude = strippingComments(text[start..<index]).trimmingCSSWhitespace()
                    // A complete curly block can be the whole value of an
                    // ordinary property. Only custom values may mix it with
                    // other top-level tokens.
                    let preludeBytes = prelude.utf8
                    declaration =
                        Selector.startsWithCustomProperty(prelude)
                        || (preludeBytes.last == 0x3A
                            && firstTopLevelColon(in: prelude[...])
                                == preludeBytes.index(before: preludeBytes.endIndex))
                    if !declaration {
                        if run < start { items.append(.declarations(text[run..<start])) }
                        let closeBrace = matching(in: text, from: index, open: 0x7B, close: 0x7D) ?? end
                        let body = text[bytes.index(after: index)..<closeBrace]
                        items.append(.rule(prelude: prelude, body: body))
                        index = closeBrace == end ? closeBrace : bytes.index(after: closeBrace)
                        run = index
                        start = index
                        state = State()
                        continue
                    }
                }
            }
            bytes.formIndex(after: &index)
        }
        if run < end { items.append(.declarations(text[run...])) }
        return items
    }

    /// An at-rule ending in a block consumes no trailing semicolon. Continue
    /// scanning the same declaration-list item after its matching brace.
    static func declarationItems(in text: String) -> [Substring] {
        declarationItems(in: text[...])
    }

    static func declarationItems(in text: Substring) -> [Substring] {
        splitSlices(text, separator: 0x3B).compactMap { slice in
            // The split already trimmed the slice. Only a leading at-rule
            // or comment can hide the start of a declaration.
            let bytes = slice.utf8
            guard let first = bytes.first else { return nil }
            guard first == 0x40 || first == 0x2F else { return slice }
            let end = bytes.endIndex
            var index = bytes.startIndex
            while index < end {
                let byte = bytes[index]
                if isCSSWhitespaceByte(byte) {
                    bytes.formIndex(after: &index)
                } else if byte == 0x2F, let commentEnd = cssCommentEndUTF8(in: bytes, startingAt: index) {
                    guard commentEnd < end else { return nil }
                    index = bytes.index(after: commentEnd)
                } else if byte == 0x40 {
                    guard let open = ruleBoundary(in: slice, from: index), bytes[open] == 0x7B,
                        let closeBrace = matching(in: slice, from: open, open: 0x7B, close: 0x7D)
                    else { return nil }
                    index = bytes.index(after: closeBrace)
                } else {
                    return slice[index...]
                }
            }
            return nil
        }
    }

    static func firstTopLevelColon(in text: String) -> String.Index? {
        firstTopLevelColon(in: text[...])
    }

    static func firstTopLevelColon(in text: Substring) -> String.Index? {
        firstTopLevel(0x3A, in: text)
    }

    static func firstTopLevel(_ delimiter: UInt8, in text: Substring) -> String.Index? {
        let bytes = text.utf8
        let end = bytes.endIndex
        var state = State()
        var index = bytes.startIndex
        while index < end {
            let (top, byte) = state.consume(bytes, at: index)
            if let close = state.commentEnd {
                if close == end { return nil }
                index = bytes.index(after: close)
                state.commentEnd = nil
                continue
            }
            if top, byte == delimiter { return index }
            bytes.formIndex(after: &index)
        }
        return nil
    }

    static func matching(
        in text: String,
        from open: String.Index,
        open opening: Character,
        close closing: Character
    ) -> String.Index? {
        if let openByte = opening.asciiValue, let closeByte = closing.asciiValue {
            return matching(in: text[...], from: open, open: openByte, close: closeByte)
        }
        guard open < text.endIndex, text[open] == opening else { return nil }
        var state = State()
        var index = open
        while index < text.endIndex {
            _ = state.consume(text, at: index)
            if state.blocks.isEmpty { return text[index] == closing ? index : nil }
            index = text.index(after: index)
        }
        return nil
    }

    static func matching(
        in text: Substring,
        from open: String.Index,
        open opening: UInt8,
        close closing: UInt8
    ) -> String.Index? {
        let bytes = text.utf8
        let end = bytes.endIndex
        guard open < end, bytes[open] == opening else { return nil }
        var state = State()
        var index = open
        while index < end {
            _ = state.consume(bytes, at: index)
            if let close = state.commentEnd {
                if close == end { return nil }
                index = bytes.index(after: close)
                state.commentEnd = nil
                continue
            }
            if state.blocks.isEmpty { return bytes[index] == closing ? index : nil }
            bytes.formIndex(after: &index)
        }
        return nil
    }

    /// CSS Syntax, consume a declaration. Only custom properties may combine
    /// a top-level curly block with other component values.
    static func declarationValue(_ text: String, custom: Bool) -> (text: String, important: Bool)? {
        declarationValue(text[...], custom: custom)
    }

    static func declarationValue(_ text: Substring, custom: Bool) -> (text: String, important: Bool)? {
        let bytes = text.utf8
        let start = bytes.startIndex
        let end = bytes.endIndex
        var state = State()
        let startsWithBlock = !custom && bytes.first == 0x7B
        var index = start
        while index < end {
            let (top, byte) = state.consume(bytes, at: index)
            if let close = state.commentEnd {
                if close == end { break }
                index = bytes.index(after: close)
                state.commentEnd = nil
                continue
            }
            guard !state.unmatchedClosing else { return nil }
            if top {
                if byte == 0x21 {
                    let suffix = text[bytes.index(after: index)...].trimmingASCIIWhitespaceSlice()
                    let isImportant: Bool
                    if suffix.utf8.contains(0x5C) {
                        isImportant = cssUnescapeIdentifier(suffix)?.asciiLowercased == "important"
                    } else {
                        isImportant = isASCIIEqualIgnoringCase(suffix.utf8, "important")
                    }
                    guard isImportant else { return nil }
                    let value = text[..<index].trimmingASCIIWhitespaceSlice()
                    return custom || !value.isEmpty ? (String(value), true) : nil
                }
                if !custom && index != start
                    && (byte == 0x7B || (startsWithBlock && !isCSSWhitespaceByte(byte)))
                {
                    return nil
                }
                if byte == 0x3B || byte == 0x29 || byte == 0x5D || byte == 0x7D { return nil }
            }
            bytes.formIndex(after: &index)
        }
        guard custom || !text.isEmpty else { return nil }
        // At EOF, strings and simple blocks are closed implicitly. A final
        // escape consumes U+FFFD, except inside a string where it is ignored.
        guard state.escaped || state.quote != nil || !state.blocks.isEmpty else {
            return (String(text), false)
        }
        var completed = String(text)
        if state.escaped {
            completed.removeLast()
            if state.quote == nil { completed.append("\u{FFFD}") }
        }
        if let quote = state.quote { completed.unicodeScalars.append(Unicode.Scalar(quote)) }
        for close in state.blocks.reversed() {
            completed.unicodeScalars.append(Unicode.Scalar(close))
        }
        return (completed, false)
    }

    static func splitWhitespace(_ value: String) -> [String] {
        let slice = value[...]
        let bytes = slice.utf8
        let end = bytes.endIndex
        var output: [String] = []
        var tokenStart: String.Index?
        var state = State()
        var endedComponent = false
        var index = bytes.startIndex
        while index < end {
            let wasTopLevel = state.quote == nil && state.blocks.isEmpty && !state.escaped
            let (top, byte) = state.consume(bytes, at: index)
            let isTopAfter = state.quote == nil && state.blocks.isEmpty && !state.escaped
            if top, state.commentEnd == nil {
                let isSpace = byte != 0 && isCSSWhitespaceByte(byte)
                // A percentage or function can abut the next component without whitespace.
                if endedComponent, !isSpace {
                    if let start = tokenStart {
                        output.append(String(slice[start..<index]))
                        tokenStart = nil
                    }
                    endedComponent = false
                }
                if isSpace {
                    if let start = tokenStart {
                        output.append(String(slice[start..<index]))
                        tokenStart = nil
                    }
                    endedComponent = false
                    bytes.formIndex(after: &index)
                    continue
                }
            }
            if tokenStart == nil { tokenStart = index }
            endedComponent = isTopAfter && (byte == 0x29 || (wasTopLevel && byte == 0x25))
            bytes.formIndex(after: &index)
        }
        if let start = tokenStart {
            output.append(String(slice[start..<end]))
        }
        return output
    }

    struct State {
        var blocks: [UInt8] = []
        var quote: UInt8?
        var escaped = false
        var unmatchedClosing = false
        var commentEnd: String.Index?

        /// Report the level before consuming the byte. Only unescaped
        /// ASCII outside comments and strings can delimit CSS components.
        @inline(__always)
        mutating func consume(_ bytes: Substring.UTF8View, at index: String.Index) -> (top: Bool, byte: UInt8)
        {
            if let close = commentEnd {
                if index <= close { return (false, 0) }
                commentEnd = nil
            }
            if escaped {
                escaped = false
                return (false, 0)
            }
            let wasTopLevel = quote == nil && blocks.isEmpty
            let byte = bytes[index]
            guard byte < 0x80 else { return (wasTopLevel, 0) }
            if byte == 0x5C {
                escaped = true
                return (wasTopLevel, byte)
            }
            if let quote {
                if byte == quote { self.quote = nil }
                return (false, 0)
            }
            switch byte {
            case 0x2F:
                if let end = cssCommentEndUTF8(in: bytes, startingAt: index) {
                    commentEnd = end
                    return (false, 0)
                }
            case 0x22, 0x27: quote = byte
            case 0x28: blocks.append(0x29)
            case 0x5B: blocks.append(0x5D)
            case 0x7B: blocks.append(0x7D)
            case 0x29, 0x5D, 0x7D:
                if byte == blocks.last { blocks.removeLast() } else { unmatchedClosing = true }
            default: break
            }
            return (wasTopLevel, byte)
        }

        /// String-indexed entry point for callers iterating Character boundaries.
        mutating func consume(_ text: String, at index: String.Index) -> (top: Bool, ascii: Unicode.Scalar?) {
            let (top, byte) = consume(text[...].utf8, at: index)
            return (top, byte != 0 ? Unicode.Scalar(byte) : nil)
        }
    }
}

/// Decodes CSS escapes in an identifier. Callers validate the resulting name
/// for the grammar that owns it.
func cssUnescapeIdentifier(_ source: String) -> String? {
    guard source.utf8.contains(0x5C) else { return source }
    return cssUnescapeIdentifierSlow(source[...])
}

func cssUnescapeIdentifier(_ source: Substring) -> String? {
    guard source.utf8.contains(0x5C) else { return String(source) }
    return cssUnescapeIdentifierSlow(source)
}

private func cssUnescapeIdentifierSlow(_ source: Substring) -> String? {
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
