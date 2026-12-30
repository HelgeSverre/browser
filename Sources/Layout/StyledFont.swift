import CSS
import CoreText
import Foundation
import Graphics

/// A face with the features of a request, and the font that shows some of its letters as small capitals.
struct StyledFont {
    /// CSS Fonts leaves the size of synthetic small capitals to the browser. Other engines use this ratio.
    private static let capitalScale: CGFloat = 0.7
    /// CSS Fonts 4 §6.5 fallback scale and baseline shifts for synthesized `sub` / `super` glyphs.
    private static let positionScale: CGFloat = 0.6
    private static let superBaselineRatio: CGFloat = 0.4
    private static let subBaselineRatio: CGFloat = -0.2

    private(set) var font: CTFont
    private(set) var reduced: CTFont?
    private var reducesLowercase = false
    private var reducesUppercase = false
    let emojiVariant: FontEmojiVariant

    /// Whether the font depends on the character (for synthetic capitals).
    var mixesFonts: Bool { reduced != nil }
    /// Whether non-ASCII clusters need `font-variant-emoji` presentation selection.
    var overridesEmojiPresentation: Bool { emojiVariant == .text || emojiVariant == .emoji }

    /// Computes the merged OpenType feature map in CSS Fonts 4 §7.2 precedence order:
    /// `@font-face` features → `text-rendering` defaults → `font-kerning`/`font-variant-*`
    /// → `font-feature-settings`.
    static func resolvedFeatures(
        details: FontDetails?,
        ruleFeatures: [CSSFontSetting] = [],
        capitals: [String] = [],
        position: String? = nil
    ) -> [String: Int] {
        var values: [String: Int] = [:]
        // OpenType feature values are 32-bit integers.
        func add(_ settings: [CSSFontSetting]) {
            for setting in settings { values[setting.tag] = Int(min(setting.value, Double(Int32.max))) }
        }
        add(ruleFeatures)
        add(details?.renderingDefaults ?? [])
        add(details?.variants ?? [])
        for tag in capitals { values[tag] = 1 }
        if let position { values[position] = 1 }
        add(details?.features ?? [])
        return values
    }

    /// Applies features in the order of CSS Fonts 4 §7.2: the ones of the `@font-face` rule, then the ones
    /// of the element. The `base` font must not have another owner unless it is shared.
    init(
        _ base: CTFont,
        details: FontDetails?,
        ruleFeatures: [CSSFontSetting] = [],
        synthesis: FontSynthesis,
        isShared: Bool = false
    ) {
        self.emojiVariant = details?.emojiVariant ?? .normal
        guard details != nil || !ruleFeatures.isEmpty || synthesis != FontSynthesis() else {
            font = base
            return
        }
        var synthesis = synthesis
        let capitals = details.flatMap { Capitals.all[$0.capitals] }
        let available = capitals.flatMap { capitals in
            capitals.features.first { $0.allSatisfy { FontFeature.setting($0, in: base) != nil } }
        }
        // A font without unicase letters can have small capitals to mix in.
        let mixesCapitals =
            available == nil && capitals?.mixed.map { FontFeature.setting($0, in: base) != nil } == true

        let positionVariant = details?.positionVariant ?? .normal
        let positionTag: String? =
            switch positionVariant {
            case .normal: nil
            case .sub: "subs"
            case .super: "sups"
            }
        let hasNativePosition = positionTag.map { FontFeature.setting($0, in: base) != nil } ?? false
        let synthesizesPosition =
            positionVariant != .normal && !hasNativePosition && (details?.synthesizesPosition ?? true)

        var values = Self.resolvedFeatures(
            details: details,
            ruleFeatures: ruleFeatures,
            capitals: available ?? [],
            position: hasNativePosition ? positionTag : nil
        )
        // Core Text applies kerning tables unless the text turns them off.
        if let kerning = values.removeValue(forKey: "kern") { synthesis.disablesKerning = kerning == 0 }

        var font = base
        if !values.isEmpty {
            font = Self.font(base, applying: values)
        } else if isShared, synthesis != FontSynthesis() || synthesizesPosition {
            font = CTFontCreateWithFontDescriptor(CTFontCopyFontDescriptor(base), CTFontGetSize(base), nil)
        }

        if synthesizesPosition {
            let baseSize = CTFontGetSize(font)
            let scaledSize = max(0.01, baseSize * Self.positionScale)
            synthesis.positionScale = Self.positionScale
            synthesis.baselineOffset =
                (positionVariant == .super ? Self.superBaselineRatio : Self.subBaselineRatio) * baseSize
            if synthesis.boldness != 0 { synthesis.boldness = FontSynthesis.boldness(size: scaledSize) }
            font = CTFontCreateCopyWithAttributes(font, scaledSize, nil, nil)
        }

        if mixesCapitals, let capitals, let tag = capitals.mixed {
            values[tag] = values[tag] ?? 1
            let mixedBase =
                synthesizesPosition
                ? CTFontCreateCopyWithAttributes(
                    Self.font(base, applying: values),
                    CTFontGetSize(font),
                    nil,
                    nil
                )
                : Self.font(base, applying: values)
            reduced = attach(synthesis, to: mixedBase)
            reducesUppercase = true
        } else if let capitals, available == nil, details?.synthesizesCapitals == true,
            capitals.reducesLowercase || capitals.reducesUppercase
        {
            let size = CTFontGetSize(font) * Self.capitalScale
            var reduction = synthesis
            reduction.capitalScale = Self.capitalScale
            if synthesis.boldness != 0 { reduction.boldness = FontSynthesis.boldness(size: size) }
            reduced = attach(reduction, to: CTFontCreateCopyWithAttributes(font, size, nil, nil))
            reducesLowercase = capitals.reducesLowercase
            reducesUppercase = capitals.reducesUppercase
        }
        self.font = attach(synthesis, to: font)
    }

    private static func font(_ base: CTFont, applying features: [String: Int]) -> CTFont {
        let settings = features.sorted { $0.key < $1.key }.map { tag, value in
            FontFeature.setting(tag, value: value, in: base)
        }
        let descriptor = CTFontDescriptorCreateWithAttributes(
            [kCTFontFeatureSettingsAttribute: settings] as CFDictionary
        )
        return CTFontCreateCopyWithAttributes(base, 0, nil, descriptor)
    }

    /// Computes the CSS Fonts 5 §5.5 metric aspect ratio (`metric / fontSize`) of `font`.
    static func aspectRatio(of font: CTFont, metric: CSSFontSizeAdjust.Metric) -> Double? {
        let size = Double(CTFontGetSize(font))
        guard size > 0, size.isFinite else { return nil }
        let value: Double
        switch metric {
        case .exHeight:
            value = Double(CTFontGetXHeight(font))
        case .capHeight:
            value = Double(CTFontGetCapHeight(font))
        case .chWidth:
            var zero: UniChar = 48  // '0'
            var glyph: CGGlyph = 0
            guard CTFontGetGlyphsForCharacters(font, &zero, &glyph, 1), glyph != 0 else {
                return 0.5
            }
            value = CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1)
        case .icWidth:
            var water: UniChar = 0x6C34  // '水'
            var glyph: CGGlyph = 0
            guard CTFontGetGlyphsForCharacters(font, &water, &glyph, 1), glyph != 0 else {
                return 1.0
            }
            value = CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1)
        case .icHeight:
            var water: UniChar = 0x6C34  // '水'
            var glyph: CGGlyph = 0
            guard CTFontGetGlyphsForCharacters(font, &water, &glyph, 1), glyph != 0 else {
                return 1.0
            }
            var rect = CGRect.zero
            CTFontGetBoundingRectsForGlyphs(font, .vertical, &glyph, &rect, 1)
            value =
                rect.height > 0 ? rect.height : CTFontGetAdvancesForGlyphs(font, .vertical, &glyph, nil, 1)
        }
        guard value > 0, value.isFinite else { return nil }
        let ratio = value / size
        return ratio > 0 && ratio.isFinite ? ratio : nil
    }

    /// Scales this font so its `metric` aspect matches `targetAspect` at `requestedSize`.
    /// Leaves the font unscaled when `fontAspect <= 0`, `requestedSize <= 0`, or non-finite.
    func adjusted(
        requestedSize: Double,
        targetAspect: Double,
        metric: CSSFontSizeAdjust.Metric
    ) -> StyledFont {
        let baseSize = Double(CTFontGetSize(font))
        guard requestedSize > 0, requestedSize.isFinite, baseSize > 0, baseSize.isFinite,
            targetAspect >= 0, targetAspect.isFinite
        else { return self }
        let adjustedSize: Double
        if targetAspect == 0 {
            // Core Text treats size 0 as "keep current size", so match FontRequest's floor.
            adjustedSize = 0.01
        } else {
            guard let fontAspect = Self.aspectRatio(of: font, metric: metric), fontAspect > 0 else {
                return self
            }
            adjustedSize = requestedSize * (targetAspect / fontAspect)
        }
        guard adjustedSize > 0, adjustedSize.isFinite, abs(adjustedSize - baseSize) > 1e-4 else {
            return self
        }
        let ratio = adjustedSize / baseSize
        func copyFont(_ original: CTFont, newSize: CGFloat) -> CTFont {
            let copied = CTFontCreateCopyWithAttributes(original, newSize, nil, nil)
            guard var synth = fontSynthesis(of: original) else { return copied }
            if synth.baselineOffset != 0 { synth.baselineOffset *= CGFloat(ratio) }
            if synth.boldness != 0 { synth.boldness = FontSynthesis.boldness(size: newSize) }
            return attach(synth, to: copied)
        }
        var copy = self
        copy.font = copyFont(font, newSize: CGFloat(adjustedSize))
        if let reduced {
            let reducedSize = Double(CTFontGetSize(reduced)) * ratio
            copy.reduced = copyFont(reduced, newSize: CGFloat(reducedSize))
        }
        return copy
    }

    /// The font for a character, and whether its capital takes up another number of UTF-16 units.
    func font(for character: Character) -> (font: CTFont, changesLength: Bool) {
        if let presentation = emojiPresentationFont(for: character) {
            return (presentation, false)
        }
        guard let reduced else { return (font, false) }
        let letter = String(character)
        let capital = letter.uppercased()
        let isReduced =
            capital != letter ? reducesLowercase : reducesUppercase && letter.lowercased() != letter
        return isReduced ? (reduced, capital.utf16.count != letter.utf16.count) : (font, false)
    }

    /// CSS Fonts 4 §6.11: resolves `font-variant-emoji` (`text` | `emoji`) presentation
    /// for emoji-capable clusters, respecting explicit U+FE0E (text) and U+FE0F (emoji) selectors.
    func emojiPresentationFont(for character: Character) -> CTFont? {
        guard overridesEmojiPresentation else { return nil }
        let scalars = character.unicodeScalars
        let hasTextVS = scalars.contains("\u{FE0E}")
        let hasEmojiVS = scalars.contains("\u{FE0F}")
        // Explicit Unicode variation selectors always take precedence over `font-variant-emoji`.
        guard !hasTextVS && !hasEmojiVS else { return nil }
        guard Self.isEmojiCapableCluster(character) else { return nil }

        let preferEmoji = emojiVariant == .emoji
        let baseIsColor = CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        let size = CTFontGetSize(font)

        if preferEmoji {
            if baseIsColor { return nil }
            let baseString = String(character) + "\u{FE0F}"
            let candidate = CTFontCreateForString(
                font,
                baseString as CFString,
                CFRange(location: 0, length: baseString.utf16.count)
            )
            if CTFontGetSymbolicTraits(candidate).contains(.traitColorGlyphs) {
                return Self.copyWithSynthesis(from: font, onto: candidate)
            }
            let emojiFont = CTFontCreateWithName("Apple Color Emoji" as CFString, size, nil)
            if Self.fontCoversBaseScalars(emojiFont, cluster: character) {
                return Self.copyWithSynthesis(from: font, onto: emojiFont)
            }
            return nil
        } else {
            // `font-variant-emoji: text`: prefer a non-color monochrome face.
            if !baseIsColor && Self.fontCoversBaseScalars(font, cluster: character) {
                return nil
            }
            let probeBase = baseIsColor ? CTFontCreateWithName("Helvetica" as CFString, size, nil) : font
            let probeString = String(character) + "\u{FE0E}"
            let candidate = CTFontCreateForString(
                probeBase,
                probeString as CFString,
                CFRange(location: 0, length: probeString.utf16.count)
            )
            if !CTFontGetSymbolicTraits(candidate).contains(.traitColorGlyphs),
                Self.fontCoversBaseScalars(candidate, cluster: character)
            {
                return Self.copyWithSynthesis(from: font, onto: candidate)
            }
            for fallbackName in ["Apple Symbols", "Zapf Dingbats", "Menlo", "Hiragino Sans", "Symbol"] {
                let fallbackFont = CTFontCreateWithName(fallbackName as CFString, size, nil)
                if !CTFontGetSymbolicTraits(fallbackFont).contains(.traitColorGlyphs),
                    Self.fontCoversBaseScalars(fallbackFont, cluster: character)
                {
                    return Self.copyWithSynthesis(from: font, onto: fallbackFont)
                }
            }
            return nil
        }
    }

    static func isEmojiCapableCluster(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        if scalars.contains("\u{20E3}") { return true }
        return scalars.contains { $0.value >= 0x80 && $0.properties.isEmoji }
    }

    private static func fontCoversBaseScalars(_ font: CTFont, cluster: Character) -> Bool {
        let baseScalars = cluster.unicodeScalars.filter {
            $0 != "\u{FE0E}" && $0 != "\u{FE0F}" && !$0.properties.isDefaultIgnorableCodePoint
        }
        guard !baseScalars.isEmpty else { return false }
        var units: [UniChar] = []
        for scalar in baseScalars {
            units.append(contentsOf: scalar.utf16)
        }
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        guard CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) else { return false }
        return glyphs[0] != 0
    }

    private static func copyWithSynthesis(from source: CTFont, onto target: CTFont) -> CTFont {
        guard let synth = fontSynthesis(of: source), synth != FontSynthesis() else { return target }
        let copy = CTFontCreateWithFontDescriptor(
            CTFontCopyFontDescriptor(target),
            CTFontGetSize(target),
            nil
        )
        return attach(synth, to: copy)
    }
}

/// CSS Fonts 4 §6.6. How a value of `font-variant-caps` selects capitals.
private struct Capitals {
    /// Sets of features, from the best match to the last resort. A set applies if the font has all of it.
    let features: [[String]]
    /// The feature that stands in for missing ones, for uppercase letters only.
    var mixed: String?
    /// The letters that a font without the features shows as reduced capitals.
    var reducesLowercase = false
    var reducesUppercase = false

    static let all: [String: Capitals] = [
        "small-caps": Capitals(features: [["smcp"]], reducesLowercase: true),
        "petite-caps": Capitals(features: [["pcap"], ["smcp"]], reducesLowercase: true),
        "all-small-caps": Capitals(
            features: [["smcp", "c2sc"]],
            reducesLowercase: true,
            reducesUppercase: true
        ),
        "all-petite-caps": Capitals(
            features: [["pcap", "c2pc"], ["smcp", "c2sc"]],
            reducesLowercase: true,
            reducesUppercase: true
        ),
        "unicase": Capitals(features: [["unic"]], mixed: "c2sc", reducesUppercase: true),
        "titling-caps": Capitals(features: [["titl"]]),
    ]
}

private enum FontFeature {
    /// The Apple Advanced Typography settings that select capitals like an OpenType feature. Core Text
    /// translates the other features itself.
    private static let alternatives: [String: [(type: Int, selector: Int)]] = [
        "smcp": [(kLowerCaseType, kLowerCaseSmallCapsSelector), (kLetterCaseType, kSmallCapsSelector)],
        "c2sc": [(kUpperCaseType, kUpperCaseSmallCapsSelector)],
        "pcap": [(kLowerCaseType, kLowerCasePetiteCapsSelector)],
        "c2pc": [(kUpperCaseType, kUpperCasePetiteCapsSelector)],
        "titl": [(kStyleOptionsType, kTitlingCapsSelector)],
        "subs": [(kVerticalPositionType, kInferiorsSelector)],
        "sups": [(kVerticalPositionType, kSuperiorsSelector)],
    ]

    static func setting(_ tag: String, value: Int, in font: CTFont) -> [CFString: Any] {
        if value != 0, alternatives[tag] != nil, let setting = setting(tag, in: font) { return setting }
        return [kCTFontOpenTypeFeatureTag: tag, kCTFontOpenTypeFeatureValue: value]
    }

    /// The setting that turns a feature on, or nil if the font lacks it.
    static func setting(_ tag: String, in font: CTFont) -> [CFString: Any]? {
        let alternatives = alternatives[tag] ?? []
        for type in CTFontCopyFeatures(font) as? [[CFString: Any]] ?? [] {
            let identifier = type[kCTFontFeatureTypeIdentifierKey] as? Int
            for selector in type[kCTFontFeatureTypeSelectorsKey] as? [[CFString: Any]] ?? [] {
                if selector[kCTFontOpenTypeFeatureTag] as? String == tag,
                    selector[kCTFontOpenTypeFeatureValue] as? Int == 1
                {
                    return [kCTFontOpenTypeFeatureTag: tag, kCTFontOpenTypeFeatureValue: 1]
                }
                let value = selector[kCTFontFeatureSelectorIdentifierKey] as? Int
                if let match = alternatives.first(where: { $0.type == identifier && $0.selector == value }) {
                    return [
                        kCTFontFeatureTypeIdentifierKey: match.type,
                        kCTFontFeatureSelectorIdentifierKey: match.selector,
                    ]
                }
            }
        }
        return nil
    }
}
