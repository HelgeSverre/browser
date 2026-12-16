import AppKit
import CoreText
import Foundation

/// The font resolver used by layout. It keeps page fonts private to the page's
/// `FontBook` instance and delegates glyph selection and shaping to CoreText.
///
/// `fonts` is keyed by the CSS `font-family` name. A key can have several faces,
/// for example normal, italic, and different weights. The resolver preserves
/// CSS's ordered family fallback: it tries every requested family before using a
/// platform generic family.
final class FontBook {
    // Concurrent cold descriptor matches can block every layout thread in
    // the system font service. Page fonts and cached faces never take this lock.
    private static let systemFontMatching = NSLock()
    private static let cacheLimit = 512
    private static let minimumPointSize = 0.1
    private static let weightAxisTag: UInt32 = 0x7767_6874  // OpenType 'wght'
    private static let italicMismatchPenalty: CGFloat = 100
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
    private static let weightStops: [(Double, CGFloat)] = [
        (100, -0.6), (200, -0.4), (300, -0.23), (400, 0),
        (500, 0.2), (600, 0.3), (700, 0.4), (800, 0.6), (900, 0.8),
    ]

    private struct FontKey: Hashable {
        let family: String
        let size: Double
        let weight: Double
        let italic: Bool
    }
    private var resolved: [FontKey: CTFont] = [:]
    private struct Face {
        let descriptor: CTFontDescriptor
    }

    private var pageFaces: [String: [Face]] = [:]

    init(fonts: [String: [Data]]) {
        for (family, dataSources) in fonts {
            let key = Self.normalized(family)
            for data in dataSources {
                // This is an in-memory descriptor, so it neither installs a
                // page font persistently nor makes it visible to another page.
                // It also handles font collections without picking their first
                // face accidentally.
                let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as NSArray
                for case let descriptor as CTFontDescriptor in descriptors {
                    pageFaces[key, default: []].append(Face(descriptor: descriptor))
                }
            }
        }
    }

    /// Resolves CSS's comma-separated family list. `weight` is a CSS numeric
    /// weight. Variable faces receive the raw OpenType `wght` coordinate.
    func font(family: String, size: Double, weight: Double, italic: Bool) -> CTFont {
        let key = FontKey(family: family, size: size, weight: weight, italic: italic)
        if let font = resolved[key] { return font }
        let font = resolve(family: family, size: size, weight: weight, italic: italic)
        if resolved.count >= Self.cacheLimit { resolved.removeAll(keepingCapacity: true) }
        resolved[key] = font
        return font
    }

    private func resolve(family: String, size: Double, weight: Double, italic: Bool) -> CTFont {
        let pointSize = CGFloat(max(Self.minimumPointSize, size))
        let requestedFamilies = Self.cssFamilyList(family)

        for requested in requestedFamilies {
            let key = Self.normalized(requested)
            if let pageFont = bestPageFace(named: key, size: pointSize, weight: weight, italic: italic) {
                return pageFont
            }
            if let systemFont = systemFont(named: key, size: pointSize, weight: weight, italic: italic) {
                return systemFont
            }
        }

        return descriptorFont(family: "Helvetica", size: pointSize, weight: weight, italic: italic)
            ?? systemUI(size: pointSize, weight: weight, italic: italic)
    }

    private func bestPageFace(named family: String, size: CGFloat, weight: Double, italic: Bool) -> CTFont? {
        guard let candidates = pageFaces[family], !candidates.isEmpty else { return nil }

        if let variationFont = variableFont(
            descriptor: candidates[0].descriptor,
            size: size,
            cssWeight: weight
        ) {
            return variationFont
        }

        // Data descriptors can represent the named instances of a variable font
        // as independent faces. Select the closest one first. The explicit
        // descriptor also preserves a normal face where a static font has no
        // matching italic or bold variant to synthesize.
        let desiredWeight = Self.coreTextWeight(weight)
        let candidate = candidates.min { lhs, rhs in
            Self.faceDistance(lhs.descriptor, desiredWeight: desiredWeight, italic: italic)
                < Self.faceDistance(rhs.descriptor, desiredWeight: desiredWeight, italic: italic)
        }!
        return CTFontCreateWithFontDescriptor(candidate.descriptor, size, nil)
    }

    private func systemFont(named family: String, size: CGFloat, weight: Double, italic: Bool) -> CTFont? {
        if Self.systemFamilies.contains(family) {
            return systemUI(size: size, weight: weight, italic: italic)
        }
        let resolved = Self.genericFamilies[family] ?? family
        return descriptorFont(family: resolved, size: size, weight: weight, italic: italic)
    }

    private func systemUI(size: CGFloat, weight: Double, italic: Bool) -> CTFont {
        let font = NSFont.systemFont(ofSize: size, weight: Self.systemWeight(weight))
        guard italic else { return font as CTFont }
        return NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) as CTFont
    }

    private func descriptorFont(family: String, size: CGFloat, weight: Double, italic: Bool) -> CTFont? {
        let traits: [CFString: Any] = [
            kCTFontWeightTrait: Self.coreTextWeight(weight),
            kCTFontSymbolicTrait: italic ? CTFontSymbolicTraits.traitItalic.rawValue : 0,
        ]
        let attributes: [CFString: Any] = [
            kCTFontFamilyNameAttribute: family,
            kCTFontTraitsAttribute: traits,
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        // An unconstrained descriptor can silently substitute another family,
        // preempting every subsequent choice in the CSS font list.
        let required = NSSet(object: kCTFontFamilyNameAttribute) as CFSet
        return Self.systemFontMatching.withLock {
            guard let match = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, required) else {
                return nil
            }
            return CTFontCreateWithFontDescriptor(match, size, nil)
        }
    }

    private static func coreTextWeight(_ cssWeight: Double) -> CGFloat {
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

    /// Requests a font's raw OpenType `wght` axis. CSS numeric weights are
    /// expressed in the same 1...1000 coordinate space, while CoreText's
    /// `kCTFontWeightTrait` is a non-linear, platform-specific scale. Using the
    /// axis avoids turning CSS 600 into Bold or CSS 800 into Black.
    private func variableFont(descriptor: CTFontDescriptor, size: CGFloat, cssWeight: Double) -> CTFont? {
        let base = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        guard let axes = CTFontCopyVariationAxes(base) as? [[CFString: Any]],
            let weightAxis = axes.first(where: {
                ($0[kCTFontVariationAxisIdentifierKey] as? NSNumber)?.uint32Value == Self.weightAxisTag
            }),
            let identifier = weightAxis[kCTFontVariationAxisIdentifierKey] as? NSNumber,
            let minimum = weightAxis[kCTFontVariationAxisMinimumValueKey] as? NSNumber,
            let maximum = weightAxis[kCTFontVariationAxisMaximumValueKey] as? NSNumber
        else {
            return nil
        }

        let coordinate = min(maximum.doubleValue, max(minimum.doubleValue, cssWeight))
        let adjusted = CTFontDescriptorCreateCopyWithAttributes(
            descriptor,
            [kCTFontVariationAttribute: [identifier: coordinate]] as CFDictionary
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

    /// Splits a CSS family list while preserving commas inside quoted names.
    static func cssFamilyList(_ value: String) -> [String] {
        var result: [String] = []
        var part = ""
        var quote: Character?
        var escaped = false
        for character in value {
            if escaped {
                part.append(character)
                escaped = false
                continue
            }
            if character == "\\" {
                escaped = true
                continue
            }
            if character == "\"" || character == "'" {
                if quote == character {
                    quote = nil
                } else if quote == nil {
                    quote = character
                } else {
                    part.append(character)
                }
                continue
            }
            if character == ",", quote == nil {
                let family = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !family.isEmpty { result.append(family) }
                part = ""
            } else {
                part.append(character)
            }
        }
        let family = part.trimmingCharacters(in: .whitespacesAndNewlines)
        if !family.isEmpty { result.append(family) }
        return result.isEmpty ? ["system-ui"] : result
    }
}

/// Round each font metric in device pixels before returning it in CSS pixels.
struct FontMetrics {
    let ascent: Double
    let descent: Double
    let normalHeight: Double

    private let scale: Double

    init(_ font: CTFont, scale: Double) {
        self.scale = scale
        var above = (CTFontGetAscent(font) * scale).rounded()
        let below = (CTFontGetDescent(font) * scale).rounded()
        // The original Mac core fonts have a shorter ascent than their web
        // equivalents. Follow the macOS compatibility rule in agent/research/font-metrics.md.
        switch CTFontCopyFamilyName(font) as String {
        case "Times", "Helvetica", "Courier":
            above += ((above + below) * 0.15).rounded()
        default: break
        }
        ascent = above / scale
        descent = below / scale
        normalHeight = (above + below + (CTFontGetLeading(font) * scale).rounded()) / scale
    }

    func baseline(lineHeight: Double) -> Double {
        // Put any remaining fraction of the leading below the baseline.
        ascent + floor((lineHeight - ascent - descent) * scale / 2) / scale
    }
}
