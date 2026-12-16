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
                if let ranges = Self.ranges(value) { unicodeRange = ranges }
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

    /// CSS Fonts §4.5. A trailing wildcard fills a hex digit, so U+4?? spans
    /// U+0400 through U+04FF. A malformed component invalidates the descriptor.
    private static func ranges(_ text: String) -> RangeSet<UInt32>? {
        func scalar(_ digits: Substring) -> UInt32? {
            guard (1...6).contains(digits.utf8.count), digits.allSatisfy(\.isHexDigit),
                let value = UInt32(digits, radix: 16), value <= 0x10ffff
            else { return nil }
            return value
        }
        var ranges: [Range<UInt32>] = []
        for component in text.split(separator: ",", omittingEmptySubsequences: false) {
            let token = component.trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.prefix(2).lowercased() == "u+" else { return nil }
            let range = token.dropFirst(2)
            if let wildcard = range.firstIndex(of: "?") {
                guard range.utf8.count <= 6, range[wildcard...].allSatisfy({ $0 == "?" }),
                    let lower = scalar(range.replacingOccurrences(of: "?", with: "0")[...]),
                    let upper = scalar(range.replacingOccurrences(of: "?", with: "f")[...])
                else { return nil }
                ranges.append(lower..<(upper + 1))
            } else {
                let ends = range.split(separator: "-", omittingEmptySubsequences: false)
                guard (1...2).contains(ends.count), let lower = scalar(ends[0]),
                    let upper = scalar(ends[ends.count - 1]), lower <= upper
                else { return nil }
                ranges.append(lower..<(upper + 1))
            }
        }
        return RangeSet(ranges)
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
