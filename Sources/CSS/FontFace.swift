import Foundation

/// Descriptors stay associated with their resource, even when another download fails.
package struct FontFaceRule: Sendable {
    package let family: String
    /// The usable entries of `src`, in order. A font that a script supplies has none.
    package internal(set) var sources: [FontFaceSource]
    package internal(set) var media: MediaQuery?
    /// The number of the imported sheet that declares the font.
    package internal(set) var importedSheet: Int?
    package private(set) var unicodeRange: RangeSet<UInt32>?
    // An omitted or auto descriptor matches normal but does not constrain
    // the variation coordinate in the chosen font (CSS Fonts §4.4).
    package private(set) var weight: ClosedRange<Double>?
    package private(set) var width: ClosedRange<Double>?
    package var matchingWidth: ClosedRange<Double> { width ?? CSSFontWidth.normal...CSSFontWidth.normal }
    package private(set) var style = CSSFontFaceStyle.normal
    /// CSS Fonts 4 §7.2. Defaults that the properties of an element override.
    package private(set) var features: [CSSFontSetting] = []
    package private(set) var variations: [CSSFontSetting] = []
    package private(set) var metrics = FontMetricOverrides()
    /// CSS Fonts 5 §5.2. The percentage by which the font's glyphs and metrics are scaled.
    package private(set) var sizeAdjust = 100.0

    init?(body: String, media: MediaQuery?) {
        var family: String?
        var sources: [FontFaceSource] = []
        let descriptors = cssDescriptors(in: body)
        for (name, value) in descriptors {
            switch name {
            case "font-family":
                let names = cssFontFamilies(value)
                if names.count == 1 { family = names[0] }
            case "src":
                // An earlier declaration stays in effect if this one has nothing to offer.
                let usable = FontFaceSource.parse(value)
                if !usable.isEmpty { sources = usable }
            default: continue
            }
        }
        guard let family, !sources.isEmpty else { return nil }
        self.family = family
        self.sources = sources
        self.media = media
        apply(descriptors)
    }

    /// The rule for a font that a script supplies. Invalid descriptors have no effect.
    package init(family: String, descriptors: [(name: String, value: String)]) {
        self.family = family
        sources = []
        apply(descriptors)
    }

    private mutating func apply(_ descriptors: [(name: String, value: String)]) {
        for (name, value) in descriptors {
            switch name {
            case "unicode-range":
                if let parsed = Self.parseUnicodeRanges(value) { unicodeRange = parsed.ranges }
            case "font-weight", "font-width":
                let isWidth = name == "font-width"
                let tokens = splitWhitespace(value)
                let range: ClosedRange<Double>?
                if value.lowercased() == "auto" {
                    range = nil
                } else {
                    guard (1...2).contains(tokens.count) else { continue }
                    let values = tokens.compactMap(isWidth ? CSSFontWidth.number : CSSFontWeight.absolute)
                    guard values.count == tokens.count, let low = values.min(), let high = values.max() else {
                        continue
                    }
                    range = low...high
                }
                if isWidth { width = range } else { weight = range }
            case "font-style":
                if let parsed = CSSFontFaceStyle(value) { style = parsed }
            case "font-feature-settings": features = CSSFontSetting.parse(value, as: .feature)
            case "font-variation-settings": variations = CSSFontSetting.parse(value, as: .variation)
            case "ascent-override", "descent-override", "line-gap-override":
                guard let text = Self.descriptor(value, named: name) else { continue }
                let override = Self.percentage(text)
                switch name {
                case "ascent-override": metrics.ascent = override
                case "descent-override": metrics.descent = override
                default: metrics.lineGap = override
                }
            case "size-adjust":
                if let percentage = Self.percentage(value) { sizeAdjust = percentage }
            default: continue
            }
        }
    }

    /// A `<percentage [0,∞]>`.
    private static func percentage(_ value: String) -> Double? {
        guard let number = CSSLength.calculatedPercentage(value), number >= 0 else { return nil }
        return number
    }

    /// Returns the serialized value of a descriptor, or nil if the value is invalid.
    package static func descriptor(_ value: String, named name: String) -> String? {
        if name == "unicode-range" { return serializedUnicodeRange(value) }
        switch name {
        case "font-width":
            if value.lowercased() == "auto" { return "auto" }
            let tokens = splitWhitespace(value)
            let widths = tokens.compactMap(CSSFontWidth.specified)
            guard (1...2).contains(tokens.count), widths.count == tokens.count else { return nil }
            return widths.joined(separator: " ")
        case "font-style": return CSSFontFaceStyle.normalized(value)
        case "font-feature-settings": return CSSFontSetting.normalized(value, as: .feature)
        case "font-variation-settings": return CSSFontSetting.normalized(value, as: .variation)
        case "font-family", "src", "font-weight", "font-display", "font-named-instance":
            return value.isEmpty ? nil : value
        case "ascent-override", "descent-override", "line-gap-override", "size-adjust":
            let text = value.trimmingCSSWhitespace()
            if name != "size-adjust", text.asciiLowercased == "normal" { return "normal" }
            guard percentage(text) != nil else { return nil }
            return CSSPropertyValue.primitive(text).map { CSSPropertyValue.serialize($0.number) + "%" }
                ?? text
        default:
            return nil
        }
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
        let uncommented = CSSComponentScanner.strippingComments(source, separator: "")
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

}

/// CSS Fonts 4 §11.6. The metrics that a face replaces, as percentages of the used font size.
package struct FontMetricOverrides: Sendable, Equatable {
    package var ascent: Double?
    package var descent: Double?
    package var lineGap: Double?

    package init() {}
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
