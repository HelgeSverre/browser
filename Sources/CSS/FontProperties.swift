import Foundation

/// CSS Fonts 4 §2.4. A computed `font-style`.
package enum CSSFontStyle: Hashable, Sendable {
    case normal
    case italic
    /// The angle in degrees. Zero is the same as `normal`.
    case oblique(Double)

    /// The angle of `oblique` without a number. Faces that are at least this slanted count as italic.
    package static let defaultAngle = 14.0

    package init?(_ text: String) {
        let tokens = splitWhitespace(text.asciiLowercased)
        switch (tokens.first, tokens.count) {
        case ("normal", 1): self = .normal
        case ("italic", 1): self = .italic
        case ("oblique", 1): self = .oblique(Self.defaultAngle)
        case ("oblique", 2):
            guard let angle = Self.angle(tokens[1]) else { return nil }
            self = angle == 0 ? .normal : .oblique(angle)
        default: return nil
        }
    }

    /// The angle to slant an upright face by.
    package var angle: Double {
        switch self {
        case .normal: 0
        case .italic: Self.defaultAngle
        case .oblique(let angle): angle
        }
    }

    /// Whether an italic face is a better match than an upright one.
    package var prefersItalic: Bool {
        switch self {
        case .normal: false
        case .italic: true
        case .oblique(let angle): angle >= Self.defaultAngle
        }
    }

    /// An `<angle [-90deg,90deg]>`.
    fileprivate static func angle(_ token: String) -> Double? {
        guard token.last?.isLetter == true, let angle = cssRawAngle(token), abs(angle) <= 90 else {
            return nil
        }
        return angle
    }

    static func normalized(_ text: String) -> String? {
        guard let style = CSSFontStyle(text) else { return nil }
        let tokens = splitWhitespace(text.asciiLowercased)
        guard case .oblique = style, tokens.count == 2, let angle = CSSPropertyValue.primitive(tokens[1])
        else { return style == .normal ? "normal" : tokens[0] }
        return "oblique " + CSSPropertyValue.serialize(angle.number) + angle.unit
    }

    static func computed(_ text: String) -> String {
        guard let style = CSSFontStyle(text), case .oblique(let angle) = style, text.contains(" ") else {
            return text
        }
        return "oblique " + CSSPropertyValue.serialize(angle) + "deg"
    }
}

/// CSS Fonts 4 §4.4. The styles that an `@font-face` rule offers.
package enum CSSFontFaceStyle: Equatable, Sendable {
    case normal
    case italic
    case oblique(ClosedRange<Double>)

    init?(_ text: String) {
        let tokens = splitWhitespace(text.asciiLowercased)
        if tokens.first == "oblique", tokens.count == 3 {
            guard let first = CSSFontStyle.angle(tokens[1]), let second = CSSFontStyle.angle(tokens[2]) else {
                return nil
            }
            self = .oblique(min(first, second)...max(first, second))
            return
        }
        switch CSSFontStyle(text) {
        case .normal?: self = .normal
        case .italic?: self = .italic
        case .oblique(let angle)?: self = .oblique(angle...angle)
        case nil: return nil
        }
    }

    /// The descriptor that has this meaning.
    package var text: String {
        switch self {
        case .normal: return "normal"
        case .italic: return "italic"
        case .oblique(let range):
            let angles =
                range.lowerBound == range.upperBound
                ? [range.lowerBound] : [range.lowerBound, range.upperBound]
            if angles == [CSSFontStyle.defaultAngle] { return "oblique" }
            return (["oblique"] + angles.map { CSSPropertyValue.serialize($0) + "deg" }).joined(
                separator: " "
            )
        }
    }

    static func normalized(_ text: String) -> String? {
        guard CSSFontFaceStyle(text) != nil else { return nil }
        return splitWhitespace(text.asciiLowercased).map { token in
            token == "oblique"
                ? token
                : CSSPropertyValue.primitive(token).map { CSSPropertyValue.serialize($0.number) + $0.unit }
                    ?? token
        }.joined(separator: " ")
    }

    /// CSS Fonts 4 §5.2. Orders faces for the requested style. The lowest rank is the best match.
    package func rank(for style: CSSFontStyle) -> (Int, Double) {
        if self == .italic {
            switch style {
            case .italic: return (0, 0)
            case .oblique(let angle) where angle >= CSSFontStyle.defaultAngle: return (3, 0)
            case .normal, .oblique: return (4, 0)
            }
        }
        let range = if case .oblique(let range) = self { range } else { 0.0...0.0 }
        func nearest(_ angle: Double) -> Double { min(range.upperBound, max(range.lowerBound, angle)) }
        switch style {
        case .normal:
            let angle = nearest(0)
            return angle == 0 ? (0, 0) : (angle > 0 ? 1 : 2, abs(angle))
        case .italic, .oblique:
            let requested = abs(style.angle)
            // The search for a negative angle mirrors the search for a positive one.
            let angle = nearest(style.angle) * (style.angle < 0 ? -1 : 1)
            if angle == requested { return (style == .italic ? 1 : 0, 0) }
            let distance = abs(angle - requested)
            if angle < 0 { return (6, distance) }
            // Below the angle of an italic, the upright face is nearer than a more slanted one.
            let prefersLarger = requested >= CSSFontStyle.defaultAngle
            if angle == 0, prefersLarger { return (5, distance) }
            return ((angle > requested) == prefersLarger ? 1 : 2, distance)
        }
    }
}

/// CSS Fonts 4 §6.12 and §8.2. One entry of `font-feature-settings` or `font-variation-settings`.
package struct CSSFontSetting: Hashable, Sendable {
    /// Four ASCII characters.
    package let tag: String
    package let value: Double

    package init(tag: String, value: Double) {
        self.tag = tag
        self.value = value
    }

    package enum Kind: Sendable { case feature, variation }

    package static func parse(_ text: String, as kind: Kind) -> [CSSFontSetting] {
        (entries(text, as: kind) ?? []).map(\.setting)
    }

    private static func entries(_ text: String, as kind: Kind) -> [(setting: Self, isCalculated: Bool)]? {
        if text.asciiLowercased == "normal" { return [] }
        var result: [(setting: Self, isCalculated: Bool)] = []
        for item in CSSComponentScanner.splitTopLevel(text, separator: ",", keepEmptyLast: true) {
            let item = item.trimmingCSSWhitespace()
            guard item.first == "\"" || item.first == "'",
                let string = quotedString(in: item, from: item.startIndex), string.value.utf8.count == 4,
                string.value.utf8.allSatisfy({ (0x20...0x7E).contains($0) })
            else { return nil }
            let rest = String(item[string.end...]).trimmingCSSWhitespace()
            let value: Double
            var isCalculated = false
            switch (kind, rest.asciiLowercased) {
            case (.feature, ""), (.feature, "on"): value = 1
            case (.feature, "off"): value = 0
            default:
                if let number = cssNumber(rest) {
                    if kind == .feature, number < 0 || Int(rest) == nil { return nil }
                    value = number
                } else {
                    guard case .number(let number)? = CSSLength.absoluteValue(rest) else { return nil }
                    value = kind == .feature ? max(0, number.rounded()) : number
                    isCalculated = true
                }
            }
            result.append((CSSFontSetting(tag: string.value, value: value), isCalculated))
        }
        return result
    }

    private func text(as kind: Kind, isCalculated: Bool = false) -> String {
        let name = serializedCSSString(tag)
        let number = CSSPropertyValue.serialize(value)
        if isCalculated { return "\(name) calc(\(number))" }
        return kind == .feature && value == 1 ? name : name + " " + number
    }

    static func normalized(_ text: String, as kind: Kind) -> String? {
        guard let entries = entries(text, as: kind) else { return nil }
        if entries.isEmpty { return "normal" }
        return entries.map { $0.setting.text(as: kind, isCalculated: $0.isCalculated) }.joined(
            separator: ", "
        )
    }

    package static func serialize(_ settings: [CSSFontSetting], as kind: Kind) -> String {
        settings.isEmpty ? "normal" : settings.map { $0.text(as: kind) }.joined(separator: ", ")
    }

    /// The last entry for a tag wins, and the order of tags has no meaning.
    static func computed(_ text: String, as kind: Kind) -> String {
        serialize(effective(text, as: kind), as: kind)
    }

    private static func effective(_ text: String, as kind: Kind) -> [CSSFontSetting] {
        var values: [String: Double] = [:]
        for setting in parse(text, as: kind) { values[setting.tag] = setting.value }
        return values.sorted { $0.key < $1.key }.map { CSSFontSetting(tag: $0.key, value: $0.value) }
    }

    /// CSS Fonts 4 §8.2. Only values that set the same axes have values in between.
    static func combineVariations(from: String, to: String, by operation: CSSValueCombination) -> String? {
        let (first, second) = (effective(from, as: .variation), effective(to, as: .variation))
        guard first.map(\.tag) == second.map(\.tag) else { return nil }
        let settings = zip(first, second).map {
            CSSFontSetting(tag: $0.tag, value: operation.number($0.value, $1.value))
        }
        return serialize(settings, as: .variation)
    }
}

/// CSS Fonts 4 §6. The longhands of `font-variant` that select glyphs, with their keywords. A value can
/// have one keyword from each group.
package enum CSSFontVariant {
    private static let groups: [(name: String, keywords: [[String]])] = [
        (
            "font-variant-ligatures",
            [
                ["common-ligatures", "no-common-ligatures"],
                ["discretionary-ligatures", "no-discretionary-ligatures"],
                ["historical-ligatures", "no-historical-ligatures"], ["contextual", "no-contextual"],
            ]
        ),
        (
            "font-variant-caps",
            [["small-caps", "all-small-caps", "petite-caps", "all-petite-caps", "unicase", "titling-caps"]]
        ),
        ("font-variant-alternates", [["historical-forms"]]),
        (
            "font-variant-numeric",
            [
                ["lining-nums", "oldstyle-nums"], ["proportional-nums", "tabular-nums"],
                ["diagonal-fractions", "stacked-fractions"], ["ordinal"], ["slashed-zero"],
            ]
        ),
        (
            "font-variant-east-asian",
            [
                ["jis78", "jis83", "jis90", "jis04", "simplified", "traditional"],
                ["full-width", "proportional-width"], ["ruby"],
            ]
        ),
        ("font-variant-position", [["sub", "super"]]),
        ("font-variant-emoji", [["text", "emoji", "unicode"]]),
    ]
    static let longhands = groups.map(\.name)

    /// The value of every longhand, or nil if a keyword is unknown or stands in the way of another.
    static func expand(_ text: String) -> [(name: String, value: String)]? {
        let tokens = splitWhitespace(text)
        if tokens.count == 1, tokens[0].asciiLowercased == "normal" {
            return longhands.map { ($0, "normal") }
        }
        if tokens.count == 1, tokens[0].asciiLowercased == "none" {
            return longhands.map { ($0, $0 == "font-variant-ligatures" ? "none" : "normal") }
        }
        var remaining = tokens
        var alternates: [CSSFontVariantAlternate] = []
        var alternateSlots = Set<Int>()
        var duplicateAlternate = false
        let values = groups.map { name, keywords -> (name: String, value: String) in
            if name == "font-variant-alternates" {
                var index = 0
                while index < remaining.count {
                    if let alternate = CSSFontVariantAlternate.parseSingle(remaining[index]) {
                        guard alternateSlots.insert(alternate.slotIndex).inserted else {
                            duplicateAlternate = true
                            break
                        }
                        alternates.append(alternate)
                        remaining.remove(at: index)
                    } else {
                        index += 1
                    }
                }
                alternates.sort { $0.slotIndex < $1.slotIndex }
                return (name: name, value: CSSFontVariantAlternate.serialize(alternates))
            }
            let chosen = keywords.compactMap { group in
                remaining.firstIndex(where: { group.contains($0.asciiLowercased) }).map {
                    remaining.remove(at: $0).asciiLowercased
                }
            }
            return (name: name, value: chosen.isEmpty ? "normal" : chosen.joined(separator: " "))
        }
        guard !tokens.isEmpty, !duplicateAlternate, remaining.isEmpty else { return nil }
        return values
    }

    static func normalized(_ text: String, for longhand: String) -> String? {
        guard let values = expand(text), let value = values.first(where: { $0.name == longhand })?.value,
            values.allSatisfy({ $0.name == longhand || $0.value == "normal" }),
            value != "normal" || text.asciiLowercased == "normal"
        else { return nil }
        return value
    }

    /// The shorthand for the values of the longhands, or an empty string if there is none.
    static func shorthand(_ value: (String) -> String) -> String {
        let values = longhands.map(value).filter { $0 != "normal" }
        if values.contains("none") { return values.count == 1 ? "none" : "" }
        return values.isEmpty ? "normal" : values.joined(separator: " ")
    }
}

/// CSS Fonts 5 §5.5: metric-based scaling specification for `font-size-adjust`.
package struct CSSFontSizeAdjust: Hashable, Sendable {
    package enum Metric: String, Hashable, Sendable {
        case exHeight = "ex-height"
        case capHeight = "cap-height"
        case chWidth = "ch-width"
        case icWidth = "ic-width"
        case icHeight = "ic-height"
    }

    package enum Value: Hashable, Sendable {
        case number(Double)
        case fromFont
    }

    package let metric: Metric
    package let value: Value

    package init(metric: Metric = .exHeight, value: Value) {
        self.metric = metric
        self.value = value
    }

    package var cssText: String {
        let valueText: String
        switch value {
        case .fromFont: valueText = "from-font"
        case .number(let n): valueText = CSSPropertyValue.serialize(n)
        }
        return metric == .exHeight ? valueText : "\(metric.rawValue) \(valueText)"
    }

    /// Parses `none | [ex-height | cap-height | ch-width | ic-width | ic-height]? [from-font | <number [0,∞]>]`.
    package static func parse(_ raw: String) -> CSSFontSizeAdjust? {
        let tokens = splitWhitespace(raw).map(\.asciiLowercased)
        guard !tokens.isEmpty, tokens.count <= 2 else { return nil }
        if tokens == ["none"] { return nil }
        let metric: Metric
        let valueToken: String
        if tokens.count == 2 {
            guard let parsed = Metric(rawValue: tokens[0]) else { return nil }
            metric = parsed
            valueToken = tokens[1]
        } else {
            metric = .exHeight
            valueToken = tokens[0]
        }
        if valueToken == "from-font" {
            return CSSFontSizeAdjust(metric: metric, value: .fromFont)
        }
        guard let number = cssNumber(valueToken), number.isFinite, number >= 0 else { return nil }
        return CSSFontSizeAdjust(metric: metric, value: .number(number))
    }

    package static func normalized(_ raw: String) -> String? {
        let tokens = splitWhitespace(raw).map(\.asciiLowercased)
        if tokens == ["none"] { return "none" }
        return parse(raw)?.cssText
    }
}

/// The properties that select glyphs or adjust a font after its family, size, weight, width and style.
package enum CSSFontProperties {
    static let synthesis = [
        "font-synthesis-weight", "font-synthesis-style",
        "font-synthesis-small-caps", "font-synthesis-position",
    ]
    /// The properties besides the ones it sets that the `font` shorthand resets.
    static let resetByFont = [
        "font-kerning", "font-optical-sizing", "font-feature-settings", "font-variation-settings",
    ]
    /// Every longhand. All of them inherit.
    package static let details =
        CSSFontVariant.longhands + resetByFont + synthesis + ["font-size-adjust", "text-rendering"]
    private static let validated = Set(details).union(["font-style", "font-variant", "font-synthesis"])

    static func validates(_ name: String) -> Bool { validated.contains(name) }

    static func initialValue(of longhand: String) -> String {
        if longhand == "font-size-adjust" { return "none" }
        return longhand.hasPrefix("font-synthesis-") || longhand == "font-kerning"
            || longhand == "font-optical-sizing" || longhand == "text-rendering" ? "auto" : "normal"
    }

    /// The canonical spelling of a valid value.
    static func normalized(_ text: String, for name: String) -> String? {
        func keyword(_ values: [String]) -> String? {
            let keyword = text.asciiLowercased
            return values.contains(keyword) ? keyword : nil
        }
        switch name {
        case "font-style": return CSSFontStyle.normalized(text)
        case "font-size-adjust": return CSSFontSizeAdjust.normalized(text)
        case "font-kerning": return keyword(["auto", "normal", "none"])
        case "text-rendering":
            switch text.asciiLowercased {
            case "auto": return "auto"
            case "optimizespeed": return "optimizeSpeed"
            case "optimizelegibility": return "optimizeLegibility"
            case "geometricprecision": return "geometricPrecision"
            default: return nil
            }
        case "font-optical-sizing", "font-synthesis-weight", "font-synthesis-style",
            "font-synthesis-small-caps", "font-synthesis-position":
            return keyword(["auto", "none"])
        case "font-feature-settings": return CSSFontSetting.normalized(text, as: .feature)
        case "font-variation-settings": return CSSFontSetting.normalized(text, as: .variation)
        case "font-variant":
            return CSSFontVariant.expand(text).map { values in
                CSSFontVariant.shorthand { name in values.first { $0.name == name }?.value ?? "normal" }
            }
        case "font-synthesis":
            return expandSynthesis(text).map { values in
                synthesisShorthand { name in values.first { $0.name == name }?.value ?? "none" }
            }
        default: return CSSFontVariant.normalized(text, for: name)
        }
    }

    static func computed(_ value: String, for name: String) -> String {
        switch name {
        case "font-style": CSSFontStyle.computed(value)
        case "font-feature-settings": CSSFontSetting.computed(value, as: .feature)
        case "font-variation-settings": CSSFontSetting.computed(value, as: .variation)
        default: value
        }
    }

    static func expandSynthesis(_ text: String) -> [(name: String, value: String)]? {
        let tokens = splitWhitespace(text.asciiLowercased)
        if tokens == ["none"] { return synthesis.map { ($0, "none") } }
        let names = tokens.map { "font-synthesis-" + $0 }
        guard !names.isEmpty, Set(names).count == names.count, names.allSatisfy(synthesis.contains) else {
            return nil
        }
        return synthesis.map { ($0, names.contains($0) ? "auto" : "none") }
    }

    static func synthesisShorthand(_ value: (String) -> String) -> String {
        let parts = synthesis.filter { value($0) == "auto" }.map { $0.dropFirst("font-synthesis-".count) }
        return parts.isEmpty ? "none" : parts.joined(separator: " ")
    }

    private static let genericFamilies: Set<String> = [
        "serif", "sans-serif", "cursive", "fantasy", "monospace", "system-ui",
        "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded", "emoji", "math", "fangsong",
    ]

    /// CSSOM §6.7.1 / CSS Fonts 4 §3.1: generic keywords serialize lowercase unquoted,
    /// single valid non-generic identifiers stay unquoted, and quoted or multi-word names
    /// serialize with double quotes.
    static func normalizedFontFamily(_ input: String) -> String? {
        let items = CSSComponentScanner.splitTopLevel(input, separator: ",", keepEmptyLast: true)
        guard !items.isEmpty else { return nil }
        var normalized: [String] = []
        normalized.reserveCapacity(items.count)
        for item in items {
            let trimmed = item.trimmingCSSWhitespace()
            guard !trimmed.isEmpty else { return nil }
            if trimmed.first == "\"" || trimmed.first == "'" {
                guard let string = quotedString(in: trimmed, from: trimmed.startIndex),
                    string.end == trimmed.endIndex
                else { return nil }
                normalized.append(serializedCSSString(string.value))
            } else {
                let tokens = splitWhitespace(trimmed)
                guard !tokens.isEmpty else { return nil }
                var identifiers: [String] = []
                identifiers.reserveCapacity(tokens.count)
                for token in tokens {
                    guard let ident = cssIdentifier(token) else { return nil }
                    identifiers.append(ident)
                }
                if identifiers.count == 1 {
                    let ident = identifiers[0]
                    let lower = ident.asciiLowercased
                    guard lower != "default", !CSSPropertyValue.cssWideKeywords.contains(lower) else {
                        return nil
                    }
                    normalized.append(genericFamilies.contains(lower) ? lower : ident)
                } else {
                    normalized.append(serializedCSSString(identifiers.joined(separator: " ")))
                }
            }
        }
        return normalized.joined(separator: ", ")
    }
}
