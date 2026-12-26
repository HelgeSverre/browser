import CSS
import CoreText
import Foundation
import Graphics

/// A face with the features of a request, and the font that shows some of its letters as small capitals.
struct StyledFont {
    /// CSS Fonts leaves the size of synthetic small capitals to the browser. Other engines use this ratio.
    private static let capitalScale: CGFloat = 0.7

    private(set) var font: CTFont
    private var reduced: CTFont?
    private var reducesLowercase = false
    private var reducesUppercase = false

    /// Whether the font depends on the character.
    var mixesFonts: Bool { reduced != nil }

    /// Computes the merged OpenType feature map in CSS Fonts 4 §7.2 precedence order:
    /// `@font-face` features → `text-rendering` defaults → `font-kerning`/`font-variant-*`
    /// → `font-feature-settings`.
    static func resolvedFeatures(
        details: FontDetails?,
        ruleFeatures: [CSSFontSetting] = [],
        capitals: [String] = []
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
        var values = Self.resolvedFeatures(
            details: details,
            ruleFeatures: ruleFeatures,
            capitals: available ?? []
        )
        // Core Text applies kerning tables unless the text turns them off.
        if let kerning = values.removeValue(forKey: "kern") { synthesis.disablesKerning = kerning == 0 }

        var font = base
        if !values.isEmpty {
            font = Self.font(base, applying: values)
        } else if isShared, synthesis != FontSynthesis() {
            font = CTFontCreateWithFontDescriptor(CTFontCopyFontDescriptor(base), CTFontGetSize(base), nil)
        }
        if mixesCapitals, let capitals, let tag = capitals.mixed {
            values[tag] = values[tag] ?? 1
            reduced = attach(synthesis, to: Self.font(base, applying: values))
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
        var copy = self
        copy.font = CTFontCreateCopyWithAttributes(font, CGFloat(adjustedSize), nil, nil)
        if let reduced {
            let reducedSize = Double(CTFontGetSize(reduced)) * ratio
            copy.reduced = CTFontCreateCopyWithAttributes(reduced, CGFloat(reducedSize), nil, nil)
        }
        return copy
    }

    /// The font for a character, and whether its capital takes up another number of UTF-16 units.
    func font(for character: Character) -> (font: CTFont, changesLength: Bool) {
        guard let reduced else { return (font, false) }
        let letter = String(character)
        let capital = letter.uppercased()
        let isReduced =
            capital != letter ? reducesLowercase : reducesUppercase && letter.lowercased() != letter
        return isReduced ? (reduced, capital.utf16.count != letter.utf16.count) : (font, false)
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
