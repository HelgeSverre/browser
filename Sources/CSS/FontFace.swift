import Foundation

/// Descriptors stay associated with their resource, even when another download fails.
package struct FontFaceRule: Sendable {
    package let family: String
    package let source: String
    package let media: MediaQuery?
    package private(set) var unicodeRange: RangeSet<UInt32>?
    package private(set) var weight: ClosedRange<Double> = 400...400
    package private(set) var italic = false

    init?(body: String, media: MediaQuery?) {
        var family: String?
        var source: String?
        for (name, value) in cssDescriptors(in: body) {
            switch name {
            case "font-family":
                let names = cssFontFamilies(value)
                if names.count == 1 { family = names[0] }
            case "src":
                if let url = cssResourceURLs(in: value).first { source = url.value }
            case "unicode-range":
                if let parsed = Self.parseUnicodeRanges(value) { unicodeRange = parsed.ranges }
            case "font-weight":
                let tokens = splitWhitespace(value.lowercased())
                let weights = tokens.compactMap { token -> Double? in
                    switch token {
                    case "normal": return 400
                    case "bold": return 700
                    default:
                        guard let weight = Double(token), (1...1000).contains(weight) else { return nil }
                        return weight
                    }
                }
                if (1...2).contains(tokens.count), weights.count == tokens.count,
                    let low = weights.min(), let high = weights.max()
                {
                    weight = low...high
                }
            case "font-style":
                switch value.lowercased() {
                case "italic", "oblique": italic = true
                case "normal": italic = false
                default: break
                }
            default: continue
            }
        }
        guard let family, let source else { return nil }
        self.family = family
        self.source = source
        self.media = media
    }

    /// CSS Fonts range syntax has its own token grammar. Comments can appear
    /// between its component tokens, while ordinary ASCII CSS whitespace cannot.
    /// Keep parsing and serialization together so descriptors and CSSOM expose
    /// the same canonical text.
    package static func serializedUnicodeRange(_ source: String) -> String? {
        parseUnicodeRanges(source)?.serialized
    }

    private struct UnicodeRanges {
        let values: [ClosedRange<UInt32>]

        var ranges: RangeSet<UInt32> {
            RangeSet(values.map { $0.lowerBound..<$0.upperBound + 1 })
        }

        var serialized: String {
            values.map { range in
                let lower = Self.hex(range.lowerBound)
                let upper = Self.hex(range.upperBound)
                return lower == upper ? "U+\(lower)" : "U+\(lower)-\(upper)"
            }.joined(separator: ", ")
        }

        private static func hex(_ scalar: UInt32) -> String {
            String(scalar, radix: 16, uppercase: true)
        }
    }

    private static func parseUnicodeRanges(_ source: String) -> UnicodeRanges? {
        guard let uncommented = removingComments(from: source) else { return nil }
        var values: [ClosedRange<UInt32>] = []
        for rawComponent in uncommented.split(separator: ",", omittingEmptySubsequences: false) {
            let component = rawComponent.trimmingCharacters(in: .cssWhitespace)
            guard
                !component.isEmpty,
                !component.unicodeScalars.contains(where: CharacterSet.cssWhitespace.contains),
                component.count >= 3, component.prefix(2).lowercased() == "u+"
            else { return nil }
            let body = component.dropFirst(2)
            guard let range = parseUnicodeRangeBody(body) else { return nil }
            values.append(range)
        }
        return UnicodeRanges(values: values)
    }

    private static func parseUnicodeRangeBody(_ body: Substring) -> ClosedRange<UInt32>? {
        if body.contains("?") {
            guard !body.contains("-"), (1...6).contains(body.count),
                let firstWildcard = body.firstIndex(of: "?"),
                body[firstWildcard...].allSatisfy({ $0 == "?" })
            else { return nil }
            let lowerDigits = body.replacingOccurrences(of: "?", with: "0")
            let upperDigits = body.replacingOccurrences(of: "?", with: "F")
            guard
                let lower = unicodeScalar(lowerDigits),
                let upper = unicodeScalar(upperDigits)
            else { return nil }
            return lower...upper
        }

        let endpoints = body.split(separator: "-", omittingEmptySubsequences: false)
        guard
            (1...2).contains(endpoints.count),
            let lower = unicodeScalar(String(endpoints[0])),
            let upper = unicodeScalar(String(endpoints[endpoints.count - 1])), lower <= upper
        else { return nil }
        return lower...upper
    }

    private static func unicodeScalar(_ digits: String) -> UInt32? {
        guard (1...6).contains(digits.utf8.count), digits.allSatisfy(\.isHexDigit),
            let scalar = UInt32(digits, radix: 16), scalar <= 0x10_FFFF
        else { return nil }
        return scalar
    }

    /// CSS comments behave as whitespace tokens. In this micro-syntax their
    /// positions are already token boundaries, so remove them without adding a
    /// literal whitespace character that would make a valid range invalid.
    private static func removingComments(from source: String) -> String? {
        var output = ""
        var index = source.startIndex
        while index < source.endIndex {
            guard source[index...].hasPrefix("/*") else {
                output.append(source[index])
                index = source.index(after: index)
                continue
            }
            guard let end = source[index...].range(of: "*/")?.upperBound else { return nil }
            index = end
        }
        return output
    }
}

/// Splits a CSS family list while preserving commas inside quoted names.
package func cssFontFamilies(_ value: String) -> [String] {
    var result: [String] = []
    var part = ""
    var quote: Character?
    var escaped = false
    for character in value {
        if escaped {
            part.append(character)
            escaped = false
            continue
        }
        if character == "\\" {
            escaped = true
            continue
        }
        if character == "\"" || character == "'" {
            if quote == character {
                quote = nil
            } else if quote == nil {
                quote = character
            } else {
                part.append(character)
            }
            continue
        }
        if character == ",", quote == nil {
            let family = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !family.isEmpty { result.append(family) }
            part = ""
        } else {
            part.append(character)
        }
    }
    let family = part.trimmingCharacters(in: .whitespacesAndNewlines)
    if !family.isEmpty { result.append(family) }
    return result
}
