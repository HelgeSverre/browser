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
            request: FontRequest(family: "sans-serif", size: 10)
        )
    }

    let css: String
    /// The `fontStretch` attribute once a script has set it. Until then the font's own width applies.
    let stretch: String?
    let caps: String
    private let request: FontRequest
    fileprivate let cascade: FontCascade

    /// The font whose metrics place the text.
    var coreText: CTFont { cascade.primary }
    var size: CGFloat { CGFloat(request.size) }
    var weight: Double { request.weight }

    private init(css: String, request: FontRequest, stretch: String? = nil, caps: String = "normal") {
        self.css = css
        self.request = request
        self.stretch = stretch
        self.caps = caps
        var used = request
        if let width = stretch.flatMap({ CSSFontWidth.keywords[$0] }) { used.width = width }
        if caps != "normal" {
            var details = request.details ?? FontDetails()
            details.capitals = caps
            used.details = details
        }
        cascade = systemFontCascade(for: used)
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
        var details: FontDetails?
        if parsed.caps != "normal" {
            details = FontDetails()
            details?.capitals = parsed.caps
        }
        return CanvasFont(
            css: source,
            request: FontRequest(
                family: parsed.family,
                size: parsed.size,
                weight: parsed.weight,
                width: parsed.width,
                style: parsed.style,
                details: details
            ),
            stretch: current.stretch,
            caps: current.caps
        )
    }

    func with(stretch: String?, caps: String) -> CanvasFont {
        CanvasFont(css: css, request: request, stretch: stretch, caps: caps)
    }
}

/// Canvas text is one line. Measuring and drawing shape it with the same attributes.
func canvasTextLine(_ text: String, state: CanvasTextState) -> CTLine {
    let normalized = String(
        text.unicodeScalars.map {
            "\t\n\r\u{C}".unicodeScalars.contains($0) ? " " : Character($0)
        }
    )
    let line = NSMutableAttributedString()
    state.font.cascade.forEachRun(in: normalized) { text, font in
        line.append(attributedText(text, font: font, spacing: state.spacing))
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
