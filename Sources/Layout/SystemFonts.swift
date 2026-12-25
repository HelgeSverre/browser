import AppKit
import CSS
import CoreText
import Foundation
import Graphics

/// Process-global cache for immutable macOS system fonts and descriptor matches.
/// Page `@font-face` faces are never stored here; each `FontBook` evaluates its
/// private page faces before querying this cache.
final class SystemFontCache: @unchecked Sendable {
    private static let systemFamilies: Set<String> = [
        "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif",
    ]
    private static let genericFamilies: [String: String] = [
        "serif": "Times",
        "ui-serif": "Times",
        "sans-serif": "Helvetica",
        "monospace": "Menlo",
        "ui-monospace": "Menlo",
        "cursive": "Apple Chancery",
        "fantasy": "Papyrus",
        "emoji": "Apple Color Emoji",
    ]

    // Concurrent cold descriptor matches can block every layout thread in
    // the system font service. Page fonts and cached faces never take this lock.
    private let lock = NSLock()
    private var families: [String: [SystemFace]] = [:]
    private var namedFaces: [String: SystemFace?] = [:]
    private var fonts: [FontRequest: StyledFont] = [:]

    /// The font for the request in one family, or nil if the family is not installed.
    func font(named family: String, for request: FontRequest) -> StyledFont? {
        if Self.systemFamilies.contains(family) { return systemUI(for: request) }
        var key = request
        key.family = Self.genericFamilies[family] ?? family
        return lock.withLock {
            if let cached = fonts[key] { return cached }
            guard let face = face(for: key) else { return nil }
            let result = Self.styled(face, for: request)
            fonts[key] = result
            return result
        }
    }

    func systemUI(for request: FontRequest) -> StyledFont {
        var key = request
        key.family = "system-ui"
        return lock.withLock {
            if let cached = fonts[key] { return cached }
            let result = Self.systemUI(for: request)
            fonts[key] = result
            return result
        }
    }

    private func face(for request: FontRequest) -> SystemFace? {
        if let face = faces(in: request.family).best(for: request) { return face }
        // Other engines also accept the PostScript name of a face as a family.
        let named: SystemFace?
        if let cached = namedFaces[request.family] {
            named = cached
        } else {
            named = SystemFace.named(request.family, attribute: kCTFontNameAttribute)
            namedFaces[request.family] = .some(named)
        }
        guard let named else { return nil }
        let lacksWeight =
            request.weight >= FontSynthesis.boldWeight && named.weight < FontSynthesis.boldWeight
        let lacksStyle = request.style.prefersItalic && !named.isItalic
        guard lacksWeight || lacksStyle,
            let family = CTFontDescriptorCopyAttribute(named.descriptor, kCTFontFamilyNameAttribute)
                as? String
        else { return named }
        var relative = request
        if named.isItalic { relative.style = .italic }
        return faces(in: family).best(for: relative) ?? named
    }

    private func faces(in family: String) -> [SystemFace] {
        if let cached = families[family] { return cached }
        let attributes = [kCTFontFamilyNameAttribute: family] as CFDictionary
        // An unconstrained descriptor can silently substitute another family,
        // preempting every subsequent choice in the CSS font list.
        let found =
            CTFontDescriptorCreateMatchingFontDescriptors(
                CTFontDescriptorCreateWithAttributes(attributes),
                NSSet(object: kCTFontFamilyNameAttribute) as CFSet
            ) as? [CTFontDescriptor] ?? []
        let faces = found.map(SystemFace.init)
        families[family] = faces
        return faces
    }

    /// Attaches a language-specific CoreText fallback cascade list when a CJK
    /// language bucket is requested. Always returns a distinct `CTFont` so
    /// shared system fonts are never mutated.
    static func applyingCascadeList(to font: CTFont, language: String?) -> CTFont {
        guard let language else { return font }
        let list = CTFontCopyDefaultCascadeListForLanguages(font, [language] as CFArray)
        let descriptor = CTFontDescriptorCreateWithAttributes(
            [kCTFontCascadeListAttribute: list] as CFDictionary
        )
        return CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
    }

    private static func styled(_ face: SystemFace, for request: FontRequest) -> StyledFont {
        let size = CGFloat(request.size)
        let base = CTFontCreateWithFontDescriptor(face.descriptor, size, nil)
        let (variedFont, weight) = varied(base, face.descriptor, weight: face.weight, for: request)
        let font = applyingCascadeList(to: variedFont, language: request.language)
        return StyledFont(
            font,
            details: request.details,
            synthesis: FontSynthesis(
                for: request,
                size: size,
                faceWeight: weight ?? face.weight,
                isSlanted: face.isItalic
            )
        )
    }

    private static func systemUI(for request: FontRequest) -> StyledFont {
        let size = CGFloat(request.size)
        var base = NSFont.systemFont(ofSize: size, weight: systemWeight(request.weight))
        let isItalic = request.style.prefersItalic
        if isItalic { base = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask) }
        // Only these two weights of the system font are the same in CSS.
        let hasExactWeight = [CSSFontWeight.normal, 700].contains(request.weight)
        let (variedFont, weight) = varied(
            base as CTFont,
            CTFontCopyFontDescriptor(base as CTFont),
            weight: hasExactWeight ? request.weight : nil,
            for: request
        )
        let font = applyingCascadeList(to: variedFont, language: request.language)
        return StyledFont(
            font,
            details: request.details,
            synthesis: FontSynthesis(
                for: request,
                size: size,
                faceWeight: weight ?? request.weight,
                isSlanted: isItalic
            ),
            isShared: request.language == nil
        )
    }

    /// Moves a variable font to the requested coordinates, unless it is already there. Returns the weight
    /// that the family offers for the request if the font has such an axis, whatever the settings change.
    private static func varied(
        _ base: CTFont,
        _ descriptor: CTFontDescriptor,
        weight: Double?,
        for request: FontRequest
    ) -> (CTFont, Double?) {
        let details = request.details
        let hasOpticalSizing = details?.hasOpticalSizing ?? true
        let settings = details?.variations ?? []
        guard
            weight != request.weight || request.width != CSSFontWidth.normal || !hasOpticalSizing
                || !settings.isEmpty
        else { return (base, nil) }
        let axes = VariationAxis.all(of: base)
        guard !axes.isEmpty else { return (base, nil) }
        var variations = FontVariations()
        // A named instance keeps its other coordinates.
        let current = CTFontCopyVariation(base) as? [NSNumber: NSNumber] ?? [:]
        for axis in axes where axis.tag != "opsz" {
            if let value = current[axis.identifier] { variations.set(axis.tag, to: value.doubleValue) }
            guard axis.usesCSSUnits else { continue }
            if axis.tag == "wght" { variations.set("wght", to: request.weight) }
            if axis.tag == "wdth" { variations.set("wdth", to: request.width) }
        }
        let hasWeightAxis = axes.contains { $0.tag == "wght" && $0.usesCSSUnits }
        let matchedWeight = hasWeightAxis ? variations.value("wght", in: axes) : nil
        variations.set(settings)
        let font = variations.font(
            descriptor,
            axes: axes,
            size: CTFontGetSize(base),
            hasOpticalSizing: hasOpticalSizing
        )
        return (font ?? base, matchedWeight)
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
}

/// An installed face with its place in the style matching of CSS.
struct SystemFace {
    let descriptor: CTFontDescriptor
    let weight: Double
    let width: Double
    let isItalic: Bool

    /// The weight traits of faces with a CSS weight. macOS uses one scale for its own fonts and another for
    /// the rest. They agree on the order of the faces from the regular weight up.
    private static let weightStops: [(trait: Double, weight: Double)] = [
        (-0.8, 100), (-0.6, 200), (-0.4, 300), (0, 400), (0.2, 500), (0.23, 500), (0.3, 600), (0.4, 700),
        (0.56, 800), (0.6, 800), (0.62, 900),
    ]

    init(_ descriptor: CTFontDescriptor) {
        self.descriptor = descriptor
        let traits = CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any]
        func value(_ key: CFString) -> Double { (traits?[key] as? NSNumber)?.doubleValue ?? 0 }
        let trait = value(kCTFontWeightTrait)
        // The same trait can mean 200 on one scale and 300 on the other.
        weight = (trait < 0 ? Self.lightWeight(of: descriptor) : nil) ?? Self.weight(trait: trait)
        width = 100 + 125 * (value(kCTFontWidthTrait) * 100).rounded() / 100
        let symbolic = (traits?[kCTFontSymbolicTrait] as? NSNumber)?.uint32Value ?? 0
        isItalic = CTFontSymbolicTraits(rawValue: symbolic).contains(.traitItalic)
    }

    /// The installed face with this name, in any case.
    static func named(_ name: String, attribute: CFString) -> SystemFace? {
        let requested = CTFontDescriptorCreateWithAttributes([attribute: name] as CFDictionary)
        guard
            let found = CTFontDescriptorCreateMatchingFontDescriptor(
                requested,
                NSSet(object: attribute) as CFSet
            ),
            let actual = CTFontDescriptorCopyAttribute(found, attribute) as? String,
            actual.caseInsensitiveCompare(name) == .orderedSame
        else { return nil }
        return SystemFace(found)
    }

    /// The weight that the font file gives a light face, or nil if it has none below the regular weight.
    private static func lightWeight(of descriptor: CTFontDescriptor) -> Double? {
        let font = CTFontCreateWithFontDescriptor(descriptor, 0, nil)
        let weight: Double
        if let axis = VariationAxis.all(of: font).first(where: { $0.tag == "wght" }) {
            guard axis.usesCSSUnits else { return nil }
            let current = CTFontCopyVariation(font) as? [NSNumber: NSNumber]
            weight = current?[axis.identifier]?.doubleValue ?? axis.initial
        } else {
            // `usWeightClass` is the third 16-bit field of the table.
            guard let table = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?,
                table.count >= 6
            else { return nil }
            weight = Double(UInt16(table[4]) << 8 | UInt16(table[5]))
        }
        // Some old fonts count the classes from 1 to 9.
        return (100..<CSSFontWeight.normal).contains(weight) ? weight : nil
    }

    private static func weight(trait: Double) -> Double {
        let stops = weightStops
        guard let upper = stops.firstIndex(where: { $0.trait >= trait }) else {
            return stops[stops.count - 1].weight
        }
        guard upper > 0 else { return stops[0].weight }
        let (low, high) = (stops[upper - 1], stops[upper])
        return low.weight + (high.weight - low.weight) * (trait - low.trait) / (high.trait - low.trait)
    }
}

extension [SystemFace] {
    /// CSS Fonts 4 §5.2. Width comes before style, and style before weight.
    fileprivate func best(for request: FontRequest) -> SystemFace? {
        guard !isEmpty else { return nil }
        let width = CSSFontWidth.match(request.width, in: map { $0.width...$0.width })
        let isItalic = request.style.prefersItalic
        // The first of equal faces wins.
        return filter { $0.width == width }.min {
            let first = CSSFontWeight.rank($0.weight, for: request.weight)
            let second = CSSFontWeight.rank($1.weight, for: request.weight)
            return ($0.isItalic == isItalic ? 0 : 1, first.0, first.1)
                < ($1.isItalic == isItalic ? 0 : 1, second.0, second.1)
        }
    }
}

extension CSSFontWeight {
    /// CSS Fonts 4 §5.2 searches toward 500 first for requests between 400 and 500. The lowest rank is best.
    static func rank(_ weight: Double, for requested: Double) -> (Int, Double) {
        if weight == requested { return (0, 0) }
        if (400...500).contains(requested) {
            if weight > 500 { return (3, weight) }
            return weight > requested ? (1, weight) : (2, -weight)
        }
        let preferred = requested < 400 ? weight < requested : weight > requested
        return (preferred ? 1 : 2, abs(weight - requested))
    }
}

extension FontSynthesis {
    /// The lightest weight that counts as bold.
    static let boldWeight = 600.0
    /// A right angle has no finite slant.
    private static let steepestAngle = 80.0

    /// CSS Fonts 4 §2.8. What the requested style has and the face lacks.
    init(for request: FontRequest, size: CGFloat, faceWeight: Double, isSlanted: Bool) {
        self.init()
        if request.weight >= Self.boldWeight, faceWeight < Self.boldWeight,
            request.details?.synthesizesWeight ?? true
        {
            boldness = Self.boldness(size: size)
        }
        guard request.style != .normal, request.details?.synthesizesStyle ?? true else { return }
        let angle = min(Self.steepestAngle, max(-Self.steepestAngle, request.style.angle))
        let slant = tan(angle * .pi / 180)
        if isSlanted { fallbackSlant = slant } else { self.slant = slant }
    }
}
