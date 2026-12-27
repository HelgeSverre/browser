import Foundation

/// A URL token or quoted `url()` function, with the range of the entire
/// function. Resource discovery deliberately omits same-document fragments.
package struct CSSResourceURL {
    package let range: Range<String.Index>
    package let value: String
    /// Whether the URL names the sheet of an `@import`.
    package let isImport: Bool
    /// Whether the URL came from a bare quoted string candidate inside `image-set()`.
    package let isQuotedBareString: Bool

    init(
        range: Range<String.Index>,
        value: String,
        isImport: Bool,
        isQuotedBareString: Bool = false
    ) {
        self.range = range
        self.value = value
        self.isImport = isImport
        self.isQuotedBareString = isQuotedBareString
    }
}

/// Finds URL values in CSS component input. The scan has its own token state so
/// `url()` text in strings and comments cannot become a network request.
package func cssResourceURLs(in css: String) -> [CSSResourceURL] {
    var result: [CSSResourceURL] = []
    var index = css.startIndex

    while index < css.endIndex {
        if css[index] == "/", let end = css.cssCommentEnd(startingAt: index) {
            index = end < css.endIndex ? css.index(after: end) : end
        } else if css[index] == "\"" || css[index] == "'" {
            index = quotedString(in: css, from: index)?.end ?? css.endIndex
        } else if let url = parseURLFunction(css, from: index) {
            if !url.value.isEmpty, !url.value.hasPrefix("#") {
                let keyword = css[..<index].reversed().drop(while: isCSSWhitespace).prefix(7)
                let isImport = String(keyword.reversed()).asciiLowercased == "@import"
                result.append(CSSResourceURL(range: index..<url.end, value: url.value, isImport: isImport))
            }
            index = url.end
        } else {
            index = css.index(after: index)
        }
    }
    return result
}

/// Finds both standard `url()` references and bare quoted-string URL candidates
/// inside `image-set()` / `-webkit-image-set()` functions.
package func cssImageResourceURLs(in css: String) -> [CSSResourceURL] {
    var result: [CSSResourceURL] = []
    var index = css.startIndex

    while index < css.endIndex {
        if css[index] == "/", let end = css.cssCommentEnd(startingAt: index) {
            index = end < css.endIndex ? css.index(after: end) : end
        } else if css[index] == "\"" || css[index] == "'" {
            index = quotedString(in: css, from: index)?.end ?? css.endIndex
        } else if let open = imageSetOpenParen(in: css, at: index),
            let close = matchingParen(in: css, from: open)
        {
            collectImageSetURLs(in: css, from: css.index(after: open), to: close, into: &result)
            index = css.index(after: close)
        } else if let url = parseURLFunction(css, from: index) {
            if !url.value.isEmpty, !url.value.hasPrefix("#") {
                let keyword = css[..<index].reversed().drop(while: isCSSWhitespace).prefix(7)
                let isImport = String(keyword.reversed()).asciiLowercased == "@import"
                result.append(CSSResourceURL(range: index..<url.end, value: url.value, isImport: isImport))
            }
            index = url.end
        } else {
            index = css.index(after: index)
        }
    }
    return result
}

private func imageSetOpenParen(in css: String, at index: String.Index) -> String.Index? {
    let utf8 = css.utf8
    let first = utf8[index]
    let prefix: StaticString
    if first == 0x2D /* - */ {
        prefix = "-webkit-image-set("
    } else if first == 0x69 /* i */ || first == 0x49 /* I */ {
        prefix = "image-set("
    } else {
        return nil
    }
    guard index == css.startIndex || !isCSSIdentifier(css[css.index(before: index)]) else { return nil }
    return prefix.withUTF8Buffer { expected in
        var cursor = index
        var last = index
        for target in expected {
            guard cursor < utf8.endIndex else { return nil }
            let byte = utf8[cursor]
            let lower = byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte
            guard lower == target else { return nil }
            last = cursor
            cursor = utf8.index(after: cursor)
        }
        return last
    }
}

private func collectImageSetURLs(
    in css: String,
    from start: String.Index,
    to end: String.Index,
    into result: inout [CSSResourceURL]
) {
    var cursor = start
    while cursor < end {
        skipCSSWhitespace(css, &cursor)
        guard cursor < end else { break }
        if css[cursor] == "\"" || css[cursor] == "'" {
            if let string = quotedString(in: css, from: cursor) {
                if !string.value.isEmpty, !string.value.hasPrefix("#") {
                    result.append(
                        CSSResourceURL(
                            range: cursor..<string.end,
                            value: string.value,
                            isImport: false,
                            isQuotedBareString: true
                        )
                    )
                }
                cursor = string.end
            } else {
                break
            }
        } else if let url = parseURLFunction(css, from: cursor) {
            if !url.value.isEmpty, !url.value.hasPrefix("#") {
                result.append(
                    CSSResourceURL(
                        range: cursor..<url.end,
                        value: url.value,
                        isImport: false,
                        isQuotedBareString: false
                    )
                )
            }
            cursor = url.end
        }
        // Advance to the next top-level comma separating candidates (skipping `type("...")` and nested parens).
        var depth = 0
        while cursor < end {
            let ch = css[cursor]
            if ch == "\"" || ch == "'" {
                cursor = quotedString(in: css, from: cursor)?.end ?? end
                continue
            }
            if ch == "/", let commentEnd = css.cssCommentEnd(startingAt: cursor) {
                cursor = commentEnd < end ? css.index(after: commentEnd) : end
                continue
            }
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth = max(0, depth - 1)
            } else if ch == ",", depth == 0 {
                cursor = css.index(after: cursor)
                break
            }
            cursor = css.index(after: cursor)
        }
    }
}

/// CSSOM serializes a specified URL as a quoted URL function. This parser
/// accepts EOF after an unquoted URL token, as required by CSS Syntax.
func cssSerializedURL(_ source: String) -> String? {
    let input = CSSInput.preprocess(source).trimmingCharacters(in: .cssWhitespace)
    guard let url = parseURLFunction(input, from: input.startIndex), url.end == input.endIndex else {
        return nil
    }
    return "url(\(serializedCSSString(url.value)))"
}

private func beginsURLFunction(_ css: String, at index: String.Index) -> Bool {
    guard index < css.endIndex,
        css[index] == "u" || css[index] == "U",
        index == css.startIndex || !isCSSIdentifier(css[css.index(before: index)])
    else { return false }
    let name = "url"
    var cursor = index
    for character in name {
        guard cursor < css.endIndex, css[cursor].lowercased() == String(character) else { return false }
        cursor = css.index(after: cursor)
    }
    return cursor < css.endIndex && css[cursor] == "("
}

func parseURLFunction(_ css: String, from start: String.Index) -> (value: String, end: String.Index)? {
    guard beginsURLFunction(css, at: start) else { return nil }
    var index = css.index(start, offsetBy: 4)
    skipCSSWhitespace(css, &index)

    if index < css.endIndex, css[index] == "\"" || css[index] == "'" {
        guard let string = quotedString(in: css, from: index) else { return nil }
        index = string.end
        skipCSSWhitespace(css, &index)
        guard index == css.endIndex || css[index] == ")" else { return nil }
        return (string.value, index == css.endIndex ? index : css.index(after: index))
    }

    var value = ""
    while index < css.endIndex {
        let character = css[index]
        if character == ")" { break }
        if isCSSWhitespace(character) {
            skipCSSWhitespace(css, &index)
            guard index == css.endIndex || css[index] == ")" else { return nil }
            break
        }
        guard character != "\"", character != "'", character != "(", !isURLControl(character) else {
            return nil
        }
        if character == "\\" {
            if css.index(after: index) == css.endIndex { return (value + "\u{FFFD}", css.endIndex) }
            guard let escape = cssEscape(in: css, at: index) else { return nil }
            value.append(escape.character)
            index = escape.end
        } else {
            value.append(character)
            index = css.index(after: index)
        }
    }
    return (value, index == css.endIndex ? index : css.index(after: index))
}

private func skipCSSWhitespace(_ source: String, _ index: inout String.Index) {
    while index < source.endIndex, isCSSWhitespace(source[index]) { index = source.index(after: index) }
}

func quotedString(in source: String, from opening: String.Index) -> (
    value: String, end: String.Index
)? {
    let quote = source[opening]
    var value = ""
    var index = source.index(after: opening)
    while index < source.endIndex {
        let character = source[index]
        if character == quote { return (value, source.index(after: index)) }
        if isCSSNewline(character) { return nil }
        if character == "\\" {
            let next = source.index(after: index)
            guard next < source.endIndex else { return nil }
            if isCSSNewline(source[next]) {
                index = source.index(after: next)
            } else if let escape = cssEscape(in: source, at: index) {
                value.append(escape.character)
                index = escape.end
            } else {
                return nil
            }
        } else {
            value.append(character)
            index = source.index(after: index)
        }
    }
    return nil
}

/// The values of the string tokens in a component value, in source order.
/// Either quote character delimits a string, and strings may touch.
package func cssStrings(in value: String) -> [String] {
    var strings: [String] = []
    var index = value.startIndex
    while index < value.endIndex {
        if value[index] == "/", let end = value.cssCommentEnd(startingAt: index) {
            index = end < value.endIndex ? value.index(after: end) : end
        } else if value[index] == "\"" || value[index] == "'" {
            guard let string = quotedString(in: value, from: index) else { break }
            strings.append(string.value)
            index = string.end
        } else {
            index = value.index(after: index)
        }
    }
    return strings
}

/// CSSOM §2.1, serialize a string.
package func serializedCSSString(_ value: String) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0: result.append("\u{FFFD}")
        case 1...31, 127: result += "\\\(String(scalar.value, radix: 16)) "
        case 34, 92:
            result.append("\\")
            result.unicodeScalars.append(scalar)
        default: result.unicodeScalars.append(scalar)
        }
    }
    result.append("\"")
    return result
}

private func isURLControl(_ character: Character) -> Bool {
    guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else {
        return false
    }
    return scalar.value <= 0x08 || scalar.value == 0x0B || (0x0E...0x1F).contains(scalar.value)
        || scalar.value == 0x7F
}

private func isCSSIdentifier(_ character: Character) -> Bool {
    character.isLetter || character.isNumber || character == "-" || character == "_" || !character.isASCII
}
