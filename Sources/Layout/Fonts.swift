import CSS
import CoreText
import Foundation
import Graphics

/// Resolves a CSS font request against the same system-family and face-matching
/// rules used by layout. Page `@font-face` data remains owned by its FontBook.
package func systemFontCascade(for request: FontRequest) -> FontCascade {
    FontBook(sources: [], viewportWidth: 0).cascade(for: request)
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
    private var resolved: [FontRequest: FontCascade] = [:]
    let demand = FontDemand()
    private var pageFaces: [String: [FontSource]] = [:]
    // Page faces retain their descriptors. Rules sharing a file can reuse its
    // axis bounds even when they request different sizes or coordinates.
    private var pageAxes: [ObjectIdentifier: [VariationAxis]] = [:]
    private var metricsBackings: [ObjectIdentifier: FontMetricsBacking] = [:]
    private var viewportWidth: Double
    private var viewportHeight: Double?
    private var featureValues: CSSFontFeatureValues

    convenience init(fonts: [String: [Data]], featureValues: CSSFontFeatureValues = .empty) {
        self.init(sources: FontSource.sources(fonts), viewportWidth: 0, featureValues: featureValues)
    }

    convenience init(
        sources: [FontSource],
        viewport: CGSize,
        featureValues: CSSFontFeatureValues = .empty
    ) {
        self.init(
            sources: sources,
            viewportWidth: viewport.width,
            viewportHeight: viewport.height,
            featureValues: featureValues
        )
    }

    init(
        sources: [FontSource],
        viewportWidth: Double,
        viewportHeight: Double? = nil,
        featureValues: CSSFontFeatureValues = .empty
    ) {
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.featureValues = featureValues
        for source in sources {
            if source.file?.descriptors.isEmpty == true { continue }
            let key = Self.normalized(source.family)
            pageFaces[key, default: []].append(source)
        }
    }

    func updateFeatureValues(_ featureValues: CSSFontFeatureValues) -> Bool {
        guard self.featureValues != featureValues else { return false }
        self.featureValues = featureValues
        resolved.removeAll(keepingCapacity: true)
        metricsBackings.removeAll(keepingCapacity: true)
        return true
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
        if changed {
            resolved.removeAll(keepingCapacity: true)
            metricsBackings.removeAll(keepingCapacity: true)
        }
        viewportWidth = width
        viewportHeight = height
        return changed
    }

    /// Whether a face still waits for its file.
    var hasPendingFaces: Bool {
        pageFaces.values.contains { $0.contains { $0.file == nil } }
    }

    func font(family: String, size: Double, weight: Double, italic: Bool) -> CTFont {
        cascade(
            for: FontRequest(family: family, size: size, weight: weight, style: italic ? .italic : .normal)
        ).primary
    }

    func metricsBacking(for font: CTFont) -> FontMetricsBacking {
        metricsBackings[ObjectIdentifier(font)] ?? .system
    }

    func cascade(for request: FontRequest) -> FontCascade {
        if let fonts = resolved[request] { return fonts }
        let fonts = resolve(request)
        resolved[request] = fonts
        return fonts
    }

    private func resolve(_ original: FontRequest) -> FontCascade {
        var request = original
        request.size = max(Self.minimumPointSize, request.size)
        var faces: [FontCascade.Face] = []
        for requested in cssFontFamilies(request.family) {
            let key = Self.normalized(requested)
            let familyRequest = request.resolvingAlternates(for: requested, using: featureValues)
            if let entries = pageFaces[key] {
                // Tied descriptors form a composite face, in reverse rule order.
                let active = entries.reversed().filter {
                    $0.rule?.media?.matches(viewportWidth: viewportWidth, viewportHeight: viewportHeight)
                        ?? true
                }
                if !active.isEmpty {
                    let matched = CSSFontWidth.match(
                        familyRequest.width,
                        in: active.compactMap { $0.rule?.matchingWidth }
                    )
                    let ranked = active.filter { $0.rule?.matchingWidth.contains(matched) ?? true }.sorted {
                        Self.rank($0.rule, for: familyRequest) < Self.rank($1.rule, for: familyRequest)
                    }
                    faces += ranked.compactMap { face($0, for: familyRequest, matchedWidth: matched) }
                    continue
                }
            }
            if let systemFont = Self.systemCache.font(named: key, for: familyRequest) {
                let cascade = FontCascade(
                    faces: faces,
                    fallback: systemFont,
                    requestedSize: familyRequest.size,
                    sizeAdjust: familyRequest.details?.sizeAdjust
                )
                markAdjustedFontsIfNeeded(cascade, sizeAdjust: familyRequest.details?.sizeAdjust)
                return cascade
            }
        }
        let fallbackRequest = request.clearingAlternates()
        let fallback =
            Self.systemCache.font(named: "serif", for: fallbackRequest)
            ?? Self.systemCache.systemUI(for: fallbackRequest)
        let cascade = FontCascade(
            faces: faces,
            fallback: fallback,
            requestedSize: fallbackRequest.size,
            sizeAdjust: fallbackRequest.details?.sizeAdjust
        )
        markAdjustedFontsIfNeeded(cascade, sizeAdjust: fallbackRequest.details?.sizeAdjust)
        return cascade
    }

    private func markAdjustedFontsIfNeeded(_ cascade: FontCascade, sizeAdjust: CSSFontSizeAdjust?) {
        guard sizeAdjust != nil else { return }
        for font in cascade.loadedFonts {
            let id = ObjectIdentifier(font)
            if metricsBackings[id] == nil {
                metricsBackings[id] = .localOnly
            }
        }
    }

    private static func rank(_ rule: FontFaceRule?, for request: FontRequest) -> (Int, Double, Int, Double) {
        guard let rule else { return (0, 0, 0, 0) }
        let style = rule.style.rank(for: request.style)
        let matched =
            rule.weight.map { min($0.upperBound, max($0.lowerBound, request.weight)) } ?? CSSFontWeight.normal
        let weight = CSSFontWeight.rank(matched, for: request.weight)
        return (style.0, style.1, weight.0, weight.1)
    }

    private func face(_ source: FontSource, for request: FontRequest, matchedWidth: Double)
        -> FontCascade.Face?
    {
        guard let descriptors = source.file?.descriptors, let file = source.file else {
            return source.pending.map {
                .init(source: .pending($0, demand), ranges: source.rule?.unicodeRange)
            }
        }
        let font = pageFont(
            descriptors,
            file: file,
            rule: source.rule,
            for: request,
            matchedWidth: matchedWidth
        )
        return .init(
            source: .loaded(font, CTFontCopyCharacterSet(font.font) as CharacterSet),
            ranges: source.rule?.unicodeRange,
            metrics: source.rule?.metrics ?? FontMetricOverrides()
        )
    }

    private func pageFont(
        _ descriptors: [CTFontDescriptor],
        file: FontFile,
        rule: FontFaceRule?,
        for request: FontRequest,
        matchedWidth: Double
    ) -> StyledFont {
        let size = CGFloat(max(Self.minimumPointSize, request.size * (rule?.sizeAdjust ?? 100) / 100))
        let first = descriptors[0]
        let key = ObjectIdentifier(first)
        var base: CTFont?
        let axes: [VariationAxis]
        if let cached = pageAxes[key] {
            axes = cached
        } else {
            let font = CTFontCreateWithFontDescriptor(first, size, nil)
            axes = VariationAxis.all(of: font)
            pageAxes[key] = axes
            if axes.isEmpty && descriptors.count == 1 { base = font }
        }
        let details = request.details
        // An omitted descriptor does not constrain the axes of a variable font.
        let weight = rule?.weight.map { min($0.upperBound, max($0.lowerBound, request.weight)) }
        var variations = FontVariations()
        variations.set("wght", to: weight ?? request.weight)
        variations.set("wdth", to: rule?.width == nil ? request.width : matchedWidth)
        var isSlanted = false
        switch rule?.style {
        case .italic?:
            isSlanted = true
            variations.set("ital", to: 1)
            if !axes.contains(where: { $0.tag == "ital" }) {
                variations.set("slnt", to: -CSSFontStyle.defaultAngle)
            }
        case .oblique(let range)?:
            let angle = min(range.upperBound, max(range.lowerBound, request.style.angle))
            isSlanted = angle != 0
            // The axis measures counterclockwise angles.
            variations.set("slnt", to: -angle)
        case .normal?, nil: break
        }
        // Synthesis depends on the matched face. Settings that move it do not make the family lack a style.
        let axisWeight = variations.value("wght", in: axes)
        variations.set(rule?.variations ?? [])
        variations.set(details?.variations ?? [])
        // A file's first named instance can be condensed even when CSS requests
        // normal. Start from the original file descriptor: copying the instantiated
        // font's descriptor can retain named-instance advances at default coordinates.
        if let variable = variations.font(
            first,
            axes: axes,
            size: size,
            hasOpticalSizing: details?.hasOpticalSizing ?? true
        ) {
            base = variable
        }
        let descriptor = base == nil ? Self.nearestFace(descriptors, to: request) : first
        let font = SystemFontCache.applyingCascadeList(
            to: base ?? CTFontCreateWithFontDescriptor(descriptor, size, nil),
            language: request.language
        )
        var faceWeight = weight ?? axisWeight ?? CSSFontWeight.normal
        if request.weight >= FontSynthesis.boldWeight || request.style != .normal {
            let face = SystemFace(descriptor)
            if axisWeight == nil, rule == nil || CTFontGetSymbolicTraits(font).contains(.traitBold) {
                faceWeight = max(faceWeight, face.weight)
            }
            isSlanted = isSlanted || face.isItalic
        }
        let styled = StyledFont(
            font,
            details: details,
            ruleFeatures: rule?.features ?? [],
            synthesis: FontSynthesis(for: request, size: size, faceWeight: faceWeight, isSlanted: isSlanted)
        )
        let primaryKey = FontFile.VariantKey(
            descriptor: ObjectIdentifier(descriptor),
            sizeBits: Double(CTFontGetSize(styled.font)).bitPattern,
            variations: variations.rawValues,
            details: details,
            ruleFeatures: rule?.features ?? [],
            language: request.language,
            synthesis: fontSynthesis(of: styled.font) ?? FontSynthesis(),
            isReduced: false
        )
        metricsBackings[ObjectIdentifier(styled.font)] = .fontFile(file, primaryKey)
        if let reduced = styled.reduced {
            let reducedKey = FontFile.VariantKey(
                descriptor: ObjectIdentifier(descriptor),
                sizeBits: Double(CTFontGetSize(reduced)).bitPattern,
                variations: variations.rawValues,
                details: details,
                ruleFeatures: rule?.features ?? [],
                language: request.language,
                synthesis: fontSynthesis(of: reduced) ?? FontSynthesis(),
                isReduced: true
            )
            metricsBackings[ObjectIdentifier(reduced)] = .fontFile(file, reducedKey)
        }
        return styled
    }

    /// The face of a font collection with the requested style, or else the requested weight.
    private static func nearestFace(_ descriptors: [CTFontDescriptor], to request: FontRequest)
        -> CTFontDescriptor
    {
        guard descriptors.count > 1 else { return descriptors[0] }
        let isItalic = request.style.prefersItalic
        return descriptors.map(SystemFace.init).min {
            let first = CSSFontWeight.rank($0.weight, for: request.weight)
            let second = CSSFontWeight.rank($1.weight, for: request.weight)
            return ($0.isItalic == isItalic ? 0 : 1, first.0, first.1)
                < ($1.isItalic == isItalic ? 0 : 1, second.0, second.1)
        }!.descriptor
    }

    private static func normalized(_ family: String) -> String {
        family.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
        // Split the leading in layout units before snapping the baseline. An
        // odd negative unit belongs below the baseline, just like a positive one.
        let halfLeading = ((lineHeight - ascent - descent) * scale / 2).layoutUnit()
        return ascent + floor(halfLeading) / scale
    }
}
