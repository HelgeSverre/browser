import Foundation

/// A URL token or quoted `url()` function, with the range of the entire
/// function. Resource discovery deliberately omits same-document fragments.
package struct CSSResourceURL {
    package let range: Range<String.Index>
    package let value: String
}

/// Finds URL values in CSS component input. The scan has its own token state so
/// `url()` text in strings and comments cannot become a network request.
package func cssResourceURLs(in css: String) -> [CSSResourceURL] {
    var result: [CSSResourceURL] = []
    var index = css.startIndex

    while index < css.endIndex {
        if css[index...].hasPrefix("/*") {
            index = css[index...].range(of: "*/")?.upperBound ?? css.endIndex
        } else if css[index] == "\"" || css[index] == "'" {
            index = skipQuotedCSS(css, from: index) ?? css.endIndex
        } else if beginsURLFunction(css, at: index), let url = parseURLFunction(css, from: index) {
            if !url.value.isEmpty, !url.value.hasPrefix("#") {
                result.append(CSSResourceURL(range: index..<url.end, value: url.value))
            }
            index = url.end
        } else {
            index = css.index(after: index)
        }
    }
    return result
}

/// CSSOM serializes a specified URL as a quoted URL function. This parser
/// accepts EOF after an unquoted URL token, as required by CSS Syntax.
package func cssSerializedURL(_ source: String) -> String? {
    let input = source.trimmingCharacters(in: .cssWhitespace)
    guard let url = parseURLFunction(input, from: input.startIndex), url.end == input.endIndex else {
        return nil
    }
    return "url(\"\(serializeURLString(url.value))\")"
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

private func parseURLFunction(_ css: String, from start: String.Index) -> (value: String, end: String.Index)?
{
    guard beginsURLFunction(css, at: start) else { return nil }
    var index = css.index(start, offsetBy: 4)
    skipCSSWhitespace(css, &index)

    if index == css.endIndex { return ("", index) }
    if css[index] == "\"" || css[index] == "'" {
        let quote = css[index]
        guard let end = skipQuotedCSS(css, from: index), css[css.index(before: end)] == quote else {
            return nil
        }
        let value = String(css[css.index(after: index)..<css.index(before: end)])
        index = end
        skipCSSWhitespace(css, &index)
        guard index < css.endIndex, css[index] == ")" else { return nil }
        return (decodeCSSEscapes(value), css.index(after: index))
    }

    let valueStart = index
    var valueEnd = index
    while index < css.endIndex {
        let character = css[index]
        if character == ")" { break }
        if isCSSWhitespace(character) {
            valueEnd = index
            skipCSSWhitespace(css, &index)
            guard index == css.endIndex || css[index] == ")" else { return nil }
            break
        }
        guard character != "\"", character != "'", character != "(", !isURLControl(character) else {
            return nil
        }
        if character == "\\" {
            guard let end = endOfCSSEscape(css, startingAt: index) else { return nil }
            index = end
        } else {
            index = css.index(after: index)
        }
        valueEnd = index
    }

    let value = String(css[valueStart..<valueEnd])
    if index < css.endIndex, css[index] == ")" {
        return (decodeCSSEscapes(value), css.index(after: index))
    }
    // EOF closes an unquoted URL token. The empty `url(` form is valid too.
    return (decodeCSSEscapes(value), index)
}

private func skipCSSWhitespace(_ source: String, _ index: inout String.Index) {
    while index < source.endIndex, isCSSWhitespace(source[index]) {
        index = source.index(after: index)
    }
}

private func skipQuotedCSS(_ source: String, from opening: String.Index) -> String.Index? {
    let quote = source[opening]
    var index = source.index(after: opening)
    while index < source.endIndex {
        if source[index] == "\\" {
            let next = source.index(after: index)
            guard next < source.endIndex, !isCSSNewline(source[next]) else { return nil }
            index = source.index(after: next)
        } else if source[index] == quote {
            return source.index(after: index)
        } else if isCSSNewline(source[index]) {
            return nil
        } else {
            index = source.index(after: index)
        }
    }
    return nil
}

private func decodeCSSEscapes(_ value: String) -> String {
    cssUnescapeIdentifier(value) ?? value
}

/// Advances over a valid CSS escape, including the optional whitespace that
/// terminates a hexadecimal escape.
private func endOfCSSEscape(_ source: String, startingAt slash: String.Index) -> String.Index? {
    var index = source.index(after: slash)
    guard index < source.endIndex, !isCSSNewline(source[index]) else { return nil }
    guard source[index].isHexDigit else { return source.index(after: index) }

    var digits = 0
    while index < source.endIndex, source[index].isHexDigit, digits < 6 {
        index = source.index(after: index)
        digits += 1
    }
    if index < source.endIndex, isCSSWhitespace(source[index]) {
        index = source.index(after: index)
    }
    return index
}

private func serializeURLString(_ value: String) -> String {
    value.reduce(into: "") { result, character in
        switch character {
        case "\\", "\"":
            result.append("\\")
            result.append(character)
        case "\n": result.append("\\A ")
        case "\r": result.append("\\D ")
        case "\u{000C}": result.append("\\C ")
        default: result.append(character)
        }
    }
}

private func isURLControl(_ character: Character) -> Bool {
    guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else {
        return false
    }
    return scalar.value <= 0x08 || scalar.value == 0x0B || (0x0E...0x1F).contains(scalar.value)
        || scalar.value == 0x7F
}

private func isCSSWhitespace(_ character: Character) -> Bool {
    character == " " || character == "\t" || character == "\n" || character == "\r" || character == "\u{000C}"
}

private func isCSSNewline(_ character: Character) -> Bool {
    character == "\n" || character == "\r" || character == "\u{000C}"
}

private func isCSSIdentifier(_ character: Character) -> Bool {
    character.isLetter || character.isNumber || character == "-" || character == "_" || !character.isASCII
}
