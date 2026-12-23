import CSS
import CoreText
import Foundation
import Graphics
import JavaScript
import Layout

/// The font and text attributes of a canvas drawing state.
struct CanvasTextState {
    private(set) var font = CanvasFont.default
    var align = "start"
    var baseline = "alphabetic"
    var direction = "inherit"
    var kerning = "auto"
    var rendering = "auto"
    var letterSpacing = "0px"
    var wordSpacing = "0px"
    /// The two spacing attributes in pixels, resolved when text is measured or drawn.
    private(set) var spacing = TextSpacing()

    var stretch: String {
        get { font.stretch ?? "normal" }
        set { font = font.with(stretch: newValue, caps: font.caps) }
    }
    var caps: String {
        get { font.caps }
        set { font = font.with(stretch: font.stretch, caps: newValue) }
    }

    /// Speed is preferred over kerning and optional ligatures unless kerning is requested.
    fileprivate var usesKerning: Bool {
        kerning == "normal" || kerning == "auto" && rendering != "optimizeSpeed"
    }

    mutating func setFont(_ css: String) {
        if let parsed = CanvasFont.parse(css, inheriting: font) { font = parsed }
    }

    mutating func resolveSpacing(relativeTo source: () -> CanvasFontStyleSource) {
        guard letterSpacing != "0px" || wordSpacing != "0px" else {
            spacing = TextSpacing()
            return
        }
        let lengths = source().lengths(fontSize: Double(font.size))
        func pixels(_ value: String) -> Double { CSSSpecifiedLength(value)?.resolve(in: lengths) ?? 0 }
        spacing = TextSpacing(letter: pixels(letterSpacing), word: pixels(wordSpacing))
    }
}

struct CanvasFont {
    static var `default`: CanvasFont {
        CanvasFont(
            css: "10px sans-serif",
            request: Request(family: "sans-serif", size: 10, weight: CSSFontWeight.normal)
        )
    }

    private struct Request {
        var family: String
        var size: Double
        var weight: Double
        var width = CSSFontWidth.normal
        var italic = false
    }

    let css: String
    let coreText: CTFont
    /// The `fontStretch` attribute once a script has set it. Until then the font's own width applies.
    let stretch: String?
    let caps: String
    /// Draws letters that `coreText` has no small capitals for.
    fileprivate let synthesis: CanvasCapsSynthesis?
    private let request: Request

    var size: CGFloat { CGFloat(request.size) }
    var weight: Double { request.weight }

    private init(css: String, request: Request, stretch: String? = nil, caps: String = "normal") {
        self.css = css
        self.request = request
        self.stretch = stretch
        self.caps = caps
        let font = resolvedSystemFont(
            family: request.family,
            size: request.size,
            weight: request.weight,
            width: stretch.flatMap { CSSFontWidth.keywords[$0] } ?? request.width,
            italic: request.italic
        )
        (coreText, synthesis) = CanvasCapsSynthesis.resolve(caps, for: font)
    }

    static func parse(_ css: String, inheriting current: CanvasFont) -> CanvasFont? {
        let source = css.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let parsed = CSSFontShorthand.parse(
                source,
                inheritedSize: current.request.size,
                inheritedWeight: current.weight
            )
        else { return nil }
        return CanvasFont(
            css: source,
            request: Request(
                family: parsed.family,
                size: parsed.size,
                weight: parsed.weight,
                width: parsed.width,
                italic: parsed.italic
            ),
            stretch: current.stretch,
            caps: current.caps
        )
    }

    func with(stretch: String?, caps: String) -> CanvasFont {
        CanvasFont(css: css, request: request, stretch: stretch, caps: caps)
    }
}

/// Capitals from a reduced font, for fonts without the glyphs that `font-variant-caps` selects.
struct CanvasCapsSynthesis {
    /// CSS Fonts leaves the size to the browser. This is the ratio other engines use.
    private static let scale: CGFloat = 0.7

    private let font: CTFont
    private let replacesLowercase: Bool
    private let replacesUppercase: Bool

    /// An OpenType feature and the Apple Advanced Typography settings that mean the same.
    private struct Feature {
        let tag: String
        let settings: [(type: Int, selector: Int)]

        static let smallCaps = Feature(
            tag: "smcp",
            settings: [(kLowerCaseType, kLowerCaseSmallCapsSelector), (kLetterCaseType, kSmallCapsSelector)]
        )
        static let capsToSmallCaps = Feature(
            tag: "c2sc",
            settings: [(kUpperCaseType, kUpperCaseSmallCapsSelector)]
        )
        static let petiteCaps = Feature(
            tag: "pcap",
            settings: [(kLowerCaseType, kLowerCasePetiteCapsSelector)]
        )
        static let capsToPetiteCaps = Feature(
            tag: "c2pc",
            settings: [(kUpperCaseType, kUpperCasePetiteCapsSelector)]
        )
        static let unicase = Feature(tag: "unic", settings: [])
        static let titlingCaps = Feature(
            tag: "titl",
            settings: [(kStyleOptionsType, kTitlingCapsSelector)]
        )

        /// The setting that selects this feature, or nil when the font lacks it.
        func setting(in font: CTFont) -> [CFString: Any]? {
            for type in CTFontCopyFeatures(font) as? [[CFString: Any]] ?? [] {
                let identifier = type[kCTFontFeatureTypeIdentifierKey] as? Int
                for selector in type[kCTFontFeatureTypeSelectorsKey] as? [[CFString: Any]] ?? [] {
                    if selector[kCTFontOpenTypeFeatureTag] as? String == tag,
                        selector[kCTFontOpenTypeFeatureValue] as? Int == 1
                    {
                        return [kCTFontOpenTypeFeatureTag: tag, kCTFontOpenTypeFeatureValue: 1]
                    }
                    let value = selector[kCTFontFeatureSelectorIdentifierKey] as? Int
                    if let match = settings.first(where: { $0.type == identifier && $0.selector == value }) {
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

    /// CSS Fonts 4 §7.6: petite capitals fall back to small ones, and those are synthesized.
    fileprivate static func resolve(_ caps: String, for font: CTFont) -> (CTFont, CanvasCapsSynthesis?) {
        func variant(with features: [Feature]) -> CTFont? {
            let settings = features.compactMap { $0.setting(in: font) }
            guard settings.count == features.count else { return nil }
            let descriptor = CTFontDescriptorCreateWithAttributes(
                [kCTFontFeatureSettingsAttribute: settings] as CFDictionary
            )
            return CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
        }
        func synthesis(lowercase: Bool, uppercase: Bool) -> CanvasCapsSynthesis {
            CanvasCapsSynthesis(
                font: CTFontCreateCopyWithAttributes(font, CTFontGetSize(font) * scale, nil, nil),
                replacesLowercase: lowercase,
                replacesUppercase: uppercase
            )
        }
        let selected: CTFont?
        let fallback: CanvasCapsSynthesis?
        switch caps {
        case "small-caps", "petite-caps":
            selected =
                (caps == "petite-caps" ? variant(with: [.petiteCaps]) : nil) ?? variant(with: [.smallCaps])
            fallback = selected == nil ? synthesis(lowercase: true, uppercase: false) : nil
        case "all-small-caps", "all-petite-caps":
            selected =
                (caps == "all-petite-caps" ? variant(with: [.petiteCaps, .capsToPetiteCaps]) : nil)
                ?? variant(with: [.smallCaps, .capsToSmallCaps])
            fallback = selected == nil ? synthesis(lowercase: true, uppercase: true) : nil
        case "unicase":
            selected = variant(with: [.unicase])
            fallback = selected == nil ? synthesis(lowercase: false, uppercase: true) : nil
        case "titling-caps":
            selected = variant(with: [.titlingCaps])
            fallback = nil
        default:
            selected = nil
            fallback = nil
        }
        return (selected ?? font, fallback)
    }

    /// Splits text into runs of the original font and of capitals in the reduced font.
    fileprivate func runs(of text: String, in original: CTFont) -> [(text: String, font: CTFont)] {
        var runs: [(text: String, isReduced: Bool)] = []
        for character in text {
            let letter = String(character)
            let isLowercase = letter.uppercased() != letter
            let isReduced =
                isLowercase ? replacesLowercase : replacesUppercase && letter.lowercased() != letter
            let output = isReduced ? letter.uppercased() : letter
            if let last = runs.last, last.isReduced == isReduced {
                runs[runs.count - 1].text += output
            } else {
                runs.append((output, isReduced))
            }
        }
        return runs.map { ($0.text, $0.isReduced ? font : original) }
    }
}

/// Canvas text is one line. Measuring and drawing shape it with the same attributes.
func canvasTextLine(_ text: String, state: CanvasTextState) -> CTLine {
    let normalized = String(
        text.unicodeScalars.map {
            "\t\n\r\u{C}".unicodeScalars.contains($0) ? " " : Character($0)
        }
    )
    let font = state.font.coreText
    let line = NSMutableAttributedString()
    for run in state.font.synthesis?.runs(of: normalized, in: font) ?? [(normalized, font)] {
        line.append(attributedText(run.text, font: run.font, spacing: state.spacing))
    }
    let range = NSRange(location: 0, length: line.length)
    if !state.usesKerning {
        line.addAttribute(NSAttributedString.Key(kCTKernAttributeName as String), value: 0, range: range)
    }
    if state.rendering == "optimizeSpeed" {
        line.addAttribute(NSAttributedString.Key(kCTLigatureAttributeName as String), value: 0, range: range)
    }
    return CTLineCreateWithAttributedString(line)
}

extension CanvasRealm {
    static func installTextProperties<Context: CanvasContext>(
        for _: Context.Type,
        on context: JSHostInterface,
        realm: CanvasRealm
    ) {
        let keywords: [(String, WritableKeyPath<CanvasDrawingState, String>, Set<String>)] = [
            ("fontKerning", \.text.kerning, ["auto", "normal", "none"]),
            ("fontStretch", \.text.stretch, Set(CSSFontWidth.keywords.keys)),
            (
                "fontVariantCaps", \.text.caps,
                [
                    "normal", "small-caps", "all-small-caps", "petite-caps", "all-petite-caps", "unicase",
                    "titling-caps",
                ]
            ),
            (
                "textRendering", \.text.rendering,
                ["auto", "optimizeSpeed", "optimizeLegibility", "geometricPrecision"]
            ),
        ]
        for (name, property, values) in keywords {
            installKeyword(
                name,
                property,
                allowing: values,
                for: Context.self,
                on: context,
                realm: realm
            )
        }
        let spacings: [(String, WritableKeyPath<CanvasDrawingState, String>)] = [
            ("letterSpacing", \.text.letterSpacing), ("wordSpacing", \.text.wordSpacing),
        ]
        for (name, property) in spacings {
            context.accessor(
                name,
                get: { .string(try Context.from($0).state[keyPath: property]) },
                set: { [weak realm] receiver, value in
                    guard let realm else { return }
                    let target = try Context.from(receiver)
                    if let length = CSSSpecifiedLength(try realm.context.string(value)) {
                        target.state[keyPath: property] = length.serialized
                    }
                }
            )
        }
    }
}
