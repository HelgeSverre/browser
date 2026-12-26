import CSS
import Foundation

/// Everything that selects a font and its glyphs. It is the key for resolved fonts.
package struct FontRequest: Hashable {
    package var family: String
    package var size: Double
    package var weight: Double
    package var width: Double
    package var style: CSSFontStyle
    /// The other font properties, or nil if none of them has an effect.
    package var details: FontDetails?
    /// Normalized CJK fallback bucket (`ja`, `zh-Hans`, `zh-Hant`, `zh-HK`, `ko`),
    /// or `nil` for non-CJK languages so font caches stay bounded.
    package var language: String?

    package init(
        family: String,
        size: Double,
        weight: Double = CSSFontWeight.normal,
        width: Double = CSSFontWidth.normal,
        style: CSSFontStyle = .normal,
        details: FontDetails? = nil,
        language: String? = nil
    ) {
        self.family = family
        self.size = size
        self.weight = weight
        self.width = width
        self.style = style
        self.details = details == FontDetails() ? nil : details
        self.language = Self.cjkLanguageBucket(language)
    }

    init(style: ComputedStyle, size: Double, language: String? = nil) {
        self.init(
            family: style["font-family"] ?? "Times",
            size: max(0.01, size),
            weight: style["font-weight"].flatMap(Double.init) ?? CSSFontWeight.normal,
            width: style["font-width"].flatMap { Double($0.dropLast()) } ?? CSSFontWidth.normal,
            style: style["font-style"].flatMap(CSSFontStyle.init) ?? .normal,
            details: FontDetails(style: style),
            language: language
        )
    }

    /// Returns a copy with `font-variant-alternates` resolved against `table` for `family`.
    func resolvingAlternates(
        for family: String,
        using table: CSSFontFeatureValues
    ) -> FontRequest {
        guard let details, !details.alternates.isEmpty else { return self }
        var copy = self
        let resolved = details.resolvingAlternates(for: family, using: table)
        copy.details = resolved == FontDetails() ? nil : resolved
        return copy
    }

    /// Returns a copy with unresolved functional `font-variant-alternates` cleared.
    func clearingAlternates() -> FontRequest {
        guard let details, !details.alternates.isEmpty else { return self }
        var copy = self
        var cleared = details
        cleared.alternates = []
        copy.details = cleared == FontDetails() ? nil : cleared
        return copy
    }

    static func cjkLanguageBucket(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let parts =
            raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: "-", omittingEmptySubsequences: true)
        guard let primary = parts.first else { return nil }
        switch primary {
        case "ja": return "ja"
        case "ko": return "ko"
        case "zh":
            let subtags = parts.dropFirst()
            if subtags.contains("hans") { return "zh-Hans" }
            if subtags.contains("hk") || subtags.contains("mo") { return "zh-HK" }
            if subtags.contains("hant") || subtags.contains("tw") { return "zh-Hant" }
            return "zh-Hans"
        default: return nil
        }
    }
}

/// CSS Fonts 4 §6.5 `font-variant-position`.
package enum FontPositionVariant: String, Hashable, Sendable {
    case normal
    case sub
    case `super`

    init(_ raw: String) {
        self = Self(rawValue: raw.asciiLowercased) ?? .normal
    }
}

/// CSS Fonts 4 §6.11 `font-variant-emoji`.
package enum FontEmojiVariant: String, Hashable, Sendable {
    case normal
    case text
    case emoji
    case unicode

    init(_ raw: String) {
        self = Self(rawValue: raw.asciiLowercased) ?? .normal
    }
}

/// The properties that select glyphs or adjust a font once its face is known.
package struct FontDetails: Hashable {
    /// The keyword of `font-variant-caps`.
    package var capitals = "normal"
    /// Typed `font-variant-position` (`normal` | `sub` | `super`).
    package var positionVariant: FontPositionVariant = .normal
    /// Typed `font-variant-emoji` (`normal` | `text` | `emoji` | `unicode`).
    package var emojiVariant: FontEmojiVariant = .normal
    /// Default OpenType features implied by `text-rendering`, applied before
    /// `variants` and `features` so explicit font properties override them.
    var renderingDefaults: [CSSFontSetting] = []
    /// The features of `font-kerning` and the other `font-variant` longhands.
    var variants: [CSSFontSetting] = []
    /// Functional `font-variant-alternates` entries awaiting resolution for a matched font family.
    var alternates: [CSSFontVariantAlternate] = []
    /// The entries of `font-feature-settings`, which override the other features.
    var features: [CSSFontSetting] = []
    var variations: [CSSFontSetting] = []
    var hasOpticalSizing = true
    var synthesizesWeight = true
    var synthesizesStyle = true
    var synthesizesCapitals = true
    package var synthesizesPosition = true
    var sizeAdjust: CSSFontSizeAdjust? = nil

    package init() {}

    init?(style: ComputedStyle) {
        guard CSSFontProperties.details.contains(where: { style[$0] != nil }) else { return nil }
        for name in CSSFontProperties.details {
            guard let value = style[name] else { continue }
            switch name {
            case "font-variant-caps": capitals = value
            case "font-variant-position": positionVariant = FontPositionVariant(value)
            case "font-variant-emoji": emojiVariant = FontEmojiVariant(value)
            case "font-feature-settings": features = CSSFontSetting.parse(value, as: .feature)
            case "font-variation-settings": variations = CSSFontSetting.parse(value, as: .variation)
            case "font-optical-sizing": hasOpticalSizing = value != "none"
            case "font-synthesis-weight": synthesizesWeight = value != "none"
            case "font-synthesis-style": synthesizesStyle = value != "none"
            case "font-synthesis-small-caps": synthesizesCapitals = value != "none"
            case "font-synthesis-position": synthesizesPosition = value != "none"
            case "font-size-adjust": sizeAdjust = CSSFontSizeAdjust.parse(value)
            case "font-kerning":
                if value != "auto" {
                    variants.append(CSSFontSetting(tag: "kern", value: value == "none" ? 0 : 1))
                }
            case "text-rendering":
                switch value.asciiLowercased {
                case "optimizespeed":
                    renderingDefaults = [
                        CSSFontSetting(tag: "kern", value: 0),
                        CSSFontSetting(tag: "liga", value: 0),
                        CSSFontSetting(tag: "clig", value: 0),
                        CSSFontSetting(tag: "calt", value: 0),
                    ]
                case "optimizelegibility":
                    renderingDefaults = [
                        CSSFontSetting(tag: "kern", value: 1),
                        CSSFontSetting(tag: "liga", value: 1),
                        CSSFontSetting(tag: "clig", value: 1),
                        CSSFontSetting(tag: "calt", value: 1),
                    ]
                default:
                    break
                }
            case "font-variant-ligatures" where value == "none":
                variants += Self.ligatures.map { CSSFontSetting(tag: $0, value: 0) }
            case "font-variant-alternates":
                for alternate in CSSFontVariantAlternate.parseList(value) ?? [] {
                    if alternate == .historicalForms {
                        variants.append(CSSFontSetting(tag: "hist", value: 1))
                    } else {
                        alternates.append(alternate)
                    }
                }
            default:
                for keyword in value.split(separator: " ") {
                    let isOff = keyword.hasPrefix("no-")
                    let tags = Self.tags[String(isOff ? keyword.dropFirst(3) : keyword)] ?? []
                    variants += tags.map { CSSFontSetting(tag: $0, value: isOff ? 0 : 1) }
                }
            }
        }
    }

    /// Resolves functional `font-variant-alternates` entries against `@font-feature-values`
    /// for `family`, appending concrete OpenType settings to `variants` and clearing `alternates`
    /// so process-global caches (`SystemFontCache`) stay keyed by resolved settings.
    package func resolvingAlternates(
        for family: String,
        using table: CSSFontFeatureValues
    ) -> FontDetails {
        guard !alternates.isEmpty else { return self }
        var copy = self
        copy.variants += table.settings(for: alternates, family: family)
        copy.alternates = []
        return copy
    }

    private static let ligatures = ["liga", "clig", "dlig", "hlig", "calt"]

    /// CSS Fonts 4 §6. The OpenType features for the keywords of the `font-variant` longhands.
    private static let tags: [String: [String]] = [
        "common-ligatures": ["liga", "clig"], "discretionary-ligatures": ["dlig"],
        "historical-ligatures": ["hlig"], "contextual": ["calt"], "historical-forms": ["hist"],
        "lining-nums": ["lnum"], "oldstyle-nums": ["onum"], "proportional-nums": ["pnum"],
        "tabular-nums": ["tnum"], "diagonal-fractions": ["frac"], "stacked-fractions": ["afrc"],
        "ordinal": ["ordn"], "slashed-zero": ["zero"], "jis78": ["jp78"], "jis83": ["jp83"],
        "jis90": ["jp90"], "jis04": ["jp04"], "simplified": ["smpl"], "traditional": ["trad"],
        "full-width": ["fwid"], "proportional-width": ["pwid"], "ruby": ["ruby"],
    ]
}
