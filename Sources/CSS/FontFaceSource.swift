import Foundation

/// CSS Fonts 4 §4.3. One entry of the `src` descriptor.
package enum FontFaceSource: Hashable, Sendable {
    /// The full name or PostScript name of an installed face.
    case local(String)
    case url(String)

    /// The entries that this browser can use, in order. Entries with another format or technology are not
    /// downloaded. An entry with a syntax error does not affect the others.
    package static func parse(_ text: String) -> [FontFaceSource] {
        CSSComponentScanner.splitTopLevel(text, separator: ",").compactMap {
            entry($0.trimmingCSSWhitespace())
        }
    }

    private static let queryFormats: Set<String> = [
        "truetype", "opentype", "collection", "woff", "woff2",
    ]
    private static let formats: Set<String> = queryFormats.union([
        "truetype-variations", "opentype-variations", "woff-variations", "woff2-variations",
    ])
    private static let technologies: Set<String> = [
        "features-opentype", "features-aat", "variations", "color-colrv0", "color-sbix", "color-svg",
    ]

    /// Whether a `<font-format>` keyword is supported by `@supports font-format()`.
    static func supportsFormat(_ keyword: String) -> Bool {
        queryFormats.contains(keyword)
    }

    /// Whether a `<font-tech>` keyword is supported by `@supports font-tech()`.
    static func supportsTechnology(_ keyword: String) -> Bool {
        technologies.contains(keyword)
    }

    private static func entry(_ text: String) -> FontFaceSource? {
        if let argument = argument(of: "local", in: text) {
            let isQuoted = argument.first == "\"" || argument.first == "'"
            let names = cssFontFamilies(argument)
            guard names.count == 1, let name = names.first,
                !isQuoted || quotedString(in: argument, from: argument.startIndex)?.end == argument.endIndex
            else { return nil }
            // Unquoted names are identifiers with one space between them.
            return .local(isQuoted ? name : splitWhitespace(name).joined(separator: " "))
        }
        guard let url = parseURLFunction(text, from: text.startIndex), !url.value.isEmpty else { return nil }
        var hints = splitWhitespace(String(text[url.end...]))
        // The functions can touch each other and the URL.
        if hints.count == 1, let end = hints[0].firstIndex(of: ")"),
            hints[0].index(after: end) != hints[0].endIndex
        {
            let next = hints[0].index(after: end)
            hints = [String(hints[0][..<next]), String(hints[0][next...])]
        }
        if let hint = hints.first, let format = argument(of: "format", in: hint) {
            guard let name = keyword(format), formats.contains(name) else { return nil }
            hints.removeFirst()
        }
        if let hint = hints.first, let list = argument(of: "tech", in: hint) {
            let names = CSSComponentScanner.splitTopLevel(list, separator: ",", keepEmptyLast: true)
            guard names.allSatisfy({ technologies.contains($0.trimmingCSSWhitespace().asciiLowercased) })
            else {
                return nil
            }
            hints.removeFirst()
        }
        return hints.isEmpty ? .url(url.value) : nil
    }

    private static func argument(of function: String, in text: String) -> String? {
        guard text.utf8.last == 0x29, text.prefix(function.count + 1).lowercased() == function + "(" else {
            return nil
        }
        return String(text.dropFirst(function.count + 1).dropLast()).trimmingCSSWhitespace()
    }

    /// A format is a keyword, or a string for the sake of older style sheets.
    private static func keyword(_ text: String) -> String? {
        guard text.first == "\"" || text.first == "'" else { return text.asciiLowercased }
        guard let string = quotedString(in: text, from: text.startIndex), string.end == text.endIndex else {
            return nil
        }
        return string.value.asciiLowercased
    }
}
