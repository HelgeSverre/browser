import CSS
import CoreText
import Foundation
import Graphics

/// A CSS rule may participate in matching before its file has been requested.
/// Multiple rules can share a single decoded file.
package struct FontSource {
    let family: String
    let rule: FontFaceRule?
    let file: FontFile?
    /// What to request before the face can be used.
    let pending: String?

    /// A local or already loaded face can participate in layout without
    /// discovering any additional resource before the load event.
    package func needsDownload(in viewport: CGSize) -> Bool {
        pending != nil && rule?.media?.matches(viewport: viewport) != false
    }

    package init(rule: FontFaceRule, file: FontFile) {
        self.init(family: rule.family, rule: rule, file: file)
    }

    package init(rule: FontFaceRule, pending: String) {
        family = rule.family
        self.rule = rule
        file = nil
        self.pending = pending
    }

    private init(family: String, rule: FontFaceRule?, file: FontFile) {
        self.family = family
        self.rule = rule
        self.file = file
        pending = nil
    }

    static func sources(_ fonts: [String: [Data]], rules: [FontFaceRule] = []) -> [Self] {
        let families = Dictionary(grouping: rules, by: { $0.family.lowercased() })
        var decoded: [[FontFaceSource]: FontFile] = [:]
        return fonts.flatMap { family, files in
            let matches = families[family.lowercased()] ?? []
            return files.enumerated().map { index, data in
                let rule = matches.indices.contains(index) ? matches[index] : nil
                let file = rule.flatMap { decoded[$0.sources] } ?? FontFile(data)
                if let rule { decoded[rule.sources] = file }
                return Self(family: family, rule: rule, file: file)
            }
        }
    }
}

package final class FontFile {
    struct VariantKey: Hashable, @unchecked Sendable {
        let descriptor: ObjectIdentifier
        let sizeBits: UInt64
        let variations: [String: Double]
        let details: FontDetails?
        let ruleFeatures: [CSSFontSetting]
        let language: String?
        let synthesis: FontSynthesis
        let isReduced: Bool
    }

    /// Resident-memory bound on cached metric snapshots per decoded font file.
    /// Evicted variants remain valid and are simply re-measured on demand.
    static let maxCachedVariants = 32

    package let data: Data
    let descriptors: [CTFontDescriptor]
    /// Whether the data contains a font.
    package var isValid: Bool { !descriptors.isEmpty }
    private let metricsCache = FontTextMetricsLRU<VariantKey>(capacity: FontFile.maxCachedVariants)

    package init(_ data: Data) {
        self.data = data
        descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor] ?? []
    }

    /// CSS Fonts 4 §4.3.3. The installed face with this full name or PostScript name, without its data.
    package init?(localName: String) {
        let faces = [kCTFontNameAttribute, kCTFontDisplayNameAttribute].lazy.compactMap {
            SystemFace.named(localName, attribute: $0)
        }
        guard let face = faces.first else { return nil }
        data = Data()
        descriptors = [face.descriptor]
    }

    func cachedMetrics(for key: VariantKey) -> FontTextMetricsSnapshot? {
        metricsCache.snapshot(for: key)
    }

    func mergeMetrics(_ snapshot: FontTextMetricsSnapshot, for key: VariantKey) {
        metricsCache.merge(snapshot, for: key, font: nil)
    }
}

/// Requests are collected during a pass and handed to the document as a batch.
final class FontDemand {
    var sources = Set<String>()
}

/// A composite family may use a different face for each character. Keep
/// grapheme clusters intact and coalesce adjacent matches before shaping.
package final class FontCascade {
    struct Face {
        enum Source {
            case loaded(StyledFont, CharacterSet)
            case pending(String, FontDemand)
        }

        let source: Source
        let ranges: RangeSet<UInt32>?
        var metrics = FontMetricOverrides()

        var font: StyledFont? {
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
        guard CTFontGetGlyphsForCharacters(primary, &zero, &glyph, 1), glyph != 0 else {
            return Double(CTFontGetSize(primary)) * 0.5
        }
        let advance = CTFontGetAdvancesForGlyphs(primary, .horizontal, &glyph, nil, 1)
        return advance > 0 ? advance : Double(CTFontGetSize(primary)) * 0.5
    }()
    private(set) lazy var xHeight: Double = {
        let height = Double(CTFontGetXHeight(primary))
        return height > 0 ? height : Double(CTFontGetSize(primary)) * 0.5
    }()
    private(set) lazy var capHeight: Double = {
        let height = Double(CTFontGetCapHeight(primary))
        return height > 0 ? height : Double(CTFontGetAscent(primary))
    }()
    private(set) lazy var icAdvance: Double = {
        var water: UniChar = 0x6C34
        var glyph: CGGlyph = 0
        guard CTFontGetGlyphsForCharacters(primary, &water, &glyph, 1), glyph != 0 else {
            return Double(CTFontGetSize(primary))
        }
        let advance = CTFontGetAdvancesForGlyphs(primary, .horizontal, &glyph, nil, 1)
        return advance > 0 ? advance : Double(CTFontGetSize(primary))
    }()
    package let primary: CTFont
    private let primaryMetrics: FontMetricOverrides
    let spaceKerning = SpaceKerning()
    private let faces: [Face]
    private let fallback: StyledFont
    private let ascii: CTFont?
    // Pending faces are immutable within one cascade. ASCII hits can reuse
    // their face choice while still recording demand after every layout pass.
    private var asciiChoices: [Int]?
    /// The font of all text, if there is no choice.
    private let single: CTFont?

    var loadedFonts: [CTFont] {
        var result: [CTFont] = []
        result.reserveCapacity(faces.count * 2)
        for face in faces {
            guard let styled = face.font else { continue }
            result.append(styled.font)
            if let reduced = styled.reduced { result.append(reduced) }
        }
        return result
    }

    init(
        faces: [Face],
        fallback: StyledFont,
        requestedSize: Double? = nil,
        sizeAdjust: CSSFontSizeAdjust? = nil
    ) {
        var faces = faces
        var fallback = fallback
        if let sizeAdjust, let requestedSize, requestedSize > 0, requestedSize.isFinite {
            let targetAspect: Double?
            switch sizeAdjust.value {
            case .number(let n):
                targetAspect = n
            case .fromFont:
                let firstFont = faces.compactMap { $0.font?.font }.first ?? fallback.font
                targetAspect = StyledFont.aspectRatio(of: firstFont, metric: sizeAdjust.metric)
            }
            if let targetAspect {
                faces = faces.map { face in
                    guard case .loaded(let styled, let coverage) = face.source else { return face }
                    let adjusted = styled.adjusted(
                        requestedSize: requestedSize,
                        targetAspect: targetAspect,
                        metric: sizeAdjust.metric
                    )
                    return Face(
                        source: .loaded(adjusted, coverage),
                        ranges: face.ranges,
                        metrics: face.metrics
                    )
                }
                fallback = fallback.adjusted(
                    requestedSize: requestedSize,
                    targetAspect: targetAspect,
                    metric: sizeAdjust.metric
                )
            }
        }
        hasPendingFaces = faces.contains { $0.font == nil }
        self.faces = faces
        self.fallback = fallback
        let first = faces.first { $0.font != nil && $0.covers(" ") }
        primary = (first?.font ?? fallback).font
        primaryMetrics = first?.metrics ?? FontMetricOverrides()
        // Skip per-cluster lookups for the common case of one full ASCII face.
        let overridesEmoji =
            fallback.overridesEmojiPresentation
            || faces.contains { $0.font?.overridesEmojiPresentation == true }
        if let first = faces.isEmpty ? fallback : faces[0].font, first.mixesFonts {
            ascii = nil
        } else if let first = faces.first, (32...126).allSatisfy({ first.covers(Unicode.Scalar($0)) }) {
            ascii = first.font?.font
        } else if faces.isEmpty, overridesEmoji {
            ascii = fallback.font
        } else {
            ascii = nil
        }
        single = faces.isEmpty && !fallback.mixesFonts && !overridesEmoji ? fallback.font : nil
    }

    func metrics(scale: Double) -> FontMetrics {
        if let cachedMetrics, cachedMetrics.scale == scale { return cachedMetrics.metrics }
        let result = FontMetrics(primary, overrides: primaryMetrics, scale: scale)
        cachedMetrics = (scale, result)
        return result
    }

    func metrics(for font: CTFont, scale: Double) -> FontMetrics {
        if font === primary { return metrics(scale: scale) }
        let overrides = faces.first { $0.font?.font === font }?.metrics ?? FontMetricOverrides()
        return FontMetrics(font, overrides: overrides, scale: scale)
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
    private func font(for cluster: Character) -> StyledFont {
        if let code = cluster.asciiValue {
            let index = Int(code)
            if let choice = asciiChoices?[index], choice != .min {
                return resolvedFont(choice, for: cluster)
            }
            let choice = faces.firstIndex { $0.matches(cluster) } ?? -1
            if asciiChoices == nil { asciiChoices = [Int](repeating: .min, count: 128) }
            asciiChoices![index] = choice
            return resolvedFont(choice, for: cluster)
        }
        return resolveFont(for: cluster)
    }

    private func resolveFont(for cluster: Character) -> StyledFont {
        if StyledFont.isEmojiCapableCluster(cluster) {
            let scalars = cluster.unicodeScalars
            let variant = fallback.emojiVariant
            let wantsEmoji =
                scalars.contains("\u{FE0F}") || (!scalars.contains("\u{FE0E}") && variant == .emoji)
            let wantsText =
                scalars.contains("\u{FE0E}") || (!scalars.contains("\u{FE0F}") && variant == .text)
            if wantsEmoji || wantsText {
                if let preferred = faces.first(where: { face in
                    guard let loaded = face.font, face.matches(cluster) else { return false }
                    let isColor = CTFontGetSymbolicTraits(loaded.font).contains(.traitColorGlyphs)
                    return wantsEmoji ? isColor : !isColor
                })?.font {
                    return preferred
                }
            }
        }
        for index in faces.indices {
            guard faces[index].matches(cluster) else { continue }
            return resolvedFont(index, for: cluster)
        }
        return fallback
    }

    private func resolvedFont(_ index: Int, for cluster: Character) -> StyledFont {
        guard index >= 0 else { return fallback }
        switch faces[index].source {
        case .loaded(let font, _): return font
        case .pending(let path, let demand):
            demand.sources.insert(path)
            let following = faces.index(after: index)..<faces.endIndex
            return faces[following].first {
                $0.font != nil && $0.matches(cluster)
            }?.font ?? fallback
        }
    }

    func singleFont(for text: String) -> CTFont? {
        if let single { return single }
        guard let ascii, text.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        return ascii
    }

    /// A synthetic capital with another length than its letter is a run of its own, so that the edges of
    /// runs always correspond to offsets in the text.
    package func forEachRun(in text: String, _ body: (String, CTFont) -> Void) {
        if let font = singleFont(for: text) { return body(text, font) }
        var start = text.startIndex
        var current: CTFont?
        var isAlone = false
        for index in text.indices {
            let (font, changesLength) = font(for: text[index]).font(for: text[index])
            if let current, current !== font || changesLength || isAlone {
                body(String(text[start..<index]), current)
                start = index
            }
            current = font
            isAlone = changesLength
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
