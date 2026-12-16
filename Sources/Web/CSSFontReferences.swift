import CSS
import Foundation

/// Finds possible font-family uses without making a presentational match. This
/// retains declarations in inactive media and interaction rules that can apply
/// after the first load.
struct CSSFontReferences {
    private let declarations: String

    init(_ sources: [String]) {
        declarations = sources.map(Self.removingFontFaceRules).joined(separator: "\n")
    }

    func contains(_ family: String) -> Bool {
        let normalized = family.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if containsShorthand(normalized) { return true }
        var cursor = declarations.startIndex
        while let name = declarations.range(
            of: "font-family",
            options: [.caseInsensitive],
            range: cursor..<declarations.endIndex
        ) {
            guard Self.hasIdentifierBoundary(in: declarations, before: name.lowerBound),
                name.upperBound == declarations.endIndex
                    || !declarations[name.upperBound].isLetter && declarations[name.upperBound] != "-",
                let colon = declarations[name.upperBound...].firstIndex(of: ":"),
                declarations[name.upperBound..<colon].allSatisfy(\.isWhitespace)
            else {
                cursor = name.upperBound
                continue
            }
            let valueEnd =
                declarations[colon...].firstIndex(where: { $0 == ";" || $0 == "}" })
                ?? declarations.endIndex
            if cssFontFamilies(String(declarations[declarations.index(after: colon)..<valueEnd]))
                .contains(where: { $0.lowercased() == normalized })
            {
                return true
            }
            cursor = valueEnd < declarations.endIndex ? declarations.index(after: valueEnd) : valueEnd
        }
        return false
    }

    private func containsShorthand(_ family: String) -> Bool {
        var cursor = declarations.startIndex
        while let name = declarations.range(
            of: "font",
            options: [.caseInsensitive],
            range: cursor..<declarations.endIndex
        ) {
            let suffix = declarations[name.upperBound...]
            if Self.hasIdentifierBoundary(in: declarations, before: name.lowerBound),
                let colon = suffix.firstIndex(of: ":"), suffix[..<colon].allSatisfy(\.isWhitespace)
            {
                let valueEnd =
                    declarations[colon...].firstIndex(where: { $0 == ";" || $0 == "}" })
                    ?? declarations.endIndex
                let value = declarations[declarations.index(after: colon)..<valueEnd]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if value.range(of: family) != nil { return true }
            }
            cursor = name.upperBound
        }
        return false
    }

    private static func hasIdentifierBoundary(in source: String, before index: String.Index) -> Bool {
        guard index > source.startIndex else { return true }
        let previous = source[source.index(before: index)]
        return !previous.isLetter && !previous.isNumber && previous != "-" && previous != "_"
    }

    private static func removingFontFaceRules(from source: String) -> String {
        var output = ""
        var index = source.startIndex
        while index < source.endIndex {
            if source[index] == "\"" || source[index] == "'" {
                let end = quotedEnd(in: source, after: index)
                output += source[index..<end]
                index = end
                continue
            }
            if source[index...].hasPrefix("/*") {
                let end = source[index...].range(of: "*/")?.upperBound ?? source.endIndex
                output += source[index..<end]
                index = end
                continue
            }
            guard let nameEnd = source.index(index, offsetBy: 10, limitedBy: source.endIndex),
                String(source[index..<nameEnd]).caseInsensitiveCompare("@font-face") == .orderedSame,
                hasIdentifierBoundary(in: source, before: index),
                nameEnd == source.endIndex || source[nameEnd].isWhitespace || source[nameEnd] == "{",
                let open = nextOpenBrace(in: source, after: nameEnd),
                let close = matchingBrace(in: source, after: open)
            else {
                output.append(source[index])
                index = source.index(after: index)
                continue
            }
            index = source.index(after: close)
        }
        return output
    }

    private static func quotedEnd(in source: String, after opening: String.Index) -> String.Index {
        let quote = source[opening]
        var index = source.index(after: opening)
        while index < source.endIndex {
            if source[index] == "\\" {
                index = source.index(index, offsetBy: 2, limitedBy: source.endIndex) ?? source.endIndex
            } else if source[index] == quote {
                return source.index(after: index)
            } else {
                index = source.index(after: index)
            }
        }
        return source.endIndex
    }

    private static func nextOpenBrace(in source: String, after start: String.Index) -> String.Index? {
        var index = start
        while index < source.endIndex {
            if source[index] == "{" { return index }
            if source[index] == ";" { return nil }
            index = source.index(after: index)
        }
        return nil
    }

    private static func matchingBrace(in source: String, after opening: String.Index) -> String.Index? {
        var depth = 1
        var index = source.index(after: opening)
        while index < source.endIndex {
            if source[index] == "\"" || source[index] == "'" {
                index = quotedEnd(in: source, after: index)
                continue
            }
            if source[index...].hasPrefix("/*") {
                index = source[index...].range(of: "*/")?.upperBound ?? source.endIndex
                continue
            }
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
            index = source.index(after: index)
        }
        return nil
    }
}
