import CSS
import CoreText
import Foundation

/// A CSS rule may participate in matching before its file has been requested.
/// Multiple rules can share a single decoded file.
package struct FontSource {
    let family: String
    let rule: FontFaceRule?
    let file: FontFile?

    package init(rule: FontFaceRule, file: FontFile?) {
        family = rule.family
        self.rule = rule
        self.file = file
    }

    private init(family: String, rule: FontFaceRule?, file: FontFile) {
        self.family = family
        self.rule = rule
        self.file = file
    }

    static func sources(_ fonts: [String: [Data]], rules: [FontFaceRule] = []) -> [Self] {
        let families = Dictionary(grouping: rules, by: { $0.family.lowercased() })
        var decoded: [String: FontFile] = [:]
        return fonts.flatMap { family, files in
            let matches = families[family.lowercased()] ?? []
            return files.enumerated().map { index, data in
                let rule = matches.indices.contains(index) ? matches[index] : nil
                let file = rule.flatMap { decoded[$0.source] } ?? FontFile(data)
                if let rule { decoded[rule.source] = file }
                return Self(family: family, rule: rule, file: file)
            }
        }
    }
}

package final class FontFile {
    package let data: Data
    let descriptors: [CTFontDescriptor]
    /// Whether the data contains a font.
    package var isValid: Bool { !descriptors.isEmpty }

    package init(_ data: Data) {
        self.data = data
        descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor] ?? []
    }
}

/// Requests are collected during a pass and handed to the document as a batch.
final class FontDemand {
    var sources = Set<String>()
}

/// A composite family may use a different face for each character. Keep
/// grapheme clusters intact and coalesce adjacent matches before shaping.
final class FontCascade {
    struct Face {
        enum Source {
            case loaded(CTFont, CharacterSet)
            case pending(String, FontDemand)
        }

        let source: Source
        let ranges: RangeSet<UInt32>?
        var metrics = FontMetricOverrides()

        var font: CTFont? {
            guard case .loaded(let font, _) = source else { return nil }
            return font
        }

        func covers(_ scalar: Unicode.Scalar) -> Bool {
            guard ranges?.contains(scalar.value) ?? true else { return false }
            if case .loaded(_, let coverage) = source { return coverage.contains(scalar) }
            return true
        }

        func matches(_ cluster: Character) -> Bool {
            cluster.unicodeScalars.allSatisfy {
                $0.properties.isDefaultIgnorableCodePoint || covers($0)
            }
        }
    }

    let hasPendingFaces: Bool
    private var checkedASCII: UInt128 = 0
    private var cachedMetrics: (scale: Double, metrics: FontMetrics)?
    private(set) lazy var zeroAdvance: Double = {
        var zero: UniChar = 48
        var glyph: CGGlyph = 0
        CTFontGetGlyphsForCharacters(primary, &zero, &glyph, 1)
        return CTFontGetAdvancesForGlyphs(primary, .horizontal, &glyph, nil, 1)
    }()
    let primary: CTFont
    private let primaryMetrics: FontMetricOverrides
    let spaceKerning = SpaceKerning()
    private let faces: [Face]
    private let fallback: CTFont
    private let ascii: CTFont?

    init(faces: [Face], fallback: CTFont) {
        hasPendingFaces = faces.contains { $0.font == nil }
        self.faces = faces
        self.fallback = fallback
        let first = faces.first { $0.font != nil && $0.covers(" ") }
        primary = first?.font ?? fallback
        primaryMetrics = first?.metrics ?? FontMetricOverrides()
        // Skip per-cluster lookups for the common case of one full ASCII face.
        if let first = faces.first, (32...126).allSatisfy({ first.covers(Unicode.Scalar($0)) }) {
            ascii = first.font
        } else {
            ascii = nil
        }
    }

    func metrics(scale: Double) -> FontMetrics {
        if let cachedMetrics, cachedMetrics.scale == scale { return cachedMetrics.metrics }
        let result = FontMetrics(primary, overrides: primaryMetrics, scale: scale)
        cachedMetrics = (scale, result)
        return result
    }

    /// The initial discovery pass needs only one lookup per distinct ASCII
    /// character in a cascade. Replacing a file creates a fresh cascade.
    func requestFonts(in text: String) {
        guard hasPendingFaces else { return }
        for cluster in text {
            if let code = cluster.asciiValue {
                let mask = UInt128(1) << code
                if checkedASCII & mask != 0 { continue }
                checkedASCII |= mask
            }
            _ = font(for: cluster)
        }
    }

    /// A possible match suspends the search until its cmap is known. While
    /// waiting, use an already available face without starting other requests.
    private func font(for cluster: Character) -> CTFont {
        guard let match = faces.first(where: { $0.matches(cluster) }) else { return fallback }
        switch match.source {
        case .loaded(let font, _): return font
        case .pending(let path, let demand):
            demand.sources.insert(path)
            return faces.first { $0.font != nil && $0.matches(cluster) }?.font ?? fallback
        }
    }

    func singleFont(for text: String) -> CTFont? {
        if faces.isEmpty { return fallback }
        guard let ascii, text.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        return ascii
    }

    func forEachRun(in text: String, _ body: (String, CTFont) -> Void) {
        if let font = singleFont(for: text) { return body(text, font) }
        var start = text.startIndex
        var current: CTFont?
        for index in text.indices {
            let font = font(for: text[index])
            if let current, current !== font {
                body(String(text[start..<index]), current)
                start = index
            }
            current = font
        }
        if let current { body(start == text.startIndex ? text : String(text[start...]), current) }
    }
}

/// Boxes sharing a resolved cascade reuse untracked pair adjustments. Store two
/// values per ASCII character and leave other clusters to the text width cache.
final class SpaceKerning {
    enum Side: Int { case before, after }
    private lazy var adjustments = [Double](repeating: .nan, count: 128 * 2)

    func adjustment(_ character: Character, side: Side, width: (String) -> Double) -> Double {
        let index = character.asciiValue.map { Int($0) * 2 + side.rawValue }
        if let index {
            let cached = adjustments[index]
            if !cached.isNaN { return cached }
        }
        let pair = side == .before ? "\(character) " : " \(character)"
        let value = width(pair) - width(String(character)) - width(" ")
        if let index { adjustments[index] = value }
        return value
    }
}
