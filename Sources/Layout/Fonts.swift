import AppKit
import CSS
import CoreText
import Foundation

/// Resolves a CSS font request against the same system-family and face-matching
/// rules used by layout. Page `@font-face` data remains owned by its FontBook.
package func resolvedSystemFont(
    family: String,
    size: Double,
    weight: Double,
    width: Double,
    italic: Bool
) -> CTFont {
    FontBook(sources: [], viewportWidth: 0)
        .cascade(family: family, size: size, weight: weight, width: width, italic: italic)
        .primary
}

/// The font resolver used by layout. It keeps page fonts private to the page's
/// `FontBook` instance and delegates glyph selection and shaping to CoreText.
///
/// `fonts` is keyed by the CSS `font-family` name. A key can have several faces,
/// for example normal, italic, and different weights. The resolver preserves
/// CSS's ordered family fallback: it tries every requested family before using a
/// platform generic family.
final class FontBook {
    private static let systemCache = SystemFontCache()
    private static let minimumPointSize = 0.1
    private static let weightAxisTag: UInt32 = 0x7767_6874  // OpenType 'wght'
    private static let widthAxisTag: UInt32 = 0x7764_7468  // OpenType 'wdth'
    private static let italicMismatchPenalty: CGFloat = 100
    fileprivate static let systemFamilies: Set<String> = [
        "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif",
    ]
    fileprivate static let genericFamilies: [String: String] = [
        "serif": "Times",
        "ui-serif": "Times",
        "sans-serif": "Helvetica",
        "monospace": "Menlo",
        "ui-monospace": "Menlo",
        "cursive": "Apple Chancery",
        "fantasy": "Papyrus",
        "emoji": "Apple Color Emoji",
    ]
    private static let weightStops: [(Double, CGFloat)] = [
        (100, -0.6), (200, -0.4), (300, -0.23), (400, 0),
        (500, 0.2), (600, 0.3), (700, 0.4), (800, 0.6), (900, 0.8),
    ]

    private struct FontKey: Hashable {
        let family: String
        let size: Double
        let weight: Double
        let width: Double
        let italic: Bool
    }
    private var resolved: [FontKey: FontCascade] = [:]
    let demand = FontDemand()
    private var pageFaces: [String: [FontSource]] = [:]
    // Page faces retain their descriptors. Rules sharing a file can reuse its
    // axis bounds even when they request different sizes or coordinates.
    private var pageAxes: [ObjectIdentifier: [VariationAxis]] = [:]
    private var viewportWidth: Double
    private var viewportHeight: Double?

    convenience init(fonts: [String: [Data]]) {
        self.init(sources: FontSource.sources(fonts), viewportWidth: 0)
    }

    convenience init(sources: [FontSource], viewport: CGSize) {
        self.init(sources: sources, viewportWidth: viewport.width, viewportHeight: viewport.height)
    }

    init(sources: [FontSource], viewportWidth: Double, viewportHeight: Double? = nil) {
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        for source in sources {
            if source.file?.descriptors.isEmpty == true { continue }
            let key = Self.normalized(source.family)
            pageFaces[key, default: []].append(source)
        }
    }

    func resize(to size: CGSize) -> Bool {
        resize(width: size.width, height: size.height)
    }

    func resize(to width: Double) -> Bool {
        resize(width: width, height: viewportHeight)
    }

    private func resize(width: Double, height: Double?) -> Bool {
        guard viewportWidth != width || viewportHeight != height else { return false }
        let changed = pageFaces.values.contains { entries in
            entries.contains {
                guard let media = $0.rule?.media else { return false }
                return media.matches(viewportWidth: width, viewportHeight: height)
                    != media.matches(viewportWidth: viewportWidth, viewportHeight: viewportHeight)
            }
        }
        if changed { resolved.removeAll(keepingCapacity: true) }
        viewportWidth = width
        viewportHeight = height
        return changed
    }

    /// Whether a face still waits for its file.
    var hasPendingFaces: Bool {
        pageFaces.values.contains { $0.contains { $0.file == nil } }
    }

    func font(family: String, size: Double, weight: Double, italic: Bool) -> CTFont {
        cascade(family: family, size: size, weight: weight, italic: italic).primary
    }

    func cascade(
        family: String,
        size: Double,
        weight: Double,
        width: Double = CSSFontWidth.normal,
        italic: Bool
    ) -> FontCascade {
        let key = FontKey(family: family, size: size, weight: weight, width: width, italic: italic)
        if let fonts = resolved[key] { return fonts }
        let fonts = resolve(family: family, size: size, weight: weight, width: width, italic: italic)
        resolved[key] = fonts
        return fonts
    }

    private func resolve(family: String, size: Double, weight: Double, width: Double, italic: Bool)
        -> FontCascade
    {
        let pointSize = CGFloat(max(Self.minimumPointSize, size))
        var faces: [FontCascade.Face] = []
        for requested in cssFontFamilies(family) {
            let key = Self.normalized(requested)
            if let entries = pageFaces[key] {
                // Tied descriptors form a composite face, in reverse rule order.
                let active = entries.reversed().filter {
                    $0.rule?.media?.matches(viewportWidth: viewportWidth, viewportHeight: viewportHeight)
                        ?? true
                }
                if !active.isEmpty {
                    let matched = CSSFontWidth.match(width, in: active.compactMap { $0.rule?.matchingWidth })
                    let ranked = active.filter { $0.rule?.matchingWidth.contains(matched) ?? true }.sorted {
                        Self.rank($0.rule, weight: weight, italic: italic)
                            < Self.rank($1.rule, weight: weight, italic: italic)
                    }
                    for entry in ranked {
                        guard let descriptors = entry.file?.descriptors else {
                            if let rule = entry.rule {
                                faces.append(
                                    .init(source: .pending(rule.source, demand), ranges: rule.unicodeRange)
                                )
                            }
                            continue
                        }
                        let font = pageFont(
                            descriptors,
                            size: CGFloat(
                                max(
                                    Self.minimumPointSize,
                                    Double(pointSize) * (entry.rule?.sizeAdjust ?? 100) / 100
                                )
                            ),
                            weight: entry.rule?.weight.map { min($0.upperBound, max($0.lowerBound, weight)) }
                                ?? weight,
                            width: entry.rule?.width == nil ? width : matched,
                            italic: italic
                        )
                        faces.append(
                            .init(
                                source: .loaded(font, CTFontCopyCharacterSet(font) as CharacterSet),
                                ranges: entry.rule?.unicodeRange,
                                metrics: entry.rule?.metrics ?? FontMetricOverrides()
                            )
                        )
                    }
                    continue
                }
            }
            if let systemFont = Self.systemCache.font(
                named: key,
                size: pointSize,
                weight: weight,
                width: width,
                italic: italic
            ) {
                return FontCascade(faces: faces, fallback: systemFont)
            }
        }

        let fallback =
            Self.systemCache.font(
                named: "Helvetica",
                size: pointSize,
                weight: weight,
                width: width,
                italic: italic
            )
            ?? Self.systemCache.systemUI(size: pointSize, weight: weight, width: width, italic: italic)
        return FontCascade(faces: faces, fallback: fallback)
    }

    /// CSS Fonts §5.2 searches toward 500 first for requests between 400 and 500.
    private static func rank(_ rule: FontFaceRule?, weight: Double, italic: Bool) -> (Int, Int, Double) {
        guard let rule else { return (0, 0, 0) }
        let style = rule.italic == italic ? 0 : 1
        let matched =
            rule.weight.map { min($0.upperBound, max($0.lowerBound, weight)) } ?? CSSFontWeight.normal
        if matched == weight { return (style, 0, 0) }
        if (400...500).contains(weight) {
            if matched > 500 { return (style, 3, matched) }
            return matched > weight ? (style, 1, matched) : (style, 2, -matched)
        }
        let preferred = weight < 400 ? matched < weight : matched > weight
        return (style, preferred ? 1 : 2, abs(matched - weight))
    }

    private func pageFont(
        _ descriptors: [CTFontDescriptor],
        size: CGFloat,
        weight: Double,
        width: Double,
        italic: Bool
    ) -> CTFont {
        let first = descriptors[0]
        let key = ObjectIdentifier(first)
        let axes: [VariationAxis]
        if let cached = pageAxes[key] {
            axes = cached
        } else {
            let base = CTFontCreateWithFontDescriptor(first, size, nil)
            axes = Self.variationAxes(base)
            pageAxes[key] = axes
            if axes.isEmpty && descriptors.count == 1 { return base }
        }
        if let variable = Self.variableFont(first, axes: axes, size: size, width: width, weight: weight) {
            return variable
        }
        let desiredWeight = Self.coreTextWeight(weight)
        let descriptor = descriptors.min {
            Self.faceDistance($0, desiredWeight: desiredWeight, italic: italic)
                < Self.faceDistance($1, desiredWeight: desiredWeight, italic: italic)
        }!
        return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }

    fileprivate static func systemUI(size: CGFloat, weight: Double, italic: Bool) -> CTFont {
        let font = NSFont.systemFont(ofSize: size, weight: systemWeight(weight))
        guard italic else { return font as CTFont }
        return NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) as CTFont
    }

    fileprivate static func coreTextWeight(_ cssWeight: Double) -> CGFloat {
        // These values correspond to conventional CoreText static face traits.
        // Variable fonts skip this lossy conversion and receive their native
        // OpenType `wght` axis coordinate directly.
        let stops = Self.weightStops
        let bounded = min(900, max(100, cssWeight))
        if let exact = stops.first(where: { $0.0 == bounded }) { return exact.1 }
        let upper = stops.first(where: { $0.0 > bounded }) ?? stops[stops.count - 1]
        let lower = stops.last(where: { $0.0 < bounded }) ?? stops[0]
        let progress = CGFloat((bounded - lower.0) / (upper.0 - lower.0))
        return lower.1 + (upper.1 - lower.1) * progress
    }

    private static func systemWeight(_ cssWeight: Double) -> NSFont.Weight {
        switch Int(cssWeight.rounded()) {
        case ...100: return .ultraLight
        case 101...200: return .thin
        case 201...300: return .light
        case 301...400: return .regular
        case 401...500: return .medium
        case 501...600: return .semibold
        case 601...700: return .bold
        case 701...800: return .heavy
        default: return .black
        }
    }

    fileprivate static func systemFace(_ font: CTFont, width: Double) -> CTFont {
        guard width != CSSFontWidth.normal else { return font }
        return variableFont(
            CTFontCopyFontDescriptor(font),
            axes: variationAxes(font),
            size: CTFontGetSize(font),
            width: width,
            weight: nil
        ) ?? font
    }

    private struct VariationAxis {
        let identifier: NSNumber
        let minimum: Double
        let maximum: Double
    }

    private static func variationAxes(_ font: CTFont) -> [VariationAxis] {
        guard let axes = CTFontCopyVariationAxes(font) as? [[CFString: Any]] else { return [] }
        return axes.compactMap { axis in
            guard let identifier = axis[kCTFontVariationAxisIdentifierKey] as? NSNumber,
                identifier.uint32Value == Self.widthAxisTag || identifier.uint32Value == Self.weightAxisTag,
                let minimum = axis[kCTFontVariationAxisMinimumValueKey] as? NSNumber,
                let maximum = axis[kCTFontVariationAxisMaximumValueKey] as? NSNumber
            else { return nil }
            return VariationAxis(
                identifier: identifier,
                minimum: minimum.doubleValue,
                maximum: maximum.doubleValue
            )
        }
    }

    /// A file's first named instance can be condensed even when CSS requests
    /// normal. Start from the original file descriptor: copying the instantiated
    /// font's descriptor can retain named-instance advances at default coordinates.
    private static func variableFont(
        _ descriptor: CTFontDescriptor,
        axes: [VariationAxis],
        size: CGFloat,
        width: Double,
        weight: Double?
    ) -> CTFont? {
        var coordinates: [NSNumber: Double] = [:]
        for axis in axes {
            let value: Double
            switch axis.identifier.uint32Value {
            case Self.widthAxisTag: value = width
            case Self.weightAxisTag:
                guard let weight else { continue }
                value = weight
            default: continue
            }
            coordinates[axis.identifier] = min(axis.maximum, max(axis.minimum, value))
        }
        guard !coordinates.isEmpty else { return nil }
        let adjusted = CTFontDescriptorCreateCopyWithAttributes(
            descriptor,
            [kCTFontVariationAttribute: coordinates] as CFDictionary
        )
        return CTFontCreateWithFontDescriptor(adjusted, size, nil)
    }

    private static func faceDistance(_ descriptor: CTFontDescriptor, desiredWeight: CGFloat, italic: Bool)
        -> CGFloat
    {
        let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any]
        let actualWeight = (traits?[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0
        let symbolic = (traits?[kCTFontSymbolicTrait] as? NSNumber)?.uint32Value ?? 0
        let isItalic = CTFontSymbolicTraits(rawValue: symbolic).contains(.traitItalic)
        let stylePenalty: CGFloat = isItalic == italic ? 0 : Self.italicMismatchPenalty
        return stylePenalty + abs(CGFloat(actualWeight) - desiredWeight)
    }

    private static func normalized(_ family: String) -> String {
        family.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Process-global cache for immutable macOS system fonts and descriptor matches.
/// Page `@font-face` faces are never stored here; each `FontBook` evaluates its
/// private page faces before querying this cache.
private final class SystemFontCache: @unchecked Sendable {
    private struct DescriptorKey: Hashable {
        let family: String
        let coreTextWeight: CGFloat
        let italic: Bool
    }

    private struct FontKey: Hashable {
        let family: String
        let size: CGFloat
        let weight: Double
        let width: Double
        let italic: Bool
    }

    // Concurrent cold descriptor matches can block every layout thread in
    // the system font service. Page fonts and cached faces never take this lock.
    private let lock = NSLock()
    private var descriptors: [DescriptorKey: CTFontDescriptor?] = [:]
    private var fonts: [FontKey: CTFont] = [:]

    func font(named family: String, size: CGFloat, weight: Double, width: Double, italic: Bool) -> CTFont? {
        if FontBook.systemFamilies.contains(family) {
            return systemUI(size: size, weight: weight, width: width, italic: italic)
        }
        let resolved = FontBook.genericFamilies[family] ?? family
        let fontKey = FontKey(family: resolved, size: size, weight: weight, width: width, italic: italic)
        let ctWeight = FontBook.coreTextWeight(weight)
        let descriptorKey = DescriptorKey(family: resolved, coreTextWeight: ctWeight, italic: italic)
        return lock.withLock {
            if let cached = fonts[fontKey] { return cached }
            let matched: CTFontDescriptor?
            if let cachedDescriptor = descriptors[descriptorKey] {
                matched = cachedDescriptor
            } else {
                let traits: [CFString: Any] = [
                    kCTFontWeightTrait: ctWeight,
                    kCTFontSymbolicTrait: italic ? CTFontSymbolicTraits.traitItalic.rawValue : 0,
                ]
                let attributes: [CFString: Any] = [
                    kCTFontFamilyNameAttribute: resolved,
                    kCTFontTraitsAttribute: traits,
                ]
                let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
                // An unconstrained descriptor can silently substitute another family,
                // preempting every subsequent choice in the CSS font list.
                let required = NSSet(object: kCTFontFamilyNameAttribute) as CFSet
                let found = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, required)
                descriptors[descriptorKey] = found
                matched = found
            }
            guard let matched else { return nil }
            let base = CTFontCreateWithFontDescriptor(matched, size, nil)
            let finalFont = FontBook.systemFace(base, width: width)
            fonts[fontKey] = finalFont
            return finalFont
        }
    }

    func systemUI(size: CGFloat, weight: Double, width: Double, italic: Bool) -> CTFont {
        let fontKey = FontKey(family: "system-ui", size: size, weight: weight, width: width, italic: italic)
        return lock.withLock {
            if let cached = fonts[fontKey] { return cached }
            let base = FontBook.systemUI(size: size, weight: weight, italic: italic)
            let finalFont = FontBook.systemFace(base, width: width)
            fonts[fontKey] = finalFont
            return finalFont
        }
    }
}

/// Round each font metric in device pixels before returning it in CSS pixels.
struct FontMetrics {
    let ascent: Double
    let descent: Double
    let normalHeight: Double

    private let scale: Double

    init(_ font: CTFont, overrides: FontMetricOverrides = .init(), scale: Double) {
        self.scale = scale
        func metric(_ override: Double?, _ own: CGFloat) -> Double {
            ((override.map { $0 * CTFontGetSize(font) / 100 } ?? own) * scale).rounded()
        }
        var above = metric(overrides.ascent, CTFontGetAscent(font))
        let below = metric(overrides.descent, CTFontGetDescent(font))
        // The original Mac core fonts have a shorter ascent than their web
        // equivalents. Follow the macOS compatibility rule in agent/research/font-metrics.md.
        switch CTFontCopyFamilyName(font) as String {
        case _ where overrides.ascent != nil: break
        case "Times", "Helvetica", "Courier":
            above += ((above + below) * 0.15).rounded()
        default: break
        }
        ascent = above / scale
        descent = below / scale
        normalHeight = (above + below + metric(overrides.lineGap, CTFontGetLeading(font))) / scale
    }

    func baseline(lineHeight: Double) -> Double {
        // Put any remaining fraction of the leading below the baseline.
        ascent + floor((lineHeight - ascent - descent) * scale / 2) / scale
    }
}
