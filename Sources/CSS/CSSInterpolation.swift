import CoreGraphics
import Foundation
import simd

/// Layout and color context needed to resolve relative units, percentages,
/// and `currentcolor` during CSS value interpolation.
package struct CSSInterpolationContext: Sendable, Equatable {
    package var fontSize: Double
    package var rootFontSize: Double
    package var viewport: CGSize
    package var referenceBox: CGSize
    package var currentColor: SIMD4<Float>?
    package var zeroAdvance: Double?

    package init(
        fontSize: Double = 16,
        rootFontSize: Double = 16,
        viewport: CGSize = CGSize(width: 800, height: 600),
        referenceBox: CGSize = .zero,
        currentColor: SIMD4<Float>? = nil,
        zeroAdvance: Double? = nil
    ) {
        self.fontSize = fontSize
        self.rootFontSize = rootFontSize
        self.viewport = viewport
        self.referenceBox = referenceBox
        self.currentColor = currentColor
        self.zeroAdvance = zeroAdvance
    }

    package var cssLength: CSSLength {
        CSSLength(
            fontSize: fontSize,
            viewport: viewport,
            rootFontSize: rootFontSize,
            zeroAdvance: zeroAdvance
        )
    }
}

package enum CSSPropertyInterpolationKind: Sendable, Equatable {
    case continuous
    case discrete
    case notAnimatable
}

/// Spec-compliant CSS property value interpolation for CSS Animations 1,
/// CSS Transitions 1, CSS Color 4, CSS Transforms 1/2, and CSS Filter Effects 1.
package enum CSSInterpolation {
    // MARK: - Property Classification & Initial Values

    private enum PropertyType {
        case unitNumber  // 0...1 (opacity, fill-opacity, ...)
        case integer(min: Double?)  // z-index, order, column-count
        case nonNegativeNumber  // flex-grow, flex-shrink, tab-size, stroke-miterlimit
        case fontWeight  // 1...1000
        case fontWidth  // percentage >= 0
        case lineHeight  // unitless number OR length/percentage >= 0
        case length(nonNegative: Bool, allowsPercent: Bool)
        case borderWidth  // length >= 0 + thin/medium/thick
        case borderRadius  // 1 or 2 non-negative length-percentages
        case color
        case transform
        case translate
        case rotate
        case scale
        case filter
        case boxShadow
        case textShadow
        case clipPath
        case position(multiLayer: Bool, allowsZ: Bool)
        case backgroundSize
        case visibility
        case display
        case notAnimatable
        case discrete
    }

    private static func propertyType(for rawName: String) -> PropertyType {
        let name = canonicalCSSProperty(rawName)
        if name.hasPrefix("animation-") || name == "animation"
            || name.hasPrefix("transition-") || name == "transition"
        {
            return .notAnimatable
        }
        switch name {
        case "opacity", "fill-opacity", "stroke-opacity", "flood-opacity", "stop-opacity":
            return .unitNumber
        case "z-index", "order":
            return .integer(min: nil)
        case "column-count":
            return .integer(min: 1)
        case "flex-grow", "flex-shrink", "tab-size", "stroke-miterlimit":
            return .nonNegativeNumber
        case "font-weight":
            return .fontWeight
        case "font-width":
            return .fontWidth
        case "line-height":
            return .lineHeight
        case "width", "height", "min-width", "max-width", "min-height", "max-height",
            "padding-top", "padding-right", "padding-bottom", "padding-left",
            "font-size", "row-gap", "column-gap", "flex-basis",
            "stroke-width", "scroll-padding-top", "scroll-padding-right",
            "scroll-padding-bottom", "scroll-padding-left", "column-width":
            return .length(nonNegative: true, allowsPercent: true)
        case "perspective":
            return .length(nonNegative: true, allowsPercent: false)
        case "top", "right", "bottom", "left",
            "margin-top", "margin-right", "margin-bottom", "margin-left",
            "letter-spacing", "word-spacing", "text-indent", "vertical-align",
            "text-underline-offset", "outline-offset",
            "background-position-x", "background-position-y",
            "scroll-margin-top", "scroll-margin-right",
            "scroll-margin-bottom", "scroll-margin-left":
            return .length(nonNegative: false, allowsPercent: true)
        case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
            "outline-width", "column-rule-width", "text-decoration-thickness":
            return .borderWidth
        case "border-top-left-radius", "border-top-right-radius",
            "border-bottom-right-radius", "border-bottom-left-radius":
            return .borderRadius
        case "color", "background-color",
            "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
            "outline-color", "text-decoration-color", "column-rule-color",
            "fill", "stroke", "caret-color", "accent-color", "flood-color", "stop-color",
            "-webkit-text-fill-color", "-webkit-text-stroke-color":
            return .color
        case "transform":
            return .transform
        case "translate":
            return .translate
        case "rotate":
            return .rotate
        case "scale":
            return .scale
        case "filter", "backdrop-filter":
            return .filter
        case "box-shadow":
            return .boxShadow
        case "text-shadow":
            return .textShadow
        case "clip-path":
            return .clipPath
        case "background-position", "mask-position":
            return .position(multiLayer: true, allowsZ: false)
        case "transform-origin":
            return .position(multiLayer: false, allowsZ: true)
        case "perspective-origin", "object-position":
            return .position(multiLayer: false, allowsZ: false)
        case "background-size", "mask-size":
            return .backgroundSize
        case "visibility":
            return .visibility
        case "display":
            return .display
        default:
            return .discrete
        }
    }

    package static func kind(for property: String) -> CSSPropertyInterpolationKind {
        switch propertyType(for: property) {
        case .notAnimatable: return .notAnimatable
        case .discrete, .display: return .discrete
        default: return .continuous
        }
    }

    package static func initialValue(for rawName: String) -> String {
        let name = canonicalCSSProperty(rawName)
        switch name {
        case "opacity", "fill-opacity", "stroke-opacity", "flood-opacity", "stop-opacity", "flex-shrink":
            return "1"
        case "flex-grow", "order":
            return "0"
        case "tab-size":
            return "8"
        case "stroke-miterlimit":
            return "4"
        case "font-weight":
            return "400"
        case "font-width":
            return "100%"
        case "font-size":
            return "16px"
        case "line-height", "letter-spacing", "word-spacing", "row-gap", "column-gap":
            return "normal"
        case "visibility":
            return "visible"
        case "display":
            return "inline"
        case "color", "fill":
            return "rgb(0, 0, 0)"
        case "background-color":
            return "rgba(0, 0, 0, 0)"
        case "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
            "outline-color", "text-decoration-color", "column-rule-color":
            return "currentcolor"
        case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
            "outline-width", "column-rule-width":
            return "3px"
        case "margin-top", "margin-right", "margin-bottom", "margin-left",
            "padding-top", "padding-right", "padding-bottom", "padding-left",
            "border-top-left-radius", "border-top-right-radius",
            "border-bottom-right-radius", "border-bottom-left-radius",
            "outline-offset", "text-indent",
            "scroll-margin-top", "scroll-margin-right", "scroll-margin-bottom", "scroll-margin-left",
            "scroll-padding-top", "scroll-padding-right", "scroll-padding-bottom", "scroll-padding-left":
            return "0px"
        case "stroke-width":
            return "1px"
        case "background-position", "mask-position":
            return "0% 0%"
        case "transform-origin", "perspective-origin", "object-position":
            return "50% 50%"
        case "width", "height", "min-width", "min-height", "top", "right", "bottom", "left",
            "z-index", "flex-basis", "column-count", "column-width", "background-size", "mask-size",
            "caret-color", "accent-color", "text-decoration-thickness", "text-underline-offset":
            return "auto"
        case "transform", "translate", "rotate", "scale", "filter", "backdrop-filter",
            "box-shadow", "text-shadow", "clip-path", "max-width", "max-height", "perspective",
            "background-image", "stroke", "border-top-style", "border-right-style",
            "border-bottom-style", "border-left-style", "outline-style", "text-decoration-line":
            return "none"
        case "vertical-align":
            return "baseline"
        default:
            return "initial"
        }
    }

    // MARK: - Public Interpolation Entry Points

    /// Returns whether the pair `(from, to)` for `property` can be interpolated smoothly
    /// (as opposed to discrete 50% flip). Used by CSS Transitions 1 under `transition-behavior: normal`.
    package static func canSmoothlyInterpolate(
        property: String,
        from: String,
        to: String,
        context: CSSInterpolationContext = .init()
    ) -> Bool {
        let type = propertyType(for: property)
        switch type {
        case .notAnimatable, .discrete, .display:
            return false
        case .visibility:
            let f = from.trimmingCharacters(in: .cssWhitespace).lowercased()
            let t = to.trimmingCharacters(in: .cssWhitespace).lowercased()
            return f == "visible" || t == "visible"
        case .transform:
            let fLower = from.trimmingCharacters(in: .cssWhitespace).lowercased()
            let tLower = to.trimmingCharacters(in: .cssWhitespace).lowercased()
            if fLower == "none" && tLower == "none" { return true }
            guard
                let result = TransformInterpolation.interpolate(
                    from: from,
                    to: to,
                    progress: 0.5,
                    context: context
                )
            else { return false }
            return !result.usedDiscreteFallback
        default:
            return interpolateContinuous(type: type, from: from, to: to, progress: 0.5, context: context)
                != nil
        }
    }

    /// Semantic equality check for transition change detection & reversing target matching.
    package static func valuesEqual(
        property: String,
        _ lhs: String,
        _ rhs: String,
        context: CSSInterpolationContext = .init()
    ) -> Bool {
        let a = lhs.trimmingCharacters(in: .cssWhitespace)
        let b = rhs.trimmingCharacters(in: .cssWhitespace)
        if a == b { return true }
        let type = propertyType(for: property)
        switch type {
        case .unitNumber:
            guard let va = normalizedComponent(a), let vb = normalizedComponent(b) else { return false }
            return abs(va - vb) < 1e-9
        case .integer, .nonNegativeNumber:
            guard let va = cssNumber(a), let vb = cssNumber(b) else { return false }
            return abs(va - vb) < 1e-9
        case .fontWeight:
            guard let va = CSSFontWeight.absolute(a), let vb = CSSFontWeight.absolute(b) else { return false }
            return abs(va - vb) < 1e-9
        case .fontWidth:
            guard let va = CSSFontWidth.number(a), let vb = CSSFontWidth.number(b) else { return false }
            return abs(va - vb) < 1e-9
        case .length(_, let allowsPercent):
            if let la = parseLinearLengthPercent(a, context: context, allowsPercent: allowsPercent),
                let lb = parseLinearLengthPercent(b, context: context, allowsPercent: allowsPercent)
            {
                return abs(la.px - lb.px) < 1e-9 && abs(la.percent - lb.percent) < 1e-9
            }
            return a.lowercased() == b.lowercased()
        case .borderWidth:
            guard let la = resolveBorderWidth(a, context: context),
                let lb = resolveBorderWidth(b, context: context)
            else { return a.lowercased() == b.lowercased() }
            return abs(la - lb) < 1e-9
        case .color:
            guard let ca = resolveColor(a, context: context), let cb = resolveColor(b, context: context)
            else {
                return a.lowercased() == b.lowercased()
            }
            return abs(ca.x - cb.x) < 1e-4 && abs(ca.y - cb.y) < 1e-4
                && abs(ca.z - cb.z) < 1e-4 && abs(ca.w - cb.w) < 1e-4
        case .transform:
            return TransformInterpolation.listsEqual(a, b, context: context)
        default:
            return a.lowercased() == b.lowercased()
        }
    }

    package static func interpolate(
        property: String,
        from: String,
        to: String,
        progress: Double,
        context: CSSInterpolationContext = .init()
    ) -> String {
        let type = propertyType(for: property)
        switch type {
        case .visibility:
            return interpolateVisibility(from: from, to: to, progress: progress)
        case .display:
            return interpolateDisplay(from: from, to: to, progress: progress)
        case .discrete, .notAnimatable:
            return progress < 0.5 ? from : to
        default:
            if let value = interpolateContinuous(
                type: type,
                from: from,
                to: to,
                progress: progress,
                context: context
            ) {
                return value
            }
            let chosen = progress < 0.5 ? from : to
            switch type {
            case .boxShadow:
                return canonicalShadowList(chosen, isBoxShadow: true, context: context) ?? chosen
            case .textShadow:
                return canonicalShadowList(chosen, isBoxShadow: false, context: context) ?? chosen
            default:
                return chosen
            }
        }
    }

    // MARK: - Premultiplied sRGB Color Interpolation (CSS Color 4)

    package static func interpolateColor(
        from c1: SIMD4<Float>,
        to c2: SIMD4<Float>,
        progress p: Double
    ) -> SIMD4<Float> {
        let a1 = clamp01(Double(c1.w))
        let a2 = clamp01(Double(c2.w))
        let aRaw = a1 + (a2 - a1) * p
        guard p.isFinite, aRaw.isFinite, aRaw > 1e-9 else { return SIMD4<Float>(0, 0, 0, 0) }
        let w1 = a1 * (1 - p)
        let w2 = a2 * p
        let r = clamp01((Double(c1.x) * w1 + Double(c2.x) * w2) / aRaw)
        let g = clamp01((Double(c1.y) * w1 + Double(c2.y) * w2) / aRaw)
        let b = clamp01((Double(c1.z) * w1 + Double(c2.z) * w2) / aRaw)
        let a = clamp01(aRaw)
        return SIMD4<Float>(Float(r), Float(g), Float(b), Float(a))
    }

    package static func serializeColor(_ color: SIMD4<Float>) -> String {
        let r = Int((clamp01(Double(color.x)) * 255).rounded())
        let g = Int((clamp01(Double(color.y)) * 255).rounded())
        let b = Int((clamp01(Double(color.z)) * 255).rounded())
        let a = clamp01(Double(color.w))
        if a >= 1 - 1e-6 { return "rgb(\(r), \(g), \(b))" }
        if a <= 1e-6 { return "rgba(\(r), \(g), \(b), 0)" }
        let alpha = String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), a)
        return "rgba(\(r), \(g), \(b), \(alpha))"
    }

    // MARK: - Continuous Dispatch

    private static func interpolateContinuous(
        type: PropertyType,
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        switch type {
        case .unitNumber:
            guard let a = normalizedComponent(from.trimmingCharacters(in: .cssWhitespace)),
                let b = normalizedComponent(to.trimmingCharacters(in: .cssWhitespace))
            else { return nil }
            let value = p == 1 ? b : clamp01(a + (b - a) * p)
            return formatNumber(value)

        case .integer(let minimum):
            guard p.isFinite,
                let a = cssNumber(from.trimmingCharacters(in: .cssWhitespace)), a.isFinite,
                let b = cssNumber(to.trimmingCharacters(in: .cssWhitespace)), b.isFinite
            else { return nil }
            // CSS Values 4 §11: half-way rounds toward +infinity.
            var value = floor((a + (b - a) * p) + 0.5)
            guard value.isFinite else { return nil }
            if let minimum { value = max(minimum, value) }
            let clamped = min(Double(Int32.max), max(Double(Int32.min), value))
            return String(Int(clamped))

        case .nonNegativeNumber:
            guard let a = cssNumber(from.trimmingCharacters(in: .cssWhitespace)),
                let b = cssNumber(to.trimmingCharacters(in: .cssWhitespace))
            else { return nil }
            return formatNumber(max(0, a + (b - a) * p))

        case .fontWeight:
            guard let a = CSSFontWeight.absolute(from.trimmingCharacters(in: .cssWhitespace)),
                let b = CSSFontWeight.absolute(to.trimmingCharacters(in: .cssWhitespace))
            else { return nil }
            return formatNumber(min(1000, max(1, a + (b - a) * p)))

        case .fontWidth:
            guard let a = CSSFontWidth.number(from.trimmingCharacters(in: .cssWhitespace)),
                let b = CSSFontWidth.number(to.trimmingCharacters(in: .cssWhitespace))
            else { return nil }
            return formatNumber(max(0, a + (b - a) * p)) + "%"

        case .lineHeight:
            let fa = from.trimmingCharacters(in: .cssWhitespace)
            let tb = to.trimmingCharacters(in: .cssWhitespace)
            if let a = cssNumber(fa), let b = cssNumber(tb), a >= 0, b >= 0 {
                return formatNumber(max(0, a + (b - a) * p))
            }
            return interpolateLengthPercent(
                from: fa,
                to: tb,
                progress: p,
                nonNegative: true,
                context: context
            )

        case .length(let nonNegative, let allowsPercent):
            return interpolateLengthPercent(
                from: from,
                to: to,
                progress: p,
                nonNegative: nonNegative,
                allowsPercent: allowsPercent,
                context: context
            )

        case .borderWidth:
            guard let a = resolveBorderWidth(from, context: context),
                let b = resolveBorderWidth(to, context: context)
            else { return nil }
            return formatNumber(max(0, a + (b - a) * p)) + "px"

        case .borderRadius:
            return interpolateBorderRadius(from: from, to: to, progress: p, context: context)

        case .color:
            guard let a = resolveColor(from, context: context),
                let b = resolveColor(to, context: context)
            else { return nil }
            return serializeColor(interpolateColor(from: a, to: b, progress: p))

        case .transform:
            let fLower = from.trimmingCharacters(in: .cssWhitespace).lowercased()
            let tLower = to.trimmingCharacters(in: .cssWhitespace).lowercased()
            if fLower == "none" && tLower == "none" { return "none" }
            return TransformInterpolation.interpolate(from: from, to: to, progress: p, context: context)?
                .cssText

        case .translate:
            return TransformInterpolation.interpolateTranslate(
                from: from,
                to: to,
                progress: p,
                context: context
            )

        case .rotate:
            return TransformInterpolation.interpolateRotate(from: from, to: to, progress: p)

        case .scale:
            return TransformInterpolation.interpolateScale(from: from, to: to, progress: p)

        case .filter:
            return interpolateFilter(from: from, to: to, progress: p, context: context)

        case .boxShadow:
            return interpolateShadows(from: from, to: to, progress: p, isBoxShadow: true, context: context)

        case .textShadow:
            return interpolateShadows(from: from, to: to, progress: p, isBoxShadow: false, context: context)

        case .clipPath:
            return interpolateClipPath(from: from, to: to, progress: p, context: context)

        case .position(let multiLayer, let allowsZ):
            return interpolatePosition(
                from: from,
                to: to,
                progress: p,
                multiLayer: multiLayer,
                allowsZ: allowsZ,
                context: context
            )

        case .backgroundSize:
            return interpolateBackgroundSize(from: from, to: to, progress: p, context: context)

        case .visibility, .display, .discrete, .notAnimatable:
            return nil
        }
    }

    // MARK: - Visibility & Display

    private static func interpolateVisibility(from: String, to: String, progress p: Double) -> String {
        let f = from.trimmingCharacters(in: .cssWhitespace).lowercased()
        let t = to.trimmingCharacters(in: .cssWhitespace).lowercased()
        if f == t { return f }
        if f == "visible" || t == "visible" {
            if p <= 0 { return f }
            if p >= 1 { return t }
            return "visible"
        }
        return p < 0.5 ? f : t
    }

    private static func interpolateDisplay(from: String, to: String, progress p: Double) -> String {
        let f = from.trimmingCharacters(in: .cssWhitespace).lowercased()
        let t = to.trimmingCharacters(in: .cssWhitespace).lowercased()
        if f == t { return f }
        if f == "none" {
            return p <= 0 ? f : t
        }
        if t == "none" {
            return p >= 1 ? t : f
        }
        return p < 0.5 ? f : t
    }

    // MARK: - Lengths, Percentages & calc()

    struct LinearLengthPercent: Equatable {
        var px: Double
        var percent: Double
    }

    private static let nonLinearMathFunctions: [String] = [
        "min(", "max(", "clamp(", "round(", "mod(", "rem(", "abs(", "sign(",
        "sin(", "cos(", "tan(", "asin(", "acos(", "atan(", "atan2(",
        "sqrt(", "pow(", "hypot(", "log(", "exp(",
    ]

    private static func containsNonLinearMathFunction(_ lower: String) -> Bool {
        for fn in nonLinearMathFunctions {
            var searchStart = lower.startIndex
            while let range = lower.range(of: fn, range: searchStart..<lower.endIndex) {
                if range.lowerBound == lower.startIndex {
                    return true
                }
                let prev = lower[lower.index(before: range.lowerBound)]
                if !(prev.isLetter || prev.isNumber || prev == "-" || prev == "_") {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
    }

    static func parseLinearLengthPercent(
        _ raw: String,
        context: CSSInterpolationContext,
        allowsPercent: Bool = true
    ) -> LinearLengthPercent? {
        let text = raw.trimmingCharacters(in: .cssWhitespace)
        guard !text.isEmpty else { return nil }
        let hasPercent = text.contains("%")
        if !allowsPercent && hasPercent { return nil }
        let lower = text.lowercased()
        if lower == "normal" || lower == "auto" || lower == "none" || lower == "baseline" {
            return nil
        }
        if hasPercent && containsNonLinearMathFunction(lower) {
            return nil
        }
        // Reject bare non-zero unitless numbers for length properties.
        if let num = cssNumber(text) {
            return num == 0 ? LinearLengthPercent(px: 0, percent: 0) : nil
        }
        let lengths = context.cssLength
        guard let v0 = lengths.resolve(text, basis: 0), v0.isFinite,
            let v100 = lengths.resolve(text, basis: 100), v100.isFinite,
            let v200 = lengths.resolve(text, basis: 200), v200.isFinite
        else { return nil }
        let pct = v100 - v0
        // Confirm expression is affine in percentage basis (rejects non-linear min/max/clamp with %).
        guard abs((v200 - v100) - pct) < 1e-6 else { return nil }
        if !allowsPercent && abs(pct) > 1e-9 { return nil }
        return LinearLengthPercent(px: v0, percent: pct)
    }

    static func interpolateLengthPercent(
        from: String,
        to: String,
        progress p: Double,
        nonNegative: Bool,
        allowsPercent: Bool = true,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseLinearLengthPercent(from, context: context, allowsPercent: allowsPercent),
            let b = parseLinearLengthPercent(to, context: context, allowsPercent: allowsPercent)
        else { return nil }
        var px = a.px + (b.px - a.px) * p
        var pct = a.percent + (b.percent - a.percent) * p
        if abs(px) < 1e-9 { px = 0 }
        if abs(pct) < 1e-9 { pct = 0 }
        return formatLengthPercent(px: px, percent: pct, nonNegative: nonNegative)
    }

    private static func formatLengthPercent(px: Double, percent: Double, nonNegative: Bool) -> String {
        if percent == 0 {
            let v = nonNegative ? max(0, px) : px
            return formatNumber(v) + "px"
        }
        if px == 0 {
            let v = nonNegative ? max(0, percent) : percent
            return formatNumber(v) + "%"
        }
        let sign = px >= 0 ? " + " : " - "
        return "calc(\(formatNumber(percent))%\(sign)\(formatNumber(abs(px)))px)"
    }

    private static func resolveBorderWidth(_ raw: String, context: CSSInterpolationContext) -> Double? {
        let lower = raw.trimmingCharacters(in: .cssWhitespace).lowercased()
        switch lower {
        case "thin": return 1
        case "medium": return 3
        case "thick": return 5
        default:
            guard !lower.contains("%") else { return nil }
            return context.cssLength.resolve(lower, basis: 0).map { max(0, $0) }
        }
    }

    private static func interpolateBorderRadius(
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        let fa = splitWhitespace(from)
        let tb = splitWhitespace(to)
        guard (1...2).contains(fa.count), (1...2).contains(tb.count) else { return nil }
        let fx = fa[0]
        let fy = fa.count == 2 ? fa[1] : fa[0]
        let tx = tb[0]
        let ty = tb.count == 2 ? tb[1] : tb[0]
        guard
            let rx = interpolateLengthPercent(
                from: fx,
                to: tx,
                progress: p,
                nonNegative: true,
                context: context
            ),
            let ry = interpolateLengthPercent(
                from: fy,
                to: ty,
                progress: p,
                nonNegative: true,
                context: context
            )
        else { return nil }
        return rx == ry ? rx : "\(rx) \(ry)"
    }

    // MARK: - Color Resolution

    private static func resolveColor(_ raw: String, context: CSSInterpolationContext) -> SIMD4<Float>? {
        let trimmed = raw.trimmingCharacters(in: .cssWhitespace)
        if trimmed.lowercased() == "currentcolor" {
            return context.currentColor ?? SIMD4<Float>(0, 0, 0, 1)
        }
        return parseColor(trimmed)
    }

    // MARK: - Filters (CSS Filter Effects 1 §9)

    private enum FilterOp {
        case blur(Double)  // px >= 0
        case brightness(Double)  // >= 0
        case contrast(Double)  // >= 0
        case grayscale(Double)  // 0...1
        case hueRotate(Double)  // raw deg
        case invert(Double)  // 0...1
        case opacity(Double)  // 0...1
        case saturate(Double)  // >= 0
        case sepia(Double)  // 0...1
        case dropShadow(offsetX: Double, offsetY: Double, blur: Double, color: SIMD4<Float>)

        var lacuna: FilterOp {
            switch self {
            case .blur: return .blur(0)
            case .brightness: return .brightness(1)
            case .contrast: return .contrast(1)
            case .grayscale: return .grayscale(0)
            case .hueRotate: return .hueRotate(0)
            case .invert: return .invert(0)
            case .opacity: return .opacity(1)
            case .saturate: return .saturate(1)
            case .sepia: return .sepia(0)
            case .dropShadow: return .dropShadow(offsetX: 0, offsetY: 0, blur: 0, color: .zero)
            }
        }

        func interpolate(to other: FilterOp, progress p: Double) -> FilterOp? {
            switch (self, other) {
            case (.blur(let a), .blur(let b)):
                return .blur(max(0, a + (b - a) * p))
            case (.brightness(let a), .brightness(let b)):
                return .brightness(max(0, a + (b - a) * p))
            case (.contrast(let a), .contrast(let b)):
                return .contrast(max(0, a + (b - a) * p))
            case (.grayscale(let a), .grayscale(let b)):
                return .grayscale(clamp01(a + (b - a) * p))
            case (.hueRotate(let a), .hueRotate(let b)):
                return .hueRotate(a + (b - a) * p)
            case (.invert(let a), .invert(let b)):
                return .invert(clamp01(a + (b - a) * p))
            case (.opacity(let a), .opacity(let b)):
                return .opacity(clamp01(a + (b - a) * p))
            case (.saturate(let a), .saturate(let b)):
                return .saturate(max(0, a + (b - a) * p))
            case (.sepia(let a), .sepia(let b)):
                return .sepia(clamp01(a + (b - a) * p))
            case (.dropShadow(let ax, let ay, let ab, let ac), .dropShadow(let bx, let by, let bb, let bc)):
                return .dropShadow(
                    offsetX: ax + (bx - ax) * p,
                    offsetY: ay + (by - ay) * p,
                    blur: max(0, ab + (bb - ab) * p),
                    color: CSSInterpolation.interpolateColor(from: ac, to: bc, progress: p)
                )
            default:
                return nil
            }
        }

        var cssText: String {
            switch self {
            case .blur(let v): return "blur(\(formatNumber(v))px)"
            case .brightness(let v): return "brightness(\(formatNumber(v)))"
            case .contrast(let v): return "contrast(\(formatNumber(v)))"
            case .grayscale(let v): return "grayscale(\(formatNumber(v)))"
            case .hueRotate(let v): return "hue-rotate(\(formatNumber(v))deg)"
            case .invert(let v): return "invert(\(formatNumber(v)))"
            case .opacity(let v): return "opacity(\(formatNumber(v)))"
            case .saturate(let v): return "saturate(\(formatNumber(v)))"
            case .sepia(let v): return "sepia(\(formatNumber(v)))"
            case .dropShadow(let x, let y, let b, let c):
                return
                    "drop-shadow(\(CSSInterpolation.serializeColor(c)) \(formatNumber(x))px \(formatNumber(y))px \(formatNumber(b))px)"
            }
        }
    }

    private static func parseFilterList(
        _ source: String,
        context: CSSInterpolationContext
    ) -> [FilterOp]? {
        let input = CSSComponentScanner.strippingComments(source).trimmingCharacters(in: .cssWhitespace)
        if input.isEmpty || input.lowercased() == "none" { return [] }
        var index = input.startIndex
        var ops: [FilterOp] = []
        while index < input.endIndex {
            while index < input.endIndex, isCSSWhitespace(input[index]) {
                index = input.index(after: index)
            }
            if index >= input.endIndex { break }
            let start = index
            while index < input.endIndex,
                input[index].isLetter || input[index].isNumber || input[index] == "-"
            {
                index = input.index(after: index)
            }
            guard index > start, index < input.endIndex, input[index] == "(",
                let close = matchingParen(in: input, from: index)
            else { return nil }
            let name = input[start..<index].lowercased()
            let arg = input[input.index(after: index)..<close].trimmingCharacters(in: .cssWhitespace)
            guard let op = parseFilterOp(name: name, argument: arg, context: context) else { return nil }
            ops.append(op)
            index = input.index(after: close)
        }
        return ops.isEmpty ? nil : ops
    }

    private static func parseFilterOp(
        name: String,
        argument: String,
        context: CSSInterpolationContext
    ) -> FilterOp? {
        switch name {
        case "blur":
            if argument.isEmpty { return .blur(0) }
            guard !argument.contains("%"), let px = context.cssLength.resolve(argument, basis: 0), px >= 0
            else { return nil }
            return .blur(px)
        case "hue-rotate":
            if argument.isEmpty { return .hueRotate(0) }
            guard let deg = cssRawAngle(argument) else { return nil }
            return .hueRotate(deg)
        case "drop-shadow":
            guard let shadow = parseSingleShadow(argument, isBoxShadow: false, context: context) else {
                return nil
            }
            return .dropShadow(
                offsetX: shadow.offsetX,
                offsetY: shadow.offsetY,
                blur: shadow.blur,
                color: shadow.color
            )
        case "brightness", "contrast", "grayscale", "invert", "opacity", "saturate", "sepia":
            let value: Double
            if argument.isEmpty {
                value = 1
            } else if argument.hasSuffix("%") {
                guard let n = cssNumber(String(argument.dropLast())), n >= 0 else { return nil }
                value = n / 100
            } else {
                guard let n = cssNumber(argument), n >= 0 else { return nil }
                value = n
            }
            switch name {
            case "brightness": return .brightness(value)
            case "contrast": return .contrast(value)
            case "grayscale": return .grayscale(min(1, value))
            case "invert": return .invert(min(1, value))
            case "opacity": return .opacity(min(1, value))
            case "saturate": return .saturate(value)
            case "sepia": return .sepia(min(1, value))
            default: return nil
            }
        default:
            return nil
        }
    }

    private static func interpolateFilter(
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        guard var a = parseFilterList(from, context: context),
            var b = parseFilterList(to, context: context)
        else { return nil }
        if a.isEmpty && b.isEmpty { return "none" }
        while a.count < b.count { a.append(b[a.count].lacuna) }
        while b.count < a.count { b.append(a[b.count].lacuna) }
        var out: [String] = []
        out.reserveCapacity(a.count)
        for (lhs, rhs) in zip(a, b) {
            guard let interpolated = lhs.interpolate(to: rhs, progress: p) else { return nil }
            out.append(interpolated.cssText)
        }
        return out.joined(separator: " ")
    }

    // MARK: - Box-Shadow & Text-Shadow

    private struct ParsedShadow {
        var inset: Bool
        var offsetX: Double
        var offsetY: Double
        var blur: Double
        var spread: Double
        var color: SIMD4<Float>
    }

    private static func parseShadowList(
        _ source: String,
        isBoxShadow: Bool,
        context: CSSInterpolationContext
    ) -> [ParsedShadow]? {
        let trimmed = CSSComponentScanner.strippingComments(source).trimmingCharacters(in: .cssWhitespace)
        if trimmed.isEmpty || trimmed.lowercased() == "none" { return [] }
        let entries = CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true)
        var result: [ParsedShadow] = []
        for entry in entries {
            guard let shadow = parseSingleShadow(entry, isBoxShadow: isBoxShadow, context: context) else {
                return nil
            }
            result.append(shadow)
        }
        return result
    }

    private static func parseSingleShadow(
        _ entry: String,
        isBoxShadow: Bool,
        context: CSSInterpolationContext
    ) -> ParsedShadow? {
        let tokens = splitWhitespace(entry)
        guard !tokens.isEmpty else { return nil }
        var inset = false
        var color: SIMD4<Float>?
        var lengths: [Double] = []
        let cssLength = context.cssLength

        for token in tokens {
            let lower = token.lowercased()
            if isBoxShadow && lower == "inset" {
                guard !inset else { return nil }
                inset = true
            } else if !lower.contains("%"), let px = cssLength.resolve(token, basis: 0) {
                lengths.append(px)
            } else if let c = resolveColor(token, context: context) {
                guard color == nil else { return nil }
                color = c
            } else {
                return nil
            }
        }
        let maxLengths = isBoxShadow ? 4 : 3
        guard (2...maxLengths).contains(lengths.count) else { return nil }
        let blur = lengths.count > 2 ? lengths[2] : 0
        guard blur >= 0 else { return nil }
        let spread = isBoxShadow && lengths.count > 3 ? lengths[3] : 0
        return ParsedShadow(
            inset: inset,
            offsetX: lengths[0],
            offsetY: lengths[1],
            blur: blur,
            spread: spread,
            color: color ?? context.currentColor ?? SIMD4<Float>(0, 0, 0, 1)
        )
    }

    private static func serializeShadow(_ shadow: ParsedShadow, isBoxShadow: Bool) -> String {
        let color = serializeColor(shadow.color)
        if isBoxShadow {
            let suffix = shadow.inset ? " inset" : ""
            return
                "\(color) \(formatNumber(shadow.offsetX))px \(formatNumber(shadow.offsetY))px \(formatNumber(shadow.blur))px \(formatNumber(shadow.spread))px\(suffix)"
        }
        return
            "\(color) \(formatNumber(shadow.offsetX))px \(formatNumber(shadow.offsetY))px \(formatNumber(shadow.blur))px"
    }

    private static func canonicalShadowList(
        _ source: String,
        isBoxShadow: Bool,
        context: CSSInterpolationContext
    ) -> String? {
        guard let list = parseShadowList(source, isBoxShadow: isBoxShadow, context: context) else {
            return nil
        }
        if list.isEmpty { return "none" }
        return list.map { serializeShadow($0, isBoxShadow: isBoxShadow) }.joined(separator: ", ")
    }

    private static func interpolateShadows(
        from: String,
        to: String,
        progress p: Double,
        isBoxShadow: Bool,
        context: CSSInterpolationContext
    ) -> String? {
        guard var a = parseShadowList(from, isBoxShadow: isBoxShadow, context: context),
            var b = parseShadowList(to, isBoxShadow: isBoxShadow, context: context)
        else { return nil }
        if a.isEmpty && b.isEmpty { return "none" }
        while a.count < b.count {
            let template = b[a.count]
            a.append(
                ParsedShadow(
                    inset: template.inset,
                    offsetX: 0,
                    offsetY: 0,
                    blur: 0,
                    spread: 0,
                    color: SIMD4<Float>(0, 0, 0, 0)
                )
            )
        }
        while b.count < a.count {
            let template = a[b.count]
            b.append(
                ParsedShadow(
                    inset: template.inset,
                    offsetX: 0,
                    offsetY: 0,
                    blur: 0,
                    spread: 0,
                    color: SIMD4<Float>(0, 0, 0, 0)
                )
            )
        }
        var out: [String] = []
        for (lhs, rhs) in zip(a, b) {
            guard lhs.inset == rhs.inset else { return nil }
            let interpolated = ParsedShadow(
                inset: lhs.inset,
                offsetX: lhs.offsetX + (rhs.offsetX - lhs.offsetX) * p,
                offsetY: lhs.offsetY + (rhs.offsetY - lhs.offsetY) * p,
                blur: max(0, lhs.blur + (rhs.blur - lhs.blur) * p),
                spread: lhs.spread + (rhs.spread - lhs.spread) * p,
                color: interpolateColor(from: lhs.color, to: rhs.color, progress: p)
            )
            out.append(serializeShadow(interpolated, isBoxShadow: isBoxShadow))
        }
        return out.joined(separator: ", ")
    }

    // MARK: - clip-path: inset(...)

    private static func interpolateClipPath(
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseInsetClipPath(from), let b = parseInsetClipPath(to),
            a.referenceBox == b.referenceBox
        else { return nil }
        guard
            let top = interpolateLengthPercent(
                from: a.top,
                to: b.top,
                progress: p,
                nonNegative: false,
                context: context
            ),
            let right = interpolateLengthPercent(
                from: a.right,
                to: b.right,
                progress: p,
                nonNegative: false,
                context: context
            ),
            let bottom = interpolateLengthPercent(
                from: a.bottom,
                to: b.bottom,
                progress: p,
                nonNegative: false,
                context: context
            ),
            let left = interpolateLengthPercent(
                from: a.left,
                to: b.left,
                progress: p,
                nonNegative: false,
                context: context
            )
        else { return nil }

        var inner = collapseQuad([top, right, bottom, left]).joined(separator: " ")
        if a.round != nil || b.round != nil {
            let ra = a.round ?? ["0px", "0px", "0px", "0px"]
            let rb = b.round ?? ["0px", "0px", "0px", "0px"]
            var radii: [String] = []
            for (lr, rr) in zip(ra, rb) {
                guard
                    let v = interpolateLengthPercent(
                        from: lr,
                        to: rr,
                        progress: p,
                        nonNegative: true,
                        context: context
                    )
                else { return nil }
                radii.append(v)
            }
            if !radii.allSatisfy({ $0 == "0px" || $0 == "0%" }) {
                inner += " round " + collapseQuad(radii).joined(separator: " ")
            }
        }
        if let box = a.referenceBox {
            return "inset(\(inner)) \(box)"
        }
        return "inset(\(inner))"
    }

    private static func collapseQuad(_ values: [String]) -> [String] {
        guard values.count == 4 else { return values }
        let (t, r, b, l) = (values[0], values[1], values[2], values[3])
        if l != r { return [t, r, b, l] }
        if b != t { return [t, r, b] }
        if r != t { return [t, r] }
        return [t]
    }

    private struct ParsedInsetClipPath {
        var referenceBox: String?
        var top: String
        var right: String
        var bottom: String
        var left: String
        var round: [String]?
    }

    private static func parseInsetClipPath(_ source: String) -> ParsedInsetClipPath? {
        let components = splitWhitespace(source)
        guard (1...2).contains(components.count),
            let shape = components.first(where: { $0.lowercased().hasPrefix("inset(") }),
            let open = shape.firstIndex(of: "("),
            matchingParen(in: shape, from: open) == shape.index(before: shape.endIndex)
        else { return nil }

        var refBox: String?
        if components.count == 2 {
            guard let box = components.first(where: { $0 != shape }) else { return nil }
            let lower = box.lowercased()
            let validBoxes: Set<String> = [
                "margin-box", "border-box", "padding-box", "content-box",
                "fill-box", "stroke-box", "view-box", "half-border-box",
            ]
            guard validBoxes.contains(lower) else { return nil }
            refBox = lower == "border-box" ? nil : lower
        }

        let inner = String(shape[shape.index(after: open)..<shape.index(before: shape.endIndex)])
        let tokens = splitWhitespace(inner)
        if let roundIdx = tokens.firstIndex(where: { $0.lowercased() == "round" }) {
            let offsetTokens = Array(tokens[..<roundIdx])
            let roundTokens = Array(tokens[(roundIdx + 1)...])
            guard (1...4).contains(offsetTokens.count), offsetTokens.allSatisfy(CSSLength.accepts),
                (1...4).contains(roundTokens.count), roundTokens.allSatisfy(CSSLength.accepts)
            else { return nil }
            let sides = expandedQuad(offsetTokens)
            return ParsedInsetClipPath(
                referenceBox: refBox,
                top: sides[0],
                right: sides[1],
                bottom: sides[2],
                left: sides[3],
                round: expandedQuad(roundTokens)
            )
        }
        guard (1...4).contains(tokens.count), tokens.allSatisfy(CSSLength.accepts) else { return nil }
        let sides = expandedQuad(tokens)
        return ParsedInsetClipPath(
            referenceBox: refBox,
            top: sides[0],
            right: sides[1],
            bottom: sides[2],
            left: sides[3],
            round: nil
        )
    }

    // MARK: - Positions (background-position, transform-origin, object-position)

    private struct ParsedPosition {
        var x: LinearLengthPercent
        var y: LinearLengthPercent
        var z: Double?
    }

    private static func parseSinglePosition(
        _ value: String,
        allowsZ: Bool,
        context: CSSInterpolationContext
    ) -> ParsedPosition? {
        var tokens = splitWhitespace(value)
        guard !tokens.isEmpty else { return nil }
        var z: Double?
        if allowsZ {
            guard (1...3).contains(tokens.count) else { return nil }
            if tokens.count == 3 {
                let last = tokens.removeLast()
                guard !last.contains("%"), let pz = context.cssLength.resolve(last, basis: 0) else {
                    return nil
                }
                z = pz
            }
        } else {
            guard (1...4).contains(tokens.count) else { return nil }
        }

        func edgeCoordinate(_ edge: String, offset: String?) -> LinearLengthPercent? {
            let base: LinearLengthPercent
            let invert: Bool
            switch edge {
            case "left", "top":
                base = LinearLengthPercent(px: 0, percent: 0)
                invert = false
            case "center":
                guard offset == nil else { return nil }
                return LinearLengthPercent(px: 0, percent: 50)
            case "right", "bottom":
                base = LinearLengthPercent(px: 0, percent: 100)
                invert = true
            default:
                return nil
            }
            guard let offset else { return base }
            guard let delta = parseLinearLengthPercent(offset, context: context) else { return nil }
            return invert
                ? LinearLengthPercent(px: base.px - delta.px, percent: base.percent - delta.percent)
                : LinearLengthPercent(px: base.px + delta.px, percent: base.percent + delta.percent)
        }

        if tokens.count <= 2 {
            let t0 = tokens[0].lowercased()
            let t1 = tokens.count == 2 ? tokens[1].lowercased() : nil
            let horiz: Set<String> = ["left", "right"]
            let vert: Set<String> = ["top", "bottom"]

            if let t1 {
                var first = t0
                var second = t1
                if vert.contains(first) || horiz.contains(second) {
                    guard
                        (vert.contains(first) || first == "center")
                            && (horiz.contains(second) || second == "center")
                    else { return nil }
                    swap(&first, &second)
                }
                let x =
                    edgeCoordinate(first, offset: nil) ?? parseLinearLengthPercent(first, context: context)
                let y =
                    edgeCoordinate(second, offset: nil) ?? parseLinearLengthPercent(second, context: context)
                guard let x, let y else { return nil }
                return ParsedPosition(x: x, y: y, z: z)
            } else {
                if vert.contains(t0) {
                    guard let y = edgeCoordinate(t0, offset: nil) else { return nil }
                    return ParsedPosition(x: LinearLengthPercent(px: 0, percent: 50), y: y, z: z)
                }
                let x = edgeCoordinate(t0, offset: nil) ?? parseLinearLengthPercent(t0, context: context)
                guard let x else { return nil }
                return ParsedPosition(x: x, y: LinearLengthPercent(px: 0, percent: 50), z: z)
            }
        }

        // 3 or 4 token edge-offset syntax.
        var idx = 0
        var x: LinearLengthPercent?
        var y: LinearLengthPercent?
        var centerCount = 0
        while idx < tokens.count {
            let edge = tokens[idx].lowercased()
            idx += 1
            var offset: String?
            if idx < tokens.count
                && !["left", "right", "top", "bottom", "center"].contains(tokens[idx].lowercased())
            {
                offset = tokens[idx]
                idx += 1
            }
            guard let coord = edgeCoordinate(edge, offset: offset) else { return nil }
            switch edge {
            case "left", "right":
                guard x == nil else { return nil }
                x = coord
            case "top", "bottom":
                guard y == nil else { return nil }
                y = coord
            case "center":
                centerCount += 1
            default:
                return nil
            }
        }
        let center = LinearLengthPercent(px: 0, percent: 50)
        for _ in 0..<centerCount {
            if x == nil {
                x = center
            } else if y == nil {
                y = center
            } else {
                return nil
            }
        }
        guard let finalX = x, let finalY = y else { return nil }
        return ParsedPosition(x: finalX, y: finalY, z: z)
    }

    private static func interpolatePosition(
        from: String,
        to: String,
        progress p: Double,
        multiLayer: Bool,
        allowsZ: Bool,
        context: CSSInterpolationContext
    ) -> String? {
        let aItems = multiLayer ? splitTopLevel(from, separator: ",") : [from]
        let bItems = multiLayer ? splitTopLevel(to, separator: ",") : [to]
        guard !aItems.isEmpty, !bItems.isEmpty else { return nil }
        let count = lcm(aItems.count, bItems.count)
        var out: [String] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            guard let pa = parseSinglePosition(aItems[i % aItems.count], allowsZ: allowsZ, context: context),
                let pb = parseSinglePosition(bItems[i % bItems.count], allowsZ: allowsZ, context: context)
            else { return nil }
            let x = formatLengthPercent(
                px: pa.x.px + (pb.x.px - pa.x.px) * p,
                percent: pa.x.percent + (pb.x.percent - pa.x.percent) * p,
                nonNegative: false
            )
            let y = formatLengthPercent(
                px: pa.y.px + (pb.y.px - pa.y.px) * p,
                percent: pa.y.percent + (pb.y.percent - pa.y.percent) * p,
                nonNegative: false
            )
            if allowsZ && (pa.z != nil || pb.z != nil) {
                let za = pa.z ?? 0
                let zb = pb.z ?? 0
                let z = za + (zb - za) * p
                if abs(z) > 1e-9 {
                    out.append("\(x) \(y) \(formatNumber(z))px")
                    continue
                }
            }
            out.append("\(x) \(y)")
        }
        return out.joined(separator: ", ")
    }

    // MARK: - background-size

    private enum SizeDimension {
        case auto
        case length(LinearLengthPercent)
    }

    private enum ParsedBgSize {
        case keyword(String)  // cover or contain
        case dimensions(SizeDimension, SizeDimension)
    }

    private static func parseBgSize(_ value: String, context: CSSInterpolationContext) -> ParsedBgSize? {
        let tokens = splitWhitespace(value)
        guard (1...2).contains(tokens.count) else { return nil }
        let first = tokens[0].lowercased()
        if tokens.count == 1 && (first == "cover" || first == "contain") {
            return .keyword(first)
        }
        func dim(_ token: String) -> SizeDimension? {
            if token.lowercased() == "auto" { return .auto }
            return parseLinearLengthPercent(token, context: context).map(SizeDimension.length)
        }
        guard let w = dim(tokens[0]) else { return nil }
        let h = tokens.count == 2 ? dim(tokens[1]) : .auto
        guard let h else { return nil }
        return .dimensions(w, h)
    }

    private static func interpolateBackgroundSize(
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        let aItems = splitTopLevel(from, separator: ",")
        let bItems = splitTopLevel(to, separator: ",")
        guard !aItems.isEmpty, !bItems.isEmpty else { return nil }
        let count = lcm(aItems.count, bItems.count)
        var out: [String] = []
        for i in 0..<count {
            guard let sa = parseBgSize(aItems[i % aItems.count], context: context),
                let sb = parseBgSize(bItems[i % bItems.count], context: context)
            else { return nil }
            switch (sa, sb) {
            case (.keyword(let ka), .keyword(let kb)) where ka == kb:
                out.append(ka)
            case (.dimensions(let wa, let ha), .dimensions(let wb, let hb)):
                guard let w = interpolateSizeDim(wa, wb, progress: p),
                    let h = interpolateSizeDim(ha, hb, progress: p)
                else { return nil }
                out.append(h == "auto" ? w : "\(w) \(h)")
            default:
                return nil
            }
        }
        return out.joined(separator: ", ")
    }

    private static func interpolateSizeDim(
        _ a: SizeDimension,
        _ b: SizeDimension,
        progress p: Double
    ) -> String? {
        switch (a, b) {
        case (.auto, .auto): return "auto"
        case (.length(let la), .length(let lb)):
            return formatLengthPercent(
                px: la.px + (lb.px - la.px) * p,
                percent: la.percent + (lb.percent - la.percent) * p,
                nonNegative: true
            )
        default:
            return nil
        }
    }

    // MARK: - Utilities

    private static func clamp01(_ value: Double) -> Double { min(1, max(0, value)) }

    private static func formatNumber(_ value: Double) -> String {
        let v = abs(value) < 1e-12 ? 0 : value
        if abs(v - v.rounded()) < 1e-9, let integer = Int(exactly: v.rounded()) {
            return String(integer)
        }
        return String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), v)
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var x = abs(a)
        var y = abs(b)
        while y != 0 {
            let t = x % y
            x = y
            y = t
        }
        return max(1, x)
    }

    private static func lcm(_ a: Int, _ b: Int) -> Int {
        (a / gcd(a, b)) * b
    }
}
