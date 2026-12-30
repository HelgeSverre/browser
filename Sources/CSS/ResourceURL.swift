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
    scanResourceURLs(in: css, includeImageSet: false)
}

/// Finds both standard `url()` references and bare quoted-string URL candidates
/// inside `image-set()` / `-webkit-image-set()` functions.
package func cssImageResourceURLs(in css: String) -> [CSSResourceURL] {
    scanResourceURLs(in: css, includeImageSet: true)
}

private func scanResourceURLs(in css: String, includeImageSet: Bool) -> [CSSResourceURL] {
    let slice = css[...].utf8
    let hasURL = containsASCIICaseInsensitive(slice, "url(")
    let hasImageSet = includeImageSet && containsASCIICaseInsensitive(slice, "image-set(")
    guard hasURL || hasImageSet else { return [] }

    if let result = css.utf8.withContiguousStorageIfAvailable({ bytes in
        scanResourceURLsUTF8(in: css, bytes: bytes, hasURL: hasURL, hasImageSet: hasImageSet)
    }) {
        return result
    }
    return scanResourceURLsFallback(in: css, hasURL: hasURL, hasImageSet: hasImageSet)
}

private func scanResourceURLsUTF8(
    in css: String,
    bytes: UnsafeBufferPointer<UInt8>,
    hasURL: Bool,
    hasImageSet: Bool
) -> [CSSResourceURL] {
    var result: [CSSResourceURL] = []
    let utf8 = css.utf8
    let count = bytes.count
    var i = 0

    while i < count {
        let byte = bytes[i]
        switch byte {
        case 0x2F /* / */:
            if i &+ 1 < count, bytes[i &+ 1] == 0x2A /* * */ {
                var cursor = i &+ 2
                var closed = false
                while cursor < count {
                    if bytes[cursor] == 0x2A /* * */, cursor &+ 1 < count, bytes[cursor &+ 1] == 0x2F /* / */
                    {
                        i = cursor &+ 2
                        closed = true
                        break
                    }
                    cursor &+= 1
                }
                if !closed { return result }
                continue
            }
            i &+= 1
        case 0x22 /* " */, 0x27 /* ' */:
            i = skipQuotedString(in: bytes, from: i)
        case 0x69 /* i */, 0x49 /* I */:
            if hasImageSet,
                matchesASCIILowercase(bytes, at: i, "image-set("),
                !isCSSIdentifierBefore(css, bytes: bytes, offset: i)
            {
                let open = utf8.index(utf8.startIndex, offsetBy: i &+ 9)
                if let close = matchingParen(in: css, from: open) {
                    let afterOpen = utf8.index(after: open)
                    collectImageSetURLs(in: css, from: afterOpen, to: close, into: &result)
                    i = utf8.distance(from: utf8.startIndex, to: utf8.index(after: close))
                    continue
                }
            }
            i &+= 1
        case 0x2D /* - */:
            if hasImageSet,
                matchesASCIILowercase(bytes, at: i, "-webkit-image-set("),
                !isCSSIdentifierBefore(css, bytes: bytes, offset: i)
            {
                let open = utf8.index(utf8.startIndex, offsetBy: i &+ 17)
                if let close = matchingParen(in: css, from: open) {
                    let afterOpen = utf8.index(after: open)
                    collectImageSetURLs(in: css, from: afterOpen, to: close, into: &result)
                    i = utf8.distance(from: utf8.startIndex, to: utf8.index(after: close))
                    continue
                }
            }
            i &+= 1
        case 0x75 /* u */, 0x55 /* U */:
            if hasURL,
                i &+ 3 < count,
                (bytes[i &+ 1] | 0x20) == 0x72 /* r */,
                (bytes[i &+ 2] | 0x20) == 0x6C /* l */,
                bytes[i &+ 3] == 0x28 /* ( */,
                !isCSSIdentifierBefore(css, bytes: bytes, offset: i)
            {
                let index = utf8.index(utf8.startIndex, offsetBy: i)
                if let url = parseURLFunction(css, from: index) {
                    if !url.value.isEmpty, !url.value.hasPrefix("#") {
                        result.append(
                            CSSResourceURL(
                                range: index..<url.end,
                                value: url.value,
                                isImport: isPrecededByImportKeyword(in: bytes, before: i)
                            )
                        )
                    }
                    i = utf8.distance(from: utf8.startIndex, to: url.end)
                    continue
                }
            }
            i &+= 1
        default:
            i &+= 1
        }
    }
    return result
}

private func scanResourceURLsFallback(
    in css: String,
    hasURL: Bool,
    hasImageSet: Bool
) -> [CSSResourceURL] {
    var result: [CSSResourceURL] = []
    let utf8 = css.utf8
    let slice = css[...].utf8
    var index = utf8.startIndex
    let end = utf8.endIndex

    while index < end {
        let byte = utf8[index]
        switch byte {
        case 0x2F /* / */:
            if let commentEnd = cssCommentEndUTF8(in: slice, startingAt: index) {
                index = commentEnd < end ? utf8.index(after: commentEnd) : commentEnd
                continue
            }
            utf8.formIndex(after: &index)
        case 0x22 /* " */, 0x27 /* ' */:
            index = quotedString(in: css, from: index)?.end ?? end
        case 0x69 /* i */, 0x49 /* I */, 0x2D /* - */:
            if hasImageSet,
                let open = imageSetOpenParen(in: css, at: index),
                let close = matchingParen(in: css, from: open)
            {
                collectImageSetURLs(in: css, from: utf8.index(after: open), to: close, into: &result)
                index = utf8.index(after: close)
                continue
            }
            utf8.formIndex(after: &index)
        case 0x75 /* u */, 0x55 /* U */:
            if hasURL, let url = parseURLFunction(css, from: index) {
                if !url.value.isEmpty, !url.value.hasPrefix("#") {
                    result.append(
                        CSSResourceURL(
                            range: index..<url.end,
                            value: url.value,
                            isImport: isPrecededByImportKeyword(in: utf8, before: index)
                        )
                    )
                }
                index = url.end
                continue
            }
            utf8.formIndex(after: &index)
        default:
            utf8.formIndex(after: &index)
        }
    }
    return result
}

@inline(__always)
private func matchesASCIILowercase(
    _ bytes: UnsafeBufferPointer<UInt8>,
    at offset: Int,
    _ lowercaseASCII: StaticString
) -> Bool {
    let length = lowercaseASCII.utf8CodeUnitCount
    guard offset &+ length <= bytes.count else { return false }
    return lowercaseASCII.withUTF8Buffer { expected in
        var j = 0
        while j < length {
            let b = bytes[offset &+ j]
            let folded = (b >= 0x41 && b <= 0x5A) ? b &+ 32 : b
            if folded != expected[j] { return false }
            j &+= 1
        }
        return true
    }
}

@inline(__always)
private func isPrecededByImportKeyword(in bytes: UnsafeBufferPointer<UInt8>, before index: Int) -> Bool {
    var cursor = index
    while cursor > 0, isCSSWhitespaceByte(bytes[cursor &- 1]) {
        cursor &-= 1
    }
    guard cursor >= 7 else { return false }
    let start = cursor &- 7
    return bytes[start] == 0x40 /* @ */
        && (bytes[start &+ 1] | 0x20) == 0x69 /* i */
        && (bytes[start &+ 2] | 0x20) == 0x6D /* m */
        && (bytes[start &+ 3] | 0x20) == 0x70 /* p */
        && (bytes[start &+ 4] | 0x20) == 0x6F /* o */
        && (bytes[start &+ 5] | 0x20) == 0x72 /* r */
        && (bytes[start &+ 6] | 0x20) == 0x74 /* t */
}

@inline(__always)
private func isPrecededByImportKeyword(in utf8: String.UTF8View, before index: String.Index) -> Bool {
    var cursor = index
    while cursor > utf8.startIndex {
        let prev = utf8.index(before: cursor)
        guard isCSSWhitespaceByte(utf8[prev]) else { break }
        cursor = prev
    }
    guard let start = utf8.index(cursor, offsetBy: -7, limitedBy: utf8.startIndex) else { return false }
    let i1 = utf8.index(after: start)
    let i2 = utf8.index(after: i1)
    let i3 = utf8.index(after: i2)
    let i4 = utf8.index(after: i3)
    let i5 = utf8.index(after: i4)
    let i6 = utf8.index(after: i5)
    return utf8[start] == 0x40 /* @ */
        && (utf8[i1] | 0x20) == 0x69 /* i */
        && (utf8[i2] | 0x20) == 0x6D /* m */
        && (utf8[i3] | 0x20) == 0x70 /* p */
        && (utf8[i4] | 0x20) == 0x6F /* o */
        && (utf8[i5] | 0x20) == 0x72 /* r */
        && (utf8[i6] | 0x20) == 0x74 /* t */
}

@inline(__always)
private func isASCIIHexDigit(_ byte: UInt8) -> Bool {
    (byte >= 0x30 && byte <= 0x39)
        || (byte >= 0x41 && byte <= 0x46)
        || (byte >= 0x61 && byte <= 0x66)
}

@inline(__always)
private func skipQuotedString(in bytes: UnsafeBufferPointer<UInt8>, from opening: Int) -> Int {
    let quote = bytes[opening]
    var i = opening &+ 1
    let count = bytes.count
    while i < count {
        let b = bytes[i]
        if b == quote { return i &+ 1 }
        if isCSSNewlineByte(b) { return count }
        if b == 0x5C /* \ */ {
            let next = i &+ 1
            guard next < count else { return count }
            let nb = bytes[next]
            if nb == 0x0D /* \r */ {
                i = (next &+ 1 < count && bytes[next &+ 1] == 0x0A) ? next &+ 2 : next &+ 1
            } else if nb == 0x0A /* \n */ || nb == 0x0C /* \f */ {
                i = next &+ 1
            } else if isASCIIHexDigit(nb) {
                var end = next &+ 1
                var digits = 1
                while digits < 6, end < count, isASCIIHexDigit(bytes[end]) {
                    end &+= 1
                    digits &+= 1
                }
                if end < count {
                    let term = bytes[end]
                    if term == 0x0D {
                        end = (end &+ 1 < count && bytes[end &+ 1] == 0x0A) ? end &+ 2 : end &+ 1
                    } else if isCSSWhitespaceByte(term) {
                        end &+= 1
                    }
                }
                i = end
            } else {
                i = next &+ 1
            }
        } else {
            i &+= 1
        }
    }
    return count
}

@inline(__always)
private func isCSSIdentifierBefore(
    _ css: String,
    bytes: UnsafeBufferPointer<UInt8>,
    offset: Int
) -> Bool {
    guard offset > 0 else { return false }
    let byte = bytes[offset &- 1]
    if byte < 0x80 {
        return (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x2D
            || byte == 0x5F
    }
    let index = css.utf8.index(css.utf8.startIndex, offsetBy: offset)
    return isCSSIdentifier(css[css.index(before: index)])
}

@inline(__always)
private func isCSSIdentifierBefore(_ css: String, at index: String.Index) -> Bool {
    let utf8 = css.utf8
    guard index > utf8.startIndex else { return false }
    let byte = utf8[utf8.index(before: index)]
    if byte < 0x80 {
        return (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x2D
            || byte == 0x5F
    }
    return isCSSIdentifier(css[css.index(before: index)])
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
    guard !isCSSIdentifierBefore(css, at: index) else { return nil }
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

@inline(__always)
private func beginsURLFunction(_ css: String, at index: String.Index) -> Bool {
    let utf8 = css.utf8
    guard index < utf8.endIndex else { return false }
    let first = utf8[index]
    guard first == 0x75 /* u */ || first == 0x55 /* U */,
        !isCSSIdentifierBefore(css, at: index)
    else { return false }
    let i1 = utf8.index(after: index)
    guard i1 < utf8.endIndex, (utf8[i1] | 0x20) == 0x72 /* r */ else { return false }
    let i2 = utf8.index(after: i1)
    guard i2 < utf8.endIndex, (utf8[i2] | 0x20) == 0x6C /* l */ else { return false }
    let i3 = utf8.index(after: i2)
    return i3 < utf8.endIndex && utf8[i3] == 0x28 /* ( */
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
