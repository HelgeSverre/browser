import Foundation

/// A URL token or quoted url() function, with the range of the entire function.
package struct CSSResourceURL {
    package let range: Range<String.Index>
    package let value: String
}

package func cssResourceURLs(in css: String) -> [CSSResourceURL] {
    guard css.range(of: "url(", options: .caseInsensitive) != nil else { return [] }
    var result: [CSSResourceURL] = []
    var index = css.startIndex
    while index < css.endIndex {
        if css[index...].hasPrefix("/*") {
            index = css[index...].range(of: "*/")?.upperBound ?? css.endIndex
            continue
        }
        if css[index] == "\"" || css[index] == "'" {
            index = skipQuotedCSS(css, from: index)
            continue
        }
        guard beginsURLFunction(css, at: index) else {
            index = css.index(after: index)
            continue
        }
        guard let parsed = parseURLFunction(css, from: index) else {
            index = css.index(index, offsetBy: 4)
            continue
        }
        if !parsed.value.isEmpty, !parsed.value.hasPrefix("#") {
            result.append(CSSResourceURL(range: index..<parsed.end, value: parsed.value))
        }
        index = parsed.end
    }
    return result
}

private func beginsURLFunction(_ css: String, at index: String.Index) -> Bool {
    guard css[index] == "u" || css[index] == "U",
        index == css.startIndex || !isCSSIdentifier(css[css.index(before: index)])
    else { return false }
    let expected: [Character] = ["u", "r", "l", "("]
    var cursor = index
    for character in expected {
        guard cursor < css.endIndex, css[cursor].lowercased() == String(character) else { return false }
        cursor = css.index(after: cursor)
    }
    return true
}

private func parseURLFunction(_ css: String, from start: String.Index) -> (value: String, end: String.Index)? {
    var index = css.index(start, offsetBy: 4)
    while index < css.endIndex, css[index].isWhitespace { index = css.index(after: index) }
    let valueStart = index
    let value: String
    if index < css.endIndex, css[index] == "\"" || css[index] == "'" {
        let quote = css[index]
        index = skipQuotedCSS(css, from: index)
        guard index > valueStart, css[css.index(before: index)] == quote else { return nil }
        value = String(css[css.index(after: valueStart)..<css.index(before: index)])
        while index < css.endIndex, css[index].isWhitespace { index = css.index(after: index) }
    } else {
        while index < css.endIndex, css[index] != ")" {
            guard css[index] != "(", css[index] != "'", css[index] != "\"" else { return nil }
            index = css.index(after: index)
        }
        value = String(css[valueStart..<index]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard index < css.endIndex, css[index] == ")" else { return nil }
    return (value, css.index(after: index))
}

private func skipQuotedCSS(_ css: String, from opening: String.Index) -> String.Index {
    let quote = css[opening]
    var index = css.index(after: opening)
    while index < css.endIndex {
        if css[index] == "\\" {
            index = css.index(index, offsetBy: 2, limitedBy: css.endIndex) ?? css.endIndex
        } else if css[index] == quote {
            return css.index(after: index)
        } else {
            index = css.index(after: index)
        }
    }
    return css.endIndex
}

private func isCSSIdentifier(_ character: Character) -> Bool {
    character.isLetter || character.isNumber || character == "-" || character == "_"
}
