import CSS
import CoreText
import Foundation

/// A loaded font stays paired with its own @font-face rule. System and
/// caller-supplied fonts need not have a CSS descriptor.
package struct LoadedFont {
    package let family: String
    let rule: FontFaceRule?
    package let data: Data

    package init(rule: FontFaceRule, data: Data) {
        self.init(family: rule.family, rule: rule, data: data)
    }

    private init(family: String, rule: FontFaceRule?, data: Data) {
        self.family = family
        self.rule = rule
        self.data = data
    }

    static func sources(_ fonts: [String: [Data]], rules: [FontFaceRule] = []) -> [Self] {
        let families = Dictionary(grouping: rules, by: { $0.family.lowercased() })
        return fonts.flatMap { family, files in
            let matches = families[family.lowercased()] ?? []
            return files.enumerated().map { index, data in
                let rule = matches.indices.contains(index) ? matches[index] : nil
                return Self(family: family, rule: rule, data: data)
            }
        }
    }
}

/// A composite family may use a different face for each character. Keep
/// grapheme clusters intact and coalesce adjacent matches before shaping.
struct FontCascade {
    struct Face {
        let font: CTFont
        let ranges: RangeSet<UInt32>?
        let coverage: CharacterSet

        func covers(_ scalar: Unicode.Scalar) -> Bool {
            (ranges?.contains(scalar.value) ?? true) && coverage.contains(scalar)
        }
    }

    let primary: CTFont
    let spaceKerning = SpaceKerning()
    private let faces: [Face]
    private let fallback: CTFont
    private let ascii: CTFont?

    init(faces: [Face], fallback: CTFont) {
        self.faces = faces
        self.fallback = fallback
        primary = faces.first { $0.covers(" ") }?.font ?? fallback
        // Skip per-cluster lookups for the common case of one full ASCII face.
        if let first = faces.first, (32...126).allSatisfy({ first.covers(Unicode.Scalar($0)) }) {
            ascii = first.font
        } else {
            ascii = nil
        }
    }

    func forEachRun(in text: String, _ body: (String, CTFont) -> Void) {
        guard !faces.isEmpty else { return body(text, fallback) }
        if let ascii, text.utf8.allSatisfy({ (32...126).contains($0) }) {
            return body(text, ascii)
        }
        var start = text.startIndex
        var current: CTFont?
        for index in text.indices {
            let cluster = text[index]
            let font =
                faces.first { face in
                    cluster.unicodeScalars.allSatisfy {
                        $0.properties.isDefaultIgnorableCodePoint || face.covers($0)
                    }
                }?.font ?? fallback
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
