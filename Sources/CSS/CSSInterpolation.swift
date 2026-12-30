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
    /// The size that relative values of `font-size` refer to.
    package var parentFontSize: Double
    /// The family decides the sizes of the `font-size` keywords.
    package var fontFamily: String?
    var registrations: [String: PropertyRegistration] = [:]

    package init(
        fontSize: Double = 16,
        rootFontSize: Double = 16,
        viewport: CGSize = CGSize(width: 800, height: 600),
        referenceBox: CGSize = .zero,
        currentColor: SIMD4<Float>? = nil,
        zeroAdvance: Double? = nil,
        parentFontSize: Double = 16,
        fontFamily: String? = nil
    ) {
        self.fontSize = fontSize
        self.rootFontSize = rootFontSize
        self.viewport = viewport
        self.referenceBox = referenceBox
        self.currentColor = currentColor
        self.zeroAdvance = zeroAdvance
        self.parentFontSize = parentFontSize
        self.fontFamily = fontFamily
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
        case zoom  // non-negative number or percentage (100% == 1)
        case aspectRatio  // log-ratio interpolation for matching <ratio> / auto <ratio>
        case fontWeight  // 1...1000
        case fontWidth  // percentage >= 0
        case fontSizeAdjust  // matching metric basis + non-negative number
        case fontVariations  // numbers for the same axes
        case lineHeight  // unitless number OR length/percentage >= 0
        case length(nonNegative: Bool, allowsPercent: Bool)
        case borderWidth  // length >= 0 + thin/medium/thick
        case borderRadius  // 1 or 2 non-negative length-percentages
        case borderSpacing  // 1 or 2 non-negative lengths (no percentages)
        case svgLength(nonNegative: Bool)  // <length-percentage> or SVG user-unit <number>
        case dashArray  // repeatable list of non-negative SVG lengths/percentages (`none` discrete)
        case offsetRotate  // matching auto/reverse + angle or bare angle
        case offsetPath  // ray() + basic shapes / path() / shape()
        case objectViewBox  // inset() / rect() / xywh() without round
        case overflowClipMargin  // matching <visual-box> + non-negative <length>
        case borderImageSlice  // 4-side <number> | <percentage> + matching fill
        case borderImageWidth  // 4-side <length-percentage> | <number> | auto
        case borderImageOutset  // 4-side <length> | <number>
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
        case positionAxis(CSSPositionAxis.Axis)
        case backgroundSize
        case backgroundImage
        case gridTrackList
        case visibility
        case display
        case notAnimatable
        case discrete
    }

    private static func propertyType(
        for rawName: String,
        context: CSSInterpolationContext? = nil
    ) -> PropertyType {
        let name = canonicalCSSProperty(rawName)
        if name.hasPrefix("--") {
            // CSS Properties and Values API §2.5. A single <length> can use
            // signed length arithmetic. Lists and alternatives have different rules.
            if case .typed(let components) = context?.registrations[name]?.syntax,
                components.count == 1, components[0].kind == .length, components[0].multiplier == .single
            {
                return .length(nonNegative: false, allowsPercent: false)
            }
            return .discrete
        }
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
        case "zoom":
            return .zoom
        case "aspect-ratio":
            return .aspectRatio
        case "font-weight":
            return .fontWeight
        case "font-width":
            return .fontWidth
        case "font-size-adjust":
            return .fontSizeAdjust
        case "font-variation-settings":
            return .fontVariations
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
            "scroll-margin-top", "scroll-margin-right",
            "scroll-margin-bottom", "scroll-margin-left",
            "offset-distance":
            return .length(nonNegative: false, allowsPercent: true)
        case "stroke-dashoffset", "cx", "cy", "x", "y":
            return .svgLength(nonNegative: false)
        case "r", "rx", "ry":
            return .svgLength(nonNegative: true)
        case "stroke-dasharray":
            return .dashArray
        case "border-spacing":
            return .borderSpacing
        case "offset-rotate":
            return .offsetRotate
        case "offset-path":
            return .offsetPath
        case "object-view-box":
            return .objectViewBox
        case "overflow-clip-margin":
            return .overflowClipMargin
        case "border-image-slice":
            return .borderImageSlice
        case "border-image-width":
            return .borderImageWidth
        case "border-image-outset":
            return .borderImageOutset
        case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
            "outline-width", "column-rule-width", "text-decoration-thickness",
            "-webkit-text-stroke-width":
            return .borderWidth
        case "border-top-left-radius", "border-top-right-radius",
            "border-bottom-right-radius", "border-bottom-left-radius":
            return .borderRadius
        case "color", "background-color",
            "border-top-color", "border-right-color", "border-bottom-color", "border-left-color",
            "outline-color", "text-decoration-color", "text-emphasis-color", "column-rule-color",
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
        case "background-position-x", "-webkit-mask-position-x":
            return .positionAxis(.horizontal)
        case "background-position-y", "-webkit-mask-position-y":
            return .positionAxis(.vertical)
        case "background-position", "mask-position":
            return .position(multiLayer: true, allowsZ: false)
        case "transform-origin":
            return .position(multiLayer: false, allowsZ: true)
        case "perspective-origin", "object-position", "offset-anchor", "offset-position":
            return .position(multiLayer: false, allowsZ: false)
        case "background-size", "mask-size":
            return .backgroundSize
        case "background-image":
            return .backgroundImage
        case "grid-template-rows", "grid-template-columns":
            return .gridTrackList
        case "visibility":
            return .visibility
        case "display", "overlay":
            // Both retain the non-none endpoint through the entire open interval.
            return .display
        default:
            return .discrete
        }
    }

    static func isOpacity(_ property: String) -> Bool {
        if case .unitNumber = propertyType(for: property) { return true }
        return false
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
        case "opacity", "fill-opacity", "stroke-opacity", "flood-opacity", "stop-opacity", "flex-shrink",
            "border-image-width", "zoom":
            return "1"
        case "flex-grow", "order", "border-image-outset":
            return "0"
        case "tab-size":
            return "8"
        case "stroke-miterlimit":
            return "4"
        case "font-weight":
            return "400"
        case "font-width", "border-image-slice":
            return "100%"
        case "font-size":
            return "16px"
        case "line-height", "letter-spacing", "word-spacing", "row-gap", "column-gap",
            "font-variation-settings":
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
            "outline-color", "text-decoration-color", "text-emphasis-color", "column-rule-color":
            return "currentcolor"
        case "border-top-width", "border-right-width", "border-bottom-width", "border-left-width",
            "outline-width", "column-rule-width":
            return "3px"
        case "margin-top", "margin-right", "margin-bottom", "margin-left",
            "padding-top", "padding-right", "padding-bottom", "padding-left",
            "border-top-left-radius", "border-top-right-radius",
            "border-bottom-right-radius", "border-bottom-left-radius",
            "border-spacing", "outline-offset", "text-indent",
            "scroll-margin-top", "scroll-margin-right", "scroll-margin-bottom", "scroll-margin-left",
            "scroll-padding-top", "scroll-padding-right", "scroll-padding-bottom", "scroll-padding-left":
            return "0px"
        case "stroke-width":
            return "1px"
        case "offset-distance", "stroke-dashoffset", "cx", "cy", "x", "y", "r", "overflow-clip-margin",
            "-webkit-text-stroke-width":
            return "0px"
        case "offset-rotate":
            return "auto"
        case "offset-position":
            return "normal"
        case "background-position-x", "background-position-y",
            "-webkit-mask-position-x", "-webkit-mask-position-y":
            return "0%"
        case "background-position", "mask-position":
            return "0% 0%"
        case "transform-origin", "perspective-origin", "object-position":
            return "50% 50%"
        case "width", "height", "min-width", "min-height", "top", "right", "bottom", "left",
            "z-index", "flex-basis", "column-count", "column-width", "background-size", "mask-size",
            "caret-color", "accent-color", "text-decoration-thickness", "text-underline-offset",
            "offset-anchor", "rx", "ry", "aspect-ratio":
            return "auto"
        case "transform", "translate", "rotate", "scale", "filter", "backdrop-filter",
            "box-shadow", "text-shadow", "clip-path", "offset-path", "object-view-box", "overlay",
            "max-width", "max-height", "perspective",
            "background-image", "list-style-image", "counter-reset", "counter-increment", "counter-set",
            "stroke", "stroke-dasharray", "border-top-style", "border-right-style",
            "border-bottom-style", "border-left-style", "outline-style", "text-decoration-line",
            "grid-template-rows", "grid-template-columns", "font-size-adjust":
            return "none"
        case "vertical-align":
            return "baseline"
        case "list-style-type":
            return "disc"
        case "list-style-position":
            return "outside"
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
        let type = propertyType(for: property, context: context)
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
        let type = propertyType(for: property, context: context)
        switch type {
        case .unitNumber:
            guard let va = normalizedComponent(a), let vb = normalizedComponent(b) else { return false }
            return abs(va - vb) < 1e-9
        case .integer, .nonNegativeNumber:
            guard let va = cssNumber(a), let vb = cssNumber(b) else { return false }
            return abs(va - vb) < 1e-9
        case .zoom:
            guard let va = parseZoom(a), let vb = parseZoom(b) else { return false }
            return abs(va - vb) < 1e-9
        case .aspectRatio:
            return aspectRatiosEqual(a, b)
        case .fontWeight:
            guard let va = CSSFontWeight.absolute(a), let vb = CSSFontWeight.absolute(b) else { return false }
            return abs(va - vb) < 1e-9
        case .fontWidth:
            guard let va = CSSFontWidth.number(a), let vb = CSSFontWidth.number(b) else { return false }
            return abs(va - vb) < 1e-9
        case .fontSizeAdjust:
            return fontSizeAdjustsEqual(a, b)
        case .fontVariations:
            return CSSFontSetting.computed(a, as: .variation) == CSSFontSetting.computed(b, as: .variation)
        case .positionAxis(let axis):
            let first = splitTopLevel(a, separator: ",")
            let second = splitTopLevel(b, separator: ",")
            guard first.count == second.count else { return false }
            return zip(first, second).allSatisfy { x, y in
                guard let lhs = positionOffset(x, axis: axis, context: context),
                    let rhs = positionOffset(y, axis: axis, context: context)
                else { return false }
                return linearLengthsEqual(lhs, rhs)
            }
        case .length(_, let allowsPercent):
            if let la = parseLinearLengthPercent(a, context: context, allowsPercent: allowsPercent),
                let lb = parseLinearLengthPercent(b, context: context, allowsPercent: allowsPercent)
            {
                return abs(la.px - lb.px) < 1e-9 && abs(la.percent - lb.percent) < 1e-9
            }
            return a.lowercased() == b.lowercased()
        case .svgLength:
            if let la = parseSVGLength(a, context: context),
                let lb = parseSVGLength(b, context: context)
            {
                return abs(la.px - lb.px) < 1e-9 && abs(la.percent - lb.percent) < 1e-9
            }
            return a.lowercased() == b.lowercased()
        case .dashArray:
            if let da = parseDashArray(a, context: context),
                let db = parseDashArray(b, context: context),
                let count = safeLCM(da.count, db.count)
            {
                for index in 0..<count {
                    let la = da[index % da.count]
                    let lb = db[index % db.count]
                    if abs(la.px - lb.px) >= 1e-9 || abs(la.percent - lb.percent) >= 1e-9 {
                        return false
                    }
                }
                return true
            }
            return a.lowercased() == b.lowercased()
        case .borderSpacing:
            if let sa = parseBorderSpacing(a, context: context),
                let sb = parseBorderSpacing(b, context: context)
            {
                return abs(sa.x - sb.x) < 1e-9 && abs(sa.y - sb.y) < 1e-9
            }
            return a.lowercased() == b.lowercased()
        case .offsetRotate:
            switch (CSSMotionPath.Rotate.parse(a), CSSMotionPath.Rotate.parse(b)) {
            case (.auto(let da)?, .auto(let db)?), (.fixed(let da)?, .fixed(let db)?):
                return abs(da - db) < 1e-9
            default:
                return a.lowercased() == b.lowercased()
            }
        case .offsetPath:
            return offsetPathsEqual(a, b, context: context)
        case .objectViewBox:
            return objectViewBoxesEqual(a, b, context: context)
        case .overflowClipMargin:
            if let ma = parseOverflowClipMargin(a, context: context),
                let mb = parseOverflowClipMargin(b, context: context)
            {
                return ma.box == mb.box && abs(ma.length - mb.length) < 1e-9
            }
            return a.lowercased() == b.lowercased()
        case .borderImageSlice:
            if let sa = BorderImageSlice.parse(a), let sb = BorderImageSlice.parse(b) {
                return borderImageSlicesEqual(sa, sb)
            }
            return a.lowercased() == b.lowercased()
        case .borderImageWidth:
            if let wa = BorderImageWidth.parse(a), let wb = BorderImageWidth.parse(b) {
                return borderImageWidthsEqual(wa, wb, context: context)
            }
            return a.lowercased() == b.lowercased()
        case .borderImageOutset:
            if let oa = BorderImageOutset.parse(a), let ob = BorderImageOutset.parse(b) {
                return borderImageOutsetsEqual(oa, ob, context: context)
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
        case .backgroundImage:
            return backgroundImagesEqual(a, b)
        case .gridTrackList:
            if let ga = parseGridTrackList(a, context: context),
                let gb = parseGridTrackList(b, context: context)
            {
                return gridTrackListsEqual(ga, gb)
            }
            return a.lowercased() == b.lowercased()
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
        let type = propertyType(for: property, context: context)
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

    /// Web Animations 1 §5.3.2. Combines an interpolated `effect` value with an `underlying`
    /// value according to `operation` (`replace`, `add`, or `accumulate`). Discrete and
    /// non-interpolable properties fall back to `replace`.
    package static func composite(
        property: String,
        underlying: String,
        effect: String,
        operation: AnimationComposition,
        context: CSSInterpolationContext = .init()
    ) -> String {
        guard operation != .replace else { return effect }
        let type = propertyType(for: property, context: context)
        let base = underlying.trimmingCharacters(in: .cssWhitespace)
        let value = effect.trimmingCharacters(in: .cssWhitespace)
        switch type {
        case .unitNumber:
            guard let a = normalizedComponent(base), let b = normalizedComponent(value) else { return effect }
            return formatNumber(clamp01(a + b))
        case .integer(let minimum):
            guard let a = cssNumber(base), a.isFinite, let b = cssNumber(value), b.isFinite else {
                return effect
            }
            var sum = floor(a + b + 0.5)
            guard sum.isFinite else { return effect }
            if let minimum { sum = max(minimum, sum) }
            let clamped = min(Double(Int32.max), max(Double(Int32.min), sum))
            return String(Int(clamped))
        case .nonNegativeNumber:
            guard let a = cssNumber(base), let b = cssNumber(value) else { return effect }
            return formatNumber(max(0, a + b))
        case .zoom:
            guard let a = parseZoom(base), let b = parseZoom(value) else { return effect }
            let sum = max(0, a + b)
            guard sum.isFinite else { return effect }
            return formatNumber(sum)
        case .aspectRatio:
            return compositeAspectRatio(underlying: base, effect: value) ?? effect
        case .fontWeight:
            guard let a = CSSFontWeight.absolute(base), let b = CSSFontWeight.absolute(value) else {
                return effect
            }
            return formatNumber(min(1000, max(1, a + b)))
        case .fontWidth:
            guard let a = CSSFontWidth.number(base), let b = CSSFontWidth.number(value) else {
                return effect
            }
            return formatNumber(max(0, a + b)) + "%"
        case .fontSizeAdjust:
            return compositeFontSizeAdjust(underlying: base, effect: value) ?? effect
        case .lineHeight:
            if let a = cssNumber(base), let b = cssNumber(value), a >= 0, b >= 0 {
                return formatNumber(max(0, a + b))
            }
            return addLengthPercent(base, value, nonNegative: true, context: context) ?? effect
        case .length(let nonNegative, let allowsPercent):
            return addLengthPercent(
                base,
                value,
                nonNegative: nonNegative,
                allowsPercent: allowsPercent,
                context: context
            ) ?? effect
        case .svgLength(let nonNegative):
            return addSVGLength(base, value, nonNegative: nonNegative, context: context) ?? effect
        case .dashArray:
            return addDashArray(base, value, context: context) ?? effect
        case .borderSpacing:
            return addBorderSpacing(base, value, context: context) ?? effect
        case .offsetRotate:
            return compositeOffsetRotate(base, value) ?? effect
        case .overflowClipMargin:
            return addOverflowClipMargin(base, value, context: context) ?? effect
        case .borderImageSlice:
            return addBorderImageSlice(base, value) ?? effect
        case .borderImageWidth:
            return addBorderImageWidth(base, value, context: context) ?? effect
        case .borderImageOutset:
            return addBorderImageOutset(base, value, context: context) ?? effect
        case .borderWidth:
            guard let a = resolveBorderWidth(base, context: context),
                let b = resolveBorderWidth(value, context: context)
            else { return effect }
            return formatNumber(max(0, a + b)) + "px"
        case .borderRadius:
            let fa = splitWhitespace(base)
            let tb = splitWhitespace(value)
            guard (1...2).contains(fa.count), (1...2).contains(tb.count),
                let rx = addLengthPercent(
                    fa[0],
                    tb[0],
                    nonNegative: true,
                    context: context
                ),
                let ry = addLengthPercent(
                    fa.count == 2 ? fa[1] : fa[0],
                    tb.count == 2 ? tb[1] : tb[0],
                    nonNegative: true,
                    context: context
                )
            else { return effect }
            return rx == ry ? rx : "\(rx) \(ry)"
        case .color:
            guard let a = resolveColor(base, context: context),
                let b = resolveColor(value, context: context)
            else { return effect }
            return serializeColor(addColor(a, b))
        case .transform:
            return TransformInterpolation.compositeCSSText(
                underlying: base,
                effect: value,
                operation: operation,
                context: context
            ) ?? effect
        case .translate:
            return TransformInterpolation.compositeTranslate(
                underlying: base,
                effect: value,
                operation: operation,
                context: context
            ) ?? effect
        case .rotate:
            return TransformInterpolation.compositeRotate(
                underlying: base,
                effect: value,
                operation: operation
            ) ?? effect
        case .scale:
            return TransformInterpolation.compositeScale(
                underlying: base,
                effect: value,
                operation: operation
            ) ?? effect
        case .filter:
            return compositeFilter(underlying: base, effect: value, operation: operation, context: context)
                ?? effect
        case .boxShadow:
            return compositeShadows(
                underlying: base,
                effect: value,
                operation: operation,
                isBoxShadow: true,
                context: context
            ) ?? effect
        case .textShadow:
            return compositeShadows(
                underlying: base,
                effect: value,
                operation: operation,
                isBoxShadow: false,
                context: context
            ) ?? effect
        case .fontVariations:
            return CSSFontSetting.combineVariations(from: base, to: value, by: .add) ?? effect
        case .clipPath:
            return combineClipPath(from: base, to: value, by: .add, context: context) ?? effect
        case .offsetPath:
            return combineOffsetPath(from: base, to: value, by: .add, context: context) ?? effect
        case .objectViewBox:
            return combineObjectViewBox(from: base, to: value, by: .add, context: context) ?? effect
        case .positionAxis(let axis):
            return combinePositionAxis(base, value, axis: axis, by: .add, context: context) ?? effect
        case .position(let multiLayer, let allowsZ):
            return combinePosition(
                from: base,
                to: value,
                by: .add,
                multiLayer: multiLayer,
                allowsZ: allowsZ,
                context: context
            ) ?? effect
        case .backgroundSize:
            return combineBackgroundSize(from: base, to: value, by: .add, context: context) ?? effect
        case .gridTrackList:
            return combineGridTrackList(from: base, to: value, by: .add, context: context) ?? effect
        case .backgroundImage, .visibility, .display, .discrete, .notAnimatable:
            return effect
        }
    }

    private static func addColor(_ c1: SIMD4<Float>, _ c2: SIMD4<Float>) -> SIMD4<Float> {
        let a1 = clamp01(Double(c1.w))
        let a2 = clamp01(Double(c2.w))
        let a = clamp01(a1 + a2)
        guard a.isFinite, a > 1e-9 else { return SIMD4<Float>(0, 0, 0, 0) }
        let r = clamp01((Double(c1.x) * a1 + Double(c2.x) * a2) / a)
        let g = clamp01((Double(c1.y) * a1 + Double(c2.y) * a2) / a)
        let b = clamp01((Double(c1.z) * a1 + Double(c2.z) * a2) / a)
        return SIMD4<Float>(Float(r), Float(g), Float(b), Float(a))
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

        case .zoom:
            guard p.isFinite, let a = parseZoom(from), let b = parseZoom(to) else { return nil }
            let value = max(0, p == 1 ? b : a + (b - a) * p)
            guard value.isFinite else { return nil }
            return formatNumber(value)

        case .aspectRatio:
            return interpolateAspectRatio(from: from, to: to, progress: p)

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

        case .fontSizeAdjust:
            return interpolateFontSizeAdjust(from: from, to: to, progress: p)

        case .fontVariations:
            return CSSFontSetting.combineVariations(from: from, to: to, by: .interpolate(p))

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

        case .svgLength(let nonNegative):
            return interpolateSVGLength(
                from: from,
                to: to,
                progress: p,
                nonNegative: nonNegative,
                context: context
            )

        case .dashArray:
            return interpolateDashArray(from: from, to: to, progress: p, context: context)

        case .borderSpacing:
            return interpolateBorderSpacing(from: from, to: to, progress: p, context: context)

        case .offsetRotate:
            return interpolateOffsetRotate(from: from, to: to, progress: p)

        case .offsetPath:
            return combineOffsetPath(from: from, to: to, by: .interpolate(p), context: context)

        case .objectViewBox:
            return combineObjectViewBox(from: from, to: to, by: .interpolate(p), context: context)

        case .overflowClipMargin:
            return interpolateOverflowClipMargin(from: from, to: to, progress: p, context: context)

        case .borderImageSlice:
            return interpolateBorderImageSlice(from: from, to: to, progress: p)

        case .borderImageWidth:
            return interpolateBorderImageWidth(from: from, to: to, progress: p, context: context)

        case .borderImageOutset:
            return interpolateBorderImageOutset(from: from, to: to, progress: p, context: context)

        case .borderWidth:
            guard p.isFinite,
                let a = resolveBorderWidth(from, context: context), a.isFinite,
                let b = resolveBorderWidth(to, context: context), b.isFinite
            else { return nil }
            let value = max(0, a + (b - a) * p)
            guard value.isFinite else { return nil }
            return formatNumber(value) + "px"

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
            return combineClipPath(from: from, to: to, by: .interpolate(p), context: context)

        case .positionAxis(let axis):
            return combinePositionAxis(from, to, axis: axis, by: .interpolate(p), context: context)

        case .position(let multiLayer, let allowsZ):
            return combinePosition(
                from: from,
                to: to,
                by: .interpolate(p),
                multiLayer: multiLayer,
                allowsZ: allowsZ,
                context: context
            )

        case .backgroundSize:
            return combineBackgroundSize(from: from, to: to, by: .interpolate(p), context: context)

        case .backgroundImage:
            return interpolateBackgroundImage(from: from, to: to, progress: p)

        case .gridTrackList:
            return combineGridTrackList(from: from, to: to, by: .interpolate(p), context: context)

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
        "sqrt(", "pow(", "hypot(", "log(", "exp(", "progress(",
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

    static func addLengthPercent(
        _ lhs: String,
        _ rhs: String,
        nonNegative: Bool = false,
        allowsPercent: Bool = true,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseLinearLengthPercent(lhs, context: context, allowsPercent: allowsPercent),
            let b = parseLinearLengthPercent(rhs, context: context, allowsPercent: allowsPercent)
        else { return nil }
        var px = a.px + b.px
        var pct = a.percent + b.percent
        if abs(px) < 1e-9 { px = 0 }
        if abs(pct) < 1e-9 { pct = 0 }
        return formatLengthPercent(px: px, percent: pct, nonNegative: nonNegative)
    }

    private static func parseSVGLength(
        _ raw: String,
        context: CSSInterpolationContext
    ) -> LinearLengthPercent? {
        let text = raw.trimmingCharacters(in: .cssWhitespace)
        if let number = cssNumber(text), number.isFinite {
            return LinearLengthPercent(px: number, percent: 0)
        }
        return parseLinearLengthPercent(text, context: context, allowsPercent: true)
    }

    private static func addSVGLength(
        _ lhs: String,
        _ rhs: String,
        nonNegative: Bool,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseSVGLength(lhs, context: context),
            let b = parseSVGLength(rhs, context: context)
        else { return nil }
        var px = a.px + b.px
        var pct = a.percent + b.percent
        guard px.isFinite, pct.isFinite else { return nil }
        if abs(px) < 1e-9 { px = 0 }
        if abs(pct) < 1e-9 { pct = 0 }
        return formatLengthPercent(px: px, percent: pct, nonNegative: nonNegative)
    }

    private static func interpolateSVGLength(
        from: String,
        to: String,
        progress p: Double,
        nonNegative: Bool,
        context: CSSInterpolationContext
    ) -> String? {
        guard p.isFinite,
            let a = parseSVGLength(from, context: context),
            let b = parseSVGLength(to, context: context)
        else { return nil }
        var px = a.px + (b.px - a.px) * p
        var pct = a.percent + (b.percent - a.percent) * p
        guard px.isFinite, pct.isFinite else { return nil }
        if abs(px) < 1e-9 { px = 0 }
        if abs(pct) < 1e-9 { pct = 0 }
        return formatLengthPercent(px: px, percent: pct, nonNegative: nonNegative)
    }

    private static func parseDashArray(
        _ raw: String,
        context: CSSInterpolationContext
    ) -> [LinearLengthPercent]? {
        let text = raw.trimmingCharacters(in: .cssWhitespace)
        guard !text.isEmpty, text.asciiLowercased != "none",
            let tokens = svgLengthList(text), !tokens.isEmpty
        else { return nil }
        var result: [LinearLengthPercent] = []
        result.reserveCapacity(tokens.count)
        for token in tokens {
            guard let entry = parseSVGLength(token, context: context) else { return nil }
            if (entry.percent == 0 && entry.px < 0) || (entry.px == 0 && entry.percent < 0) {
                return nil
            }
            result.append(entry)
        }
        return result
    }

    private static func addDashArray(
        _ lhs: String,
        _ rhs: String,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseDashArray(lhs, context: context),
            let b = parseDashArray(rhs, context: context),
            let count = safeLCM(a.count, b.count)
        else { return nil }
        var parts: [String] = []
        parts.reserveCapacity(count)
        for index in 0..<count {
            let ea = a[index % a.count]
            let eb = b[index % b.count]
            var px = ea.px + eb.px
            var pct = ea.percent + eb.percent
            guard px.isFinite, pct.isFinite else { return nil }
            if abs(px) < 1e-9 { px = 0 }
            if abs(pct) < 1e-9 { pct = 0 }
            parts.append(formatLengthPercent(px: px, percent: pct, nonNegative: true))
        }
        return parts.joined(separator: ", ")
    }

    private static func interpolateDashArray(
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        guard p.isFinite,
            let a = parseDashArray(from, context: context),
            let b = parseDashArray(to, context: context),
            let count = safeLCM(a.count, b.count)
        else { return nil }
        var parts: [String] = []
        parts.reserveCapacity(count)
        for index in 0..<count {
            let ea = a[index % a.count]
            let eb = b[index % b.count]
            var px = ea.px + (eb.px - ea.px) * p
            var pct = ea.percent + (eb.percent - ea.percent) * p
            guard px.isFinite, pct.isFinite else { return nil }
            if abs(px) < 1e-9 { px = 0 }
            if abs(pct) < 1e-9 { pct = 0 }
            parts.append(formatLengthPercent(px: px, percent: pct, nonNegative: true))
        }
        return parts.joined(separator: ", ")
    }

    private static func parseBorderSpacing(
        _ raw: String,
        context: CSSInterpolationContext
    ) -> (x: Double, y: Double)? {
        let parts = splitWhitespace(raw)
        guard (1...2).contains(parts.count),
            let x = parseLinearLengthPercent(parts[0], context: context, allowsPercent: false),
            let y = parseLinearLengthPercent(
                parts.count == 2 ? parts[1] : parts[0],
                context: context,
                allowsPercent: false
            ),
            x.px >= 0, y.px >= 0
        else { return nil }
        return (x.px, y.px)
    }

    private static func formatBorderSpacing(x: Double, y: Double) -> String {
        let sx = formatNumber(max(0, abs(x) < 1e-9 ? 0 : x)) + "px"
        let sy = formatNumber(max(0, abs(y) < 1e-9 ? 0 : y)) + "px"
        return sx == sy ? sx : "\(sx) \(sy)"
    }

    private static func addBorderSpacing(
        _ lhs: String,
        _ rhs: String,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseBorderSpacing(lhs, context: context),
            let b = parseBorderSpacing(rhs, context: context)
        else { return nil }
        let x = a.x + b.x
        let y = a.y + b.y
        guard x.isFinite, y.isFinite else { return nil }
        return formatBorderSpacing(x: x, y: y)
    }

    private static func interpolateBorderSpacing(
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        guard p.isFinite,
            let a = parseBorderSpacing(from, context: context),
            let b = parseBorderSpacing(to, context: context)
        else { return nil }
        let x = a.x + (b.x - a.x) * p
        let y = a.y + (b.y - a.y) * p
        guard x.isFinite, y.isFinite else { return nil }
        return formatBorderSpacing(x: x, y: y)
    }

    private static func compositeOffsetRotate(_ base: String, _ value: String) -> String? {
        switch (CSSMotionPath.Rotate.parse(base), CSSMotionPath.Rotate.parse(value)) {
        case (.auto(let a)?, .auto(let b)?):
            let sum = a + b
            guard sum.isFinite else { return nil }
            return CSSMotionPath.Rotate.auto(offsetDegrees: sum).serialized
        case (.fixed(let a)?, .fixed(let b)?):
            let sum = a + b
            guard sum.isFinite else { return nil }
            return CSSMotionPath.Rotate.fixed(degrees: sum).serialized
        default:
            return nil
        }
    }

    private static func interpolateOffsetRotate(
        from: String,
        to: String,
        progress p: Double
    ) -> String? {
        switch (CSSMotionPath.Rotate.parse(from), CSSMotionPath.Rotate.parse(to)) {
        case (.auto(let a)?, .auto(let b)?):
            let angle = a + (b - a) * p
            guard angle.isFinite else { return nil }
            return CSSMotionPath.Rotate.auto(offsetDegrees: abs(angle) < 1e-9 ? 0 : angle).serialized
        case (.fixed(let a)?, .fixed(let b)?):
            let angle = a + (b - a) * p
            guard angle.isFinite else { return nil }
            return CSSMotionPath.Rotate.fixed(degrees: abs(angle) < 1e-9 ? 0 : angle).serialized
        default:
            return nil
        }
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
        return parseColor(trimmed, currentColor: context.currentColor ?? SIMD4<Float>(0, 0, 0, 1))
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

        func accumulated(with other: FilterOp) -> FilterOp? {
            switch (self, other) {
            case (.blur(let a), .blur(let b)):
                return .blur(max(0, a + b))
            case (.brightness(let a), .brightness(let b)):
                return .brightness(max(0, a + b - 1))
            case (.contrast(let a), .contrast(let b)):
                return .contrast(max(0, a + b - 1))
            case (.grayscale(let a), .grayscale(let b)):
                return .grayscale(clamp01(a + b))
            case (.hueRotate(let a), .hueRotate(let b)):
                return .hueRotate(a + b)
            case (.invert(let a), .invert(let b)):
                return .invert(clamp01(a + b))
            case (.opacity(let a), .opacity(let b)):
                return .opacity(clamp01(a + b - 1))
            case (.saturate(let a), .saturate(let b)):
                return .saturate(max(0, a + b - 1))
            case (.sepia(let a), .sepia(let b)):
                return .sepia(clamp01(a + b))
            case (.dropShadow(let ax, let ay, let ab, let ac), .dropShadow(let bx, let by, let bb, let bc)):
                return .dropShadow(
                    offsetX: ax + bx,
                    offsetY: ay + by,
                    blur: max(0, ab + bb),
                    color: CSSInterpolation.addColor(ac, bc)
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
        if input.isEmpty { return [] }
        guard let parsed = CSSColorFilter.parse(input) else { return nil }
        let cssLength = context.cssLength
        var ops: [FilterOp] = []
        ops.reserveCapacity(parsed.count)
        for filter in parsed {
            switch filter {
            case .blur(let lengthToken):
                guard let px = cssLength.resolve(lengthToken, basis: 0), px >= 0 else { return nil }
                ops.append(.blur(px))
            case .brightness(let value):
                ops.append(.brightness(Double(value)))
            case .contrast(let value):
                ops.append(.contrast(Double(value)))
            case .grayscale(let value):
                ops.append(.grayscale(Double(value)))
            case .hueRotate(let degrees):
                ops.append(.hueRotate(degrees))
            case .invert(let value):
                ops.append(.invert(Double(value)))
            case .opacity(let value):
                ops.append(.opacity(Double(value)))
            case .saturate(let value):
                ops.append(.saturate(Double(value)))
            case .sepia(let value):
                ops.append(.sepia(Double(value)))
            case .dropShadow(let offsetXToken, let offsetYToken, let blurToken, let colorToken):
                guard let offsetX = cssLength.resolve(offsetXToken, basis: 0),
                    let offsetY = cssLength.resolve(offsetYToken, basis: 0)
                else { return nil }
                let blur: Double
                if let blurToken {
                    guard let resolved = cssLength.resolve(blurToken, basis: 0), resolved >= 0 else {
                        return nil
                    }
                    blur = resolved
                } else {
                    blur = 0
                }
                let color: SIMD4<Float>
                if let colorToken {
                    guard let resolved = resolveColor(colorToken, context: context) else { return nil }
                    color = resolved
                } else {
                    color = context.currentColor ?? SIMD4<Float>(0, 0, 0, 1)
                }
                ops.append(.dropShadow(offsetX: offsetX, offsetY: offsetY, blur: blur, color: color))
            case .url:
                // Filter Effects 1 §9: SVG filter references are not interpolable (discrete fallback).
                return nil
            }
        }
        return ops
    }

    private static func compositeFilter(
        underlying: String,
        effect: String,
        operation: AnimationComposition,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseFilterList(underlying, context: context),
            let b = parseFilterList(effect, context: context)
        else { return nil }
        if a.isEmpty { return b.isEmpty ? "none" : b.map(\.cssText).joined(separator: " ") }
        if b.isEmpty { return a.map(\.cssText).joined(separator: " ") }
        if operation == .accumulate && a.count == b.count {
            var merged: [FilterOp] = []
            merged.reserveCapacity(a.count)
            var matched = true
            for (lhs, rhs) in zip(a, b) {
                guard let combined = lhs.accumulated(with: rhs) else {
                    matched = false
                    break
                }
                merged.append(combined)
            }
            if matched { return merged.map(\.cssText).joined(separator: " ") }
        }
        return (a + b).map(\.cssText).joined(separator: " ")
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

    private static func compositeShadows(
        underlying: String,
        effect: String,
        operation: AnimationComposition,
        isBoxShadow: Bool,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseShadowList(underlying, isBoxShadow: isBoxShadow, context: context),
            let b = parseShadowList(effect, isBoxShadow: isBoxShadow, context: context)
        else { return nil }
        if a.isEmpty {
            return b.isEmpty
                ? "none" : b.map { serializeShadow($0, isBoxShadow: isBoxShadow) }.joined(separator: ", ")
        }
        if b.isEmpty {
            return a.map { serializeShadow($0, isBoxShadow: isBoxShadow) }.joined(separator: ", ")
        }
        if operation == .accumulate {
            let count = max(a.count, b.count)
            var merged: [ParsedShadow] = []
            merged.reserveCapacity(count)
            var matched = true
            for i in 0..<count {
                if i < a.count && i < b.count {
                    guard a[i].inset == b[i].inset else {
                        matched = false
                        break
                    }
                    merged.append(
                        ParsedShadow(
                            inset: a[i].inset,
                            offsetX: a[i].offsetX + b[i].offsetX,
                            offsetY: a[i].offsetY + b[i].offsetY,
                            blur: max(0, a[i].blur + b[i].blur),
                            spread: a[i].spread + b[i].spread,
                            color: addColor(a[i].color, b[i].color)
                        )
                    )
                } else {
                    merged.append(i < a.count ? a[i] : b[i])
                }
            }
            if matched {
                return merged.map { serializeShadow($0, isBoxShadow: isBoxShadow) }.joined(separator: ", ")
            }
        }
        return (a + b).map { serializeShadow($0, isBoxShadow: isBoxShadow) }.joined(separator: ", ")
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

    private static func combineClipPath(
        from: String,
        to: String,
        by operation: CSSValueCombination,
        context: CSSInterpolationContext
    ) -> String? {
        guard let start = CSSClipPath(from), let end = CSSClipPath(to) else { return nil }
        return start.combined(with: end, by: operation, context: context)
    }

    // MARK: - offset-path & object-view-box

    private static func parseOffsetClipShape(_ value: String) -> CSSClipPath? {
        guard let clip = CSSClipPath(value), clip.reference != .halfBorder else { return nil }
        switch clip.shape {
        case .box, .url:
            return nil
        default:
            return clip
        }
    }

    private static func combineOffsetPath(
        from: String,
        to: String,
        by operation: CSSValueCombination,
        context: CSSInterpolationContext
    ) -> String? {
        if case .ray(let aDeg, let aSize, let aContain, let aPos)? = CSSMotionPath.Path.parse(from),
            case .ray(let bDeg, let bSize, let bContain, let bPos)? = CSSMotionPath.Path.parse(to)
        {
            guard aSize == bSize, aContain == bContain, (aPos == nil) == (bPos == nil) else { return nil }
            var deg = operation.number(aDeg, bDeg)
            guard deg.isFinite else { return nil }
            if abs(deg) < 1e-9 { deg = 0 }
            var parts = ["\(formatNumber(deg))deg"]
            if aSize != .closestSide { parts.append(aSize.rawValue) }
            if aContain { parts.append("contain") }
            if let aPos, let bPos {
                guard
                    let point = combinePosition(
                        from: aPos.text,
                        to: bPos.text,
                        by: operation,
                        multiLayer: false,
                        allowsZ: false,
                        context: context
                    )
                else { return nil }
                parts.append("at \(point)")
            }
            return "ray(\(parts.joined(separator: " ")))"
        }
        guard let start = parseOffsetClipShape(from), let end = parseOffsetClipShape(to) else {
            return nil
        }
        return start.combined(with: end, by: operation, context: context)
    }

    private static func offsetPathsEqual(
        _ a: String,
        _ b: String,
        context: CSSInterpolationContext
    ) -> Bool {
        if case .ray(let aDeg, let aSize, let aContain, let aPos)? = CSSMotionPath.Path.parse(a),
            case .ray(let bDeg, let bSize, let bContain, let bPos)? = CSSMotionPath.Path.parse(b)
        {
            guard aSize == bSize, aContain == bContain, abs(aDeg - bDeg) < 1e-9 else { return false }
            switch (aPos, bPos) {
            case (nil, nil):
                return true
            case (let pa?, let pb?):
                guard let posA = parseSinglePosition(pa.text, allowsZ: false, context: context),
                    let posB = parseSinglePosition(pb.text, allowsZ: false, context: context)
                else { return pa == pb }
                return abs(posA.x.px - posB.x.px) < 1e-9 && abs(posA.x.percent - posB.x.percent) < 1e-9
                    && abs(posA.y.px - posB.y.px) < 1e-9 && abs(posA.y.percent - posB.y.percent) < 1e-9
            default:
                return false
            }
        }
        if let start = parseOffsetClipShape(a), let end = parseOffsetClipShape(b) {
            return start.computed(context) == end.computed(context)
        }
        return a.lowercased() == b.lowercased()
    }

    private static func combineObjectViewBox(
        from: String,
        to: String,
        by operation: CSSValueCombination,
        context: CSSInterpolationContext
    ) -> String? {
        guard let start = CSSClipPath.objectViewBox(from), start.radii == nil,
            let end = CSSClipPath.objectViewBox(to), end.radii == nil
        else { return nil }
        let edges = zip(start.edges, end.edges).compactMap {
            operation.length($0, $1, nonNegative: false, context: context)
        }
        guard edges.count == 4 else { return nil }
        return "inset(\(collapseFourSides(edges).joined(separator: " ")))"
    }

    private static func objectViewBoxesEqual(
        _ a: String,
        _ b: String,
        context: CSSInterpolationContext
    ) -> Bool {
        guard let start = CSSClipPath.objectViewBox(a), start.radii == nil,
            let end = CSSClipPath.objectViewBox(b), end.radii == nil
        else { return a.lowercased() == b.lowercased() }
        for (ea, eb) in zip(start.edges, end.edges) {
            guard let la = parseLinearLengthPercent(ea, context: context),
                let lb = parseLinearLengthPercent(eb, context: context),
                abs(la.px - lb.px) < 1e-9, abs(la.percent - lb.percent) < 1e-9
            else { return false }
        }
        return true
    }

    // MARK: - overflow-clip-margin

    private enum OverflowClipVisualBox: String {
        case contentBox = "content-box"
        case paddingBox = "padding-box"
        case borderBox = "border-box"
    }

    private static func parseOverflowClipMargin(
        _ raw: String,
        context: CSSInterpolationContext
    ) -> (box: OverflowClipVisualBox, length: Double)? {
        let tokens = splitWhitespace(raw)
        guard (1...2).contains(tokens.count) else { return nil }
        var box: OverflowClipVisualBox?
        var length: Double?
        for token in tokens {
            let lower = token.asciiLowercased
            if let parsedBox = OverflowClipVisualBox(rawValue: lower) {
                guard box == nil else { return nil }
                box = parsedBox
            } else if !token.contains("%"),
                let resolved = context.cssLength.resolve(token, basis: 0),
                resolved.isFinite, resolved >= 0
            {
                guard length == nil else { return nil }
                length = resolved
            } else {
                return nil
            }
        }
        return (box: box ?? .paddingBox, length: length ?? 0)
    }

    private static func formatOverflowClipMargin(box: OverflowClipVisualBox, length: Double) -> String {
        let clamped = max(0, abs(length) < 1e-9 ? 0 : length)
        let lenText = "\(formatNumber(clamped))px"
        return box == .paddingBox ? lenText : "\(box.rawValue) \(lenText)"
    }

    private static func interpolateOverflowClipMargin(
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseOverflowClipMargin(from, context: context),
            let b = parseOverflowClipMargin(to, context: context),
            a.box == b.box
        else { return nil }
        let value = a.length + (b.length - a.length) * p
        guard value.isFinite else { return nil }
        return formatOverflowClipMargin(box: a.box, length: value)
    }

    private static func addOverflowClipMargin(
        _ base: String,
        _ effect: String,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseOverflowClipMargin(base, context: context),
            let b = parseOverflowClipMargin(effect, context: context),
            a.box == b.box
        else { return nil }
        let sum = a.length + b.length
        guard sum.isFinite else { return nil }
        return formatOverflowClipMargin(box: a.box, length: sum)
    }

    // MARK: - border-image-slice / border-image-width / border-image-outset

    private static func collapseFourSides(_ values: [String]) -> [String] {
        guard values.count == 4 else { return values }
        if values[3] != values[1] { return values }
        if values[2] != values[0] { return Array(values[..<3]) }
        return Array(values[..<(values[1] == values[0] ? 1 : 2)])
    }

    private static func borderImageSliceSides(_ slice: BorderImageSlice) -> [BorderImageSlice.Value] {
        [slice.top, slice.right, slice.bottom, slice.left]
    }

    private static func borderImageSlicesEqual(_ a: BorderImageSlice, _ b: BorderImageSlice) -> Bool {
        guard a.fill == b.fill else { return false }
        for (sa, sb) in zip(borderImageSliceSides(a), borderImageSliceSides(b)) {
            switch (sa, sb) {
            case (.number(let na), .number(let nb)), (.percentage(let na), .percentage(let nb)):
                if abs(na - nb) >= 1e-9 { return false }
            default:
                return false
            }
        }
        return true
    }

    private static func interpolateBorderImageSlice(
        from: String,
        to: String,
        progress p: Double
    ) -> String? {
        guard let a = BorderImageSlice.parse(from), let b = BorderImageSlice.parse(to),
            a.fill == b.fill
        else { return nil }
        var sides: [String] = []
        sides.reserveCapacity(4)
        for (sa, sb) in zip(borderImageSliceSides(a), borderImageSliceSides(b)) {
            switch (sa, sb) {
            case (.number(let na), .number(let nb)):
                let v = na + (nb - na) * p
                guard v.isFinite else { return nil }
                sides.append(formatNumber(max(0, abs(v) < 1e-9 ? 0 : v)))
            case (.percentage(let pa), .percentage(let pb)):
                let v = (pa + (pb - pa) * p) * 100
                guard v.isFinite else { return nil }
                sides.append(formatNumber(max(0, abs(v) < 1e-9 ? 0 : v)) + "%")
            default:
                return nil
            }
        }
        let text = collapseFourSides(sides).joined(separator: " ")
        return a.fill ? "\(text) fill" : text
    }

    private static func addBorderImageSlice(_ base: String, _ effect: String) -> String? {
        guard let a = BorderImageSlice.parse(base), let b = BorderImageSlice.parse(effect),
            a.fill == b.fill
        else { return nil }
        var sides: [String] = []
        sides.reserveCapacity(4)
        for (sa, sb) in zip(borderImageSliceSides(a), borderImageSliceSides(b)) {
            switch (sa, sb) {
            case (.number(let na), .number(let nb)):
                let sum = na + nb
                guard sum.isFinite else { return nil }
                sides.append(formatNumber(max(0, sum)))
            case (.percentage(let pa), .percentage(let pb)):
                let sum = (pa + pb) * 100
                guard sum.isFinite else { return nil }
                sides.append(formatNumber(max(0, sum)) + "%")
            default:
                return nil
            }
        }
        let text = collapseFourSides(sides).joined(separator: " ")
        return a.fill ? "\(text) fill" : text
    }

    private static func borderImageWidthSides(_ width: BorderImageWidth) -> [BorderImageWidth.Value] {
        [width.top, width.right, width.bottom, width.left]
    }

    private static func borderImageWidthLengthPercent(
        _ value: BorderImageWidth.Value
    ) -> String? {
        switch value {
        case .percentage(let p): return "\(formatNumber(p * 100))%"
        case .length(let raw): return raw
        case .number, .auto: return nil
        }
    }

    private static func borderImageWidthsEqual(
        _ a: BorderImageWidth,
        _ b: BorderImageWidth,
        context: CSSInterpolationContext
    ) -> Bool {
        for (sa, sb) in zip(borderImageWidthSides(a), borderImageWidthSides(b)) {
            switch (sa, sb) {
            case (.auto, .auto):
                continue
            case (.number(let na), .number(let nb)):
                if abs(na - nb) >= 1e-9 { return false }
            default:
                guard let ta = borderImageWidthLengthPercent(sa),
                    let tb = borderImageWidthLengthPercent(sb),
                    let la = parseLinearLengthPercent(ta, context: context),
                    let lb = parseLinearLengthPercent(tb, context: context),
                    abs(la.px - lb.px) < 1e-9, abs(la.percent - lb.percent) < 1e-9
                else { return false }
            }
        }
        return true
    }

    private static func interpolateBorderImageWidth(
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = BorderImageWidth.parse(from), let b = BorderImageWidth.parse(to) else {
            return nil
        }
        var sides: [String] = []
        sides.reserveCapacity(4)
        for (sa, sb) in zip(borderImageWidthSides(a), borderImageWidthSides(b)) {
            switch (sa, sb) {
            case (.auto, .auto):
                sides.append("auto")
            case (.number(let na), .number(let nb)):
                let v = na + (nb - na) * p
                guard v.isFinite else { return nil }
                sides.append(formatNumber(max(0, abs(v) < 1e-9 ? 0 : v)))
            default:
                guard let ta = borderImageWidthLengthPercent(sa),
                    let tb = borderImageWidthLengthPercent(sb),
                    let mixed = interpolateLengthPercent(
                        from: ta,
                        to: tb,
                        progress: p,
                        nonNegative: true,
                        context: context
                    )
                else { return nil }
                sides.append(mixed)
            }
        }
        return collapseFourSides(sides).joined(separator: " ")
    }

    private static func addBorderImageWidth(
        _ base: String,
        _ effect: String,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = BorderImageWidth.parse(base), let b = BorderImageWidth.parse(effect) else {
            return nil
        }
        var sides: [String] = []
        sides.reserveCapacity(4)
        for (sa, sb) in zip(borderImageWidthSides(a), borderImageWidthSides(b)) {
            switch (sa, sb) {
            case (.auto, .auto):
                sides.append("auto")
            case (.number(let na), .number(let nb)):
                let sum = na + nb
                guard sum.isFinite else { return nil }
                sides.append(formatNumber(max(0, sum)))
            default:
                guard let ta = borderImageWidthLengthPercent(sa),
                    let tb = borderImageWidthLengthPercent(sb),
                    let sum = addLengthPercent(ta, tb, nonNegative: true, context: context)
                else { return nil }
                sides.append(sum)
            }
        }
        return collapseFourSides(sides).joined(separator: " ")
    }

    private static func borderImageOutsetSides(_ outset: BorderImageOutset) -> [BorderImageOutset.Value] {
        [outset.top, outset.right, outset.bottom, outset.left]
    }

    private static func borderImageOutsetsEqual(
        _ a: BorderImageOutset,
        _ b: BorderImageOutset,
        context: CSSInterpolationContext
    ) -> Bool {
        for (sa, sb) in zip(borderImageOutsetSides(a), borderImageOutsetSides(b)) {
            switch (sa, sb) {
            case (.number(let na), .number(let nb)):
                if abs(na - nb) >= 1e-9 { return false }
            case (.length(let la), .length(let lb)):
                guard let va = context.cssLength.resolve(la, basis: 0),
                    let vb = context.cssLength.resolve(lb, basis: 0),
                    abs(va - vb) < 1e-9
                else { return false }
            default:
                return false
            }
        }
        return true
    }

    private static func interpolateBorderImageOutset(
        from: String,
        to: String,
        progress p: Double,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = BorderImageOutset.parse(from), let b = BorderImageOutset.parse(to) else {
            return nil
        }
        var sides: [String] = []
        sides.reserveCapacity(4)
        for (sa, sb) in zip(borderImageOutsetSides(a), borderImageOutsetSides(b)) {
            switch (sa, sb) {
            case (.number(let na), .number(let nb)):
                let v = na + (nb - na) * p
                guard v.isFinite else { return nil }
                sides.append(formatNumber(max(0, abs(v) < 1e-9 ? 0 : v)))
            case (.length(let la), .length(let lb)):
                guard
                    let mixed = interpolateLengthPercent(
                        from: la,
                        to: lb,
                        progress: p,
                        nonNegative: true,
                        allowsPercent: false,
                        context: context
                    )
                else { return nil }
                sides.append(mixed)
            default:
                return nil
            }
        }
        return collapseFourSides(sides).joined(separator: " ")
    }

    private static func addBorderImageOutset(
        _ base: String,
        _ effect: String,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = BorderImageOutset.parse(base), let b = BorderImageOutset.parse(effect) else {
            return nil
        }
        var sides: [String] = []
        sides.reserveCapacity(4)
        for (sa, sb) in zip(borderImageOutsetSides(a), borderImageOutsetSides(b)) {
            switch (sa, sb) {
            case (.number(let na), .number(let nb)):
                let sum = na + nb
                guard sum.isFinite else { return nil }
                sides.append(formatNumber(max(0, sum)))
            case (.length(let la), .length(let lb)):
                guard
                    let sum = addLengthPercent(
                        la,
                        lb,
                        nonNegative: true,
                        allowsPercent: false,
                        context: context
                    )
                else { return nil }
                sides.append(sum)
            default:
                return nil
            }
        }
        return collapseFourSides(sides).joined(separator: " ")
    }

    // MARK: - Positions (background-position, transform-origin, object-position)

    private static func positionOffset(
        _ value: String,
        axis: CSSPositionAxis.Axis,
        context: CSSInterpolationContext
    ) -> LinearLengthPercent? {
        guard let component = CSSPositionAxis(value, axis: axis) else { return nil }
        return parseLinearLengthPercent(component.length, context: context)
    }

    private static func combinePositionAxis(
        _ from: String,
        _ to: String,
        axis: CSSPositionAxis.Axis,
        by operation: CSSValueCombination,
        context: CSSInterpolationContext
    ) -> String? {
        combineLayers(
            splitTopLevel(from, separator: ","),
            splitTopLevel(to, separator: ","),
            parse: { positionOffset($0, axis: axis, context: context) }
        ) { first, second in
            combinedLength(first, second, by: operation, nonNegative: false)
        }
    }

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

    private static func combinePosition(
        from: String,
        to: String,
        by operation: CSSValueCombination,
        multiLayer: Bool,
        allowsZ: Bool,
        context: CSSInterpolationContext
    ) -> String? {
        let aItems = multiLayer ? splitTopLevel(from, separator: ",") : [from]
        let bItems = multiLayer ? splitTopLevel(to, separator: ",") : [to]
        return combineLayers(
            aItems,
            bItems,
            parse: {
                parseSinglePosition($0, allowsZ: allowsZ, context: context)
            }
        ) { pa, pb in
            guard let x = combinedLength(pa.x, pb.x, by: operation, nonNegative: false),
                let y = combinedLength(pa.y, pb.y, by: operation, nonNegative: false)
            else { return nil }
            if allowsZ {
                let z = operation.number(pa.z ?? 0, pb.z ?? 0)
                guard z.isFinite else { return nil }
                if abs(z) > 1e-9 { return "\(x) \(y) \(formatNumber(z))px" }
            }
            return "\(x) \(y)"
        }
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

    private static func combineBackgroundSize(
        from: String,
        to: String,
        by operation: CSSValueCombination,
        context: CSSInterpolationContext
    ) -> String? {
        let aItems = splitTopLevel(from, separator: ",")
        let bItems = splitTopLevel(to, separator: ",")
        return combineLayers(aItems, bItems, parse: { parseBgSize($0, context: context) }) { sa, sb in
            switch (sa, sb) {
            case (.keyword(let ka), .keyword(let kb)) where ka == kb:
                return ka
            case (.dimensions(let wa, let ha), .dimensions(let wb, let hb)):
                guard let w = combineSizeDim(wa, wb, by: operation),
                    let h = combineSizeDim(ha, hb, by: operation)
                else { return nil }
                return h == "auto" ? w : "\(w) \(h)"
            default:
                return nil
            }
        }
    }

    private static func combineSizeDim(
        _ a: SizeDimension,
        _ b: SizeDimension,
        by operation: CSSValueCombination
    ) -> String? {
        switch (a, b) {
        case (.auto, .auto): return "auto"
        case (.length(let la), .length(let lb)):
            return combinedLength(la, lb, by: operation, nonNegative: true)
        default:
            return nil
        }
    }

    // MARK: - grid-template-rows / grid-template-columns (CSS Grid 2 §7.2)

    private enum GridTrackBreadth {
        case length(LinearLengthPercent)
        case flex(Double)
        case keyword(String)  // auto, min-content, max-content

        var text: String {
            switch self {
            case .length(let value):
                formatLengthPercent(px: value.px, percent: value.percent, nonNegative: true)
            case .flex(let factor): formatNumber(factor) + "fr"
            case .keyword(let name): name
            }
        }
    }

    private enum GridTrackSize {
        case breadth(GridTrackBreadth)
        case fitContent(LinearLengthPercent)
        case minmax(min: GridTrackBreadth, max: GridTrackBreadth)

        var text: String {
            switch self {
            case .breadth(let breadth): breadth.text
            case .fitContent(let length): "fit-content(\(GridTrackBreadth.length(length).text))"
            case .minmax(let min, let max): "minmax(\(min.text), \(max.text))"
            }
        }
    }

    private struct ParsedGridTrackList {
        var tracks: [GridTrackSize]
        var lineNames: [[String]]  // count == tracks.count + 1
    }

    private static func tokenizeGridTrackList(_ source: String) -> [String]? {
        var tokens: [String] = []
        var index = source.startIndex
        while index < source.endIndex {
            let character = source[index]
            if character.isWhitespace {
                index = source.index(after: index)
            } else if character == "[" {
                let nameStart = source.index(after: index)
                guard let end = source[nameStart...].firstIndex(of: "]") else { return nil }
                if source[nameStart..<end].contains("[") { return nil }
                let after = source.index(after: end)
                tokens.append(String(source[index..<after]))
                index = after
            } else {
                let start = index
                var depth = 0
                while index < source.endIndex {
                    let current = source[index]
                    if depth == 0 && (current.isWhitespace || current == "[") { break }
                    index = source.index(after: index)
                    if current == "(" {
                        depth += 1
                    } else if current == ")" {
                        depth -= 1
                        if depth < 0 { return nil }
                        if depth == 0 { break }
                    }
                }
                if depth != 0 { return nil }
                let token = String(source[start..<index])
                if !token.isEmpty { tokens.append(token) }
            }
        }
        return tokens
    }

    private static func parseGridLineNames(_ token: String) -> [String]? {
        guard token.hasPrefix("["), token.hasSuffix("]") else { return nil }
        return splitWhitespace(String(token.dropFirst().dropLast()))
    }

    private static func parseGridTrackBreadth(
        _ raw: String,
        context: CSSInterpolationContext,
        allowFlex: Bool
    ) -> GridTrackBreadth? {
        let text = raw.trimmingCharacters(in: .cssWhitespace)
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()
        switch lower {
        case "auto", "min-content", "max-content":
            return .keyword(lower)
        default:
            break
        }
        if lower.hasSuffix("fr") {
            guard allowFlex,
                let amount = cssNumber(String(text.dropLast(2))),
                amount.isFinite, amount >= 0
            else { return nil }
            return .flex(amount)
        }
        guard let lp = parseLinearLengthPercent(text, context: context, allowsPercent: true) else {
            return nil
        }
        if !lower.hasPrefix("calc(") && (lp.px < 0 || lp.percent < 0) {
            return nil
        }
        return .length(lp)
    }

    private static func parseGridTrackSize(
        _ raw: String,
        context: CSSInterpolationContext
    ) -> GridTrackSize? {
        let token = raw.trimmingCharacters(in: .cssWhitespace)
        let lower = token.lowercased()
        if lower.hasPrefix("minmax(") && token.hasSuffix(")") {
            let inner = String(token.dropFirst(7).dropLast())
            let parts = CSSComponentScanner.splitTopLevel(inner, separator: ",", keepEmptyLast: true)
            guard parts.count == 2,
                let minBreadth = parseGridTrackBreadth(parts[0], context: context, allowFlex: false),
                let maxBreadth = parseGridTrackBreadth(parts[1], context: context, allowFlex: true)
            else { return nil }
            return .minmax(min: minBreadth, max: maxBreadth)
        }
        if lower.hasPrefix("fit-content(") && token.hasSuffix(")") {
            let inner = String(token.dropFirst(12).dropLast()).trimmingCharacters(in: .cssWhitespace)
            guard let lp = parseLinearLengthPercent(inner, context: context, allowsPercent: true) else {
                return nil
            }
            if !inner.lowercased().hasPrefix("calc(") && (lp.px < 0 || lp.percent < 0) {
                return nil
            }
            return .fitContent(lp)
        }
        return parseGridTrackBreadth(token, context: context, allowFlex: true).map(GridTrackSize.breadth)
    }

    // Matches Grid.swift's gridExpansionRange (CSS Grid 2 §5.4 / memory safety) so
    // an oversized repeat() falls back discretely instead of exhausting memory.
    private static let maxGridTrackCount = 10_000

    private static func parseGridTrackList(
        _ source: String,
        context: CSSInterpolationContext
    ) -> ParsedGridTrackList? {
        let cleaned = CSSComponentScanner.strippingComments(source).trimmingCharacters(in: .cssWhitespace)
        guard !cleaned.isEmpty else { return nil }
        let lower = cleaned.lowercased()
        if lower == "none" || lower == "subgrid" || lower.hasPrefix("subgrid ")
            || lower.hasPrefix("subgrid[")
        {
            return nil
        }
        guard let tokens = tokenizeGridTrackList(cleaned), !tokens.isEmpty else { return nil }

        var tracks: [GridTrackSize] = []
        var lineNames: [[String]] = [[]]
        for token in tokens {
            if let names = parseGridLineNames(token) {
                lineNames[tracks.count].append(contentsOf: names)
            } else if token.lowercased().hasPrefix("repeat(") && token.hasSuffix(")") {
                let inner = String(token.dropFirst(7).dropLast())
                let parts = CSSComponentScanner.splitTopLevel(inner, separator: ",", keepEmptyLast: true)
                guard parts.count == 2 else { return nil }
                let countText = parts[0].trimmingCharacters(in: .cssWhitespace)
                let countLower = countText.lowercased()
                if countLower == "auto-fill" || countLower == "auto-fit" {
                    return nil
                }
                guard !countText.isEmpty,
                    countText.allSatisfy({ $0.isASCII && $0.isNumber }),
                    let count = Int(countText),
                    count >= 1
                else { return nil }
                guard let bodyTokens = tokenizeGridTrackList(parts[1]), !bodyTokens.isEmpty else {
                    return nil
                }
                var segTracks: [GridTrackSize] = []
                var segLines: [[String]] = [[]]
                for bodyToken in bodyTokens {
                    if let names = parseGridLineNames(bodyToken) {
                        segLines[segTracks.count].append(contentsOf: names)
                    } else if bodyToken.lowercased().hasPrefix("repeat(") {
                        // CSS Grid 2 §7.2.3.1 disallows nested repeat().
                        return nil
                    } else {
                        guard let size = parseGridTrackSize(bodyToken, context: context) else { return nil }
                        segTracks.append(size)
                        segLines.append([])
                    }
                }
                guard !segTracks.isEmpty,
                    count <= (Self.maxGridTrackCount - tracks.count) / segTracks.count
                else { return nil }
                for _ in 0..<count {
                    for (index, track) in segTracks.enumerated() {
                        lineNames[tracks.count].append(contentsOf: segLines[index])
                        tracks.append(track)
                        lineNames.append([])
                    }
                    lineNames[tracks.count].append(contentsOf: segLines[segTracks.count])
                }
            } else {
                guard tracks.count < Self.maxGridTrackCount,
                    let size = parseGridTrackSize(token, context: context)
                else { return nil }
                tracks.append(size)
                lineNames.append([])
            }
        }
        guard !tracks.isEmpty else { return nil }
        return ParsedGridTrackList(tracks: tracks, lineNames: lineNames)
    }

    private static func linearLengthsEqual(_ a: LinearLengthPercent, _ b: LinearLengthPercent) -> Bool {
        abs(a.px - b.px) < 1e-9 && abs(a.percent - b.percent) < 1e-9
    }

    private static func gridTrackBreadthsEqual(_ a: GridTrackBreadth, _ b: GridTrackBreadth) -> Bool {
        switch (a, b) {
        case (.length(let la), .length(let lb)):
            return linearLengthsEqual(la, lb)
        case (.flex(let fa), .flex(let fb)):
            return abs(fa - fb) < 1e-9
        case (.keyword(let ka), .keyword(let kb)):
            return ka == kb
        default:
            return false
        }
    }

    private static func gridTrackListsEqual(_ a: ParsedGridTrackList, _ b: ParsedGridTrackList) -> Bool {
        guard a.tracks.count == b.tracks.count, a.lineNames == b.lineNames else { return false }
        for (ta, tb) in zip(a.tracks, b.tracks) {
            switch (ta, tb) {
            case (.breadth(let ba), .breadth(let bb)):
                if !gridTrackBreadthsEqual(ba, bb) { return false }
            case (.fitContent(let la), .fitContent(let lb)):
                if !linearLengthsEqual(la, lb) { return false }
            case (.minmax(let minA, let maxA), .minmax(let minB, let maxB)):
                if !gridTrackBreadthsEqual(minA, minB) || !gridTrackBreadthsEqual(maxA, maxB) {
                    return false
                }
            default:
                return false
            }
        }
        return true
    }

    private static func combinedLength(
        _ a: LinearLengthPercent,
        _ b: LinearLengthPercent,
        by operation: CSSValueCombination,
        nonNegative: Bool
    ) -> String? {
        var px = operation.number(a.px, b.px)
        var pct = operation.number(a.percent, b.percent)
        guard px.isFinite, pct.isFinite else { return nil }
        if abs(px) < 1e-9 { px = 0 }
        if abs(pct) < 1e-9 { pct = 0 }
        return formatLengthPercent(px: px, percent: pct, nonNegative: nonNegative)
    }

    private static func combineGridTrackBreadth(
        _ a: GridTrackBreadth,
        _ b: GridTrackBreadth,
        by operation: CSSValueCombination
    ) -> String? {
        switch (a, b) {
        case (.length(let la), .length(let lb)):
            return combinedLength(la, lb, by: operation, nonNegative: true)
        case (.flex(let fa), .flex(let fb)):
            let value = operation.number(fa, fb)
            guard value.isFinite else { return nil }
            return "\(formatNumber(value < 1e-9 ? 0 : value))fr"
        case (.keyword(let ka), .keyword(let kb)) where ka == kb:
            return ka
        default:
            // In an additive list, an incompatible breadth replaces only its own component.
            guard case .add = operation else { return nil }
            return b.text
        }
    }

    private static func combineGridTrackList(
        from: String,
        to: String,
        by operation: CSSValueCombination,
        context: CSSInterpolationContext
    ) -> String? {
        guard let a = parseGridTrackList(from, context: context),
            let b = parseGridTrackList(to, context: context),
            a.tracks.count == b.tracks.count
        else { return nil }

        var parts: [String] = []
        parts.reserveCapacity(a.tracks.count * 2 + 1)
        let lineNames = operation.discrete(a.lineNames, b.lineNames)
        for index in a.tracks.indices {
            let names = lineNames[index]
            if !names.isEmpty {
                parts.append("[" + names.joined(separator: " ") + "]")
            }
            switch (a.tracks[index], b.tracks[index]) {
            case (.breadth(let ba), .breadth(let bb)):
                guard let value = combineGridTrackBreadth(ba, bb, by: operation) else { return nil }
                parts.append(value)
            case (.fitContent(let la), .fitContent(let lb)):
                guard let length = combinedLength(la, lb, by: operation, nonNegative: true) else {
                    return nil
                }
                parts.append("fit-content(\(length))")
            case (.minmax(let minA, let maxA), .minmax(let minB, let maxB)):
                guard let minValue = combineGridTrackBreadth(minA, minB, by: operation),
                    let maxValue = combineGridTrackBreadth(maxA, maxB, by: operation)
                else { return nil }
                parts.append("minmax(\(minValue), \(maxValue))")
            default:
                guard case .add = operation else { return nil }
                parts.append(b.tracks[index].text)
            }
        }
        let trailing = lineNames[a.tracks.count]
        if !trailing.isEmpty {
            parts.append("[" + trailing.joined(separator: " ") + "]")
        }
        return parts.joined(separator: " ")
    }

    // MARK: - Zoom, Aspect Ratio, Font Size Adjust, Background Image

    private static func parseZoom(_ raw: String) -> Double? {
        let text = raw.trimmingCharacters(in: .cssWhitespace)
        guard !text.isEmpty else { return nil }
        if text.utf8.last == 0x25 {
            guard let pct = cssNumber(String(text.dropLast())), pct.isFinite, pct >= 0 else { return nil }
            return pct / 100.0
        }
        guard let num = cssNumber(text), num.isFinite, num >= 0 else { return nil }
        return num
    }

    private enum ParsedAspectRatio: Equatable {
        case autoOnly
        case ratio(Double)
        case autoWithRatio(Double)
    }

    private static func parseAspectRatio(_ raw: String) -> ParsedAspectRatio? {
        let text = raw.trimmingCharacters(in: .cssWhitespace)
        guard !text.isEmpty, let parsed = CSSAspectRatio(text) else { return nil }
        switch parsed {
        case .auto(let fallback):
            guard let ratio = fallback, ratio.isFinite, ratio > 0 else { return .autoOnly }
            return .autoWithRatio(ratio)
        case .ratio(let ratio):
            guard ratio.isFinite, ratio > 0 else { return .autoOnly }
            return .ratio(ratio)
        }
    }

    private static func formatAspectRatio(_ ratio: Double, withAuto: Bool) -> String {
        let serialized = "\(formatNumber(ratio)) / 1"
        return withAuto ? "auto \(serialized)" : serialized
    }

    private static func aspectRatiosEqual(_ lhs: String, _ rhs: String) -> Bool {
        guard let a = parseAspectRatio(lhs), let b = parseAspectRatio(rhs) else {
            return lhs.lowercased() == rhs.lowercased()
        }
        switch (a, b) {
        case (.autoOnly, .autoOnly):
            return true
        case (.ratio(let ra), .ratio(let rb)), (.autoWithRatio(let ra), .autoWithRatio(let rb)):
            return abs(ra - rb) < 1e-9
        default:
            return false
        }
    }

    private static func interpolateAspectRatio(from: String, to: String, progress p: Double) -> String? {
        guard p.isFinite, let a = parseAspectRatio(from), let b = parseAspectRatio(to) else { return nil }
        let ra: Double
        let rb: Double
        let withAuto: Bool
        switch (a, b) {
        case (.ratio(let fa), .ratio(let fb)):
            ra = fa
            rb = fb
            withAuto = false
        case (.autoWithRatio(let fa), .autoWithRatio(let fb)):
            ra = fa
            rb = fb
            withAuto = true
        default:
            return nil
        }
        // CSS Values 4 §11.1: <ratio> interpolates linearly in log space.
        let value: Double =
            if p == 0 {
                ra
            } else if p == 1 {
                rb
            } else {
                exp(log(ra) + (log(rb) - log(ra)) * p)
            }
        guard value.isFinite, value > 0 else { return nil }
        return formatAspectRatio(value, withAuto: withAuto)
    }

    private static func compositeAspectRatio(underlying: String, effect: String) -> String? {
        guard let a = parseAspectRatio(underlying), let b = parseAspectRatio(effect) else { return nil }
        switch (a, b) {
        case (.ratio(let ra), .ratio(let rb)):
            let product = ra * rb
            guard product.isFinite, product > 0 else { return nil }
            return formatAspectRatio(product, withAuto: false)
        case (.autoWithRatio(let ra), .autoWithRatio(let rb)):
            let product = ra * rb
            guard product.isFinite, product > 0 else { return nil }
            return formatAspectRatio(product, withAuto: true)
        default:
            return nil
        }
    }

    private static func formatFontSizeAdjust(metric: CSSFontSizeAdjust.Metric, value: Double) -> String {
        let number = formatNumber(value)
        return metric == .exHeight ? number : "\(metric.rawValue) \(number)"
    }

    private static func fontSizeAdjustsEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.trimmingCharacters(in: .cssWhitespace)
        let b = rhs.trimmingCharacters(in: .cssWhitespace)
        if a.asciiLowercased == "none" && b.asciiLowercased == "none" { return true }
        guard let pa = CSSFontSizeAdjust.parse(a), let pb = CSSFontSizeAdjust.parse(b),
            pa.metric == pb.metric
        else { return false }
        switch (pa.value, pb.value) {
        case (.fromFont, .fromFont):
            return true
        case (.number(let va), .number(let vb)):
            return abs(va - vb) < 1e-9
        default:
            return false
        }
    }

    private static func interpolateFontSizeAdjust(from: String, to: String, progress p: Double) -> String? {
        guard p.isFinite,
            let a = CSSFontSizeAdjust.parse(from),
            let b = CSSFontSizeAdjust.parse(to),
            a.metric == b.metric,
            case .number(let va) = a.value,
            case .number(let vb) = b.value
        else { return nil }
        let value = max(0, p == 1 ? vb : va + (vb - va) * p)
        guard value.isFinite else { return nil }
        return formatFontSizeAdjust(metric: a.metric, value: value)
    }

    private static func compositeFontSizeAdjust(underlying: String, effect: String) -> String? {
        guard let a = CSSFontSizeAdjust.parse(underlying),
            let b = CSSFontSizeAdjust.parse(effect),
            a.metric == b.metric,
            case .number(let va) = a.value,
            case .number(let vb) = b.value
        else { return nil }
        let sum = max(0, va + vb)
        guard sum.isFinite else { return nil }
        return formatFontSizeAdjust(metric: a.metric, value: sum)
    }

    private static func parseBackgroundImageLayers(_ raw: String) -> [String]? {
        let trimmed = raw.trimmingCharacters(in: .cssWhitespace)
        guard !trimmed.isEmpty, !trimmed.hasSuffix(",") else { return nil }
        let parts = CSSComponentScanner.splitTopLevel(trimmed, separator: ",", keepEmptyLast: true)
        guard !parts.isEmpty else { return nil }
        var layers: [String] = []
        layers.reserveCapacity(parts.count)
        for part in parts {
            let token = part.trimmingCharacters(in: .cssWhitespace)
            guard !token.isEmpty, let normalized = normalizedBackgroundImage(token) else { return nil }
            layers.append(normalized)
        }
        return layers
    }

    private static func backgroundImagesEqual(_ lhs: String, _ rhs: String) -> Bool {
        guard let a = parseBackgroundImageLayers(lhs),
            let b = parseBackgroundImageLayers(rhs),
            let count = safeLCM(a.count, b.count)
        else { return lhs.lowercased() == rhs.lowercased() }
        for index in 0..<count {
            if a[index % a.count] != b[index % b.count] { return false }
        }
        return true
    }

    private static func interpolateBackgroundImage(from: String, to: String, progress p: Double) -> String? {
        guard p.isFinite,
            let fromLayers = parseBackgroundImageLayers(from),
            let toLayers = parseBackgroundImageLayers(to),
            let count = safeLCM(fromLayers.count, toLayers.count)
        else { return nil }
        var result: [String] = []
        result.reserveCapacity(count)
        var hasInterpolatedImage = false
        for index in 0..<count {
            let f = fromLayers[index % fromLayers.count]
            let t = toLayers[index % toLayers.count]
            let fNone = f.asciiLowercased == "none"
            let tNone = t.asciiLowercased == "none"
            if fNone || tNone {
                guard fNone && tNone else { return nil }
                result.append("none")
                continue
            }
            hasInterpolatedImage = true
            if f == t || p <= 0 {
                result.append(f)
            } else if p >= 1 {
                result.append(t)
            } else {
                let fromWeight = formatNumber(clamp01(1 - p) * 100) + "%"
                let toWeight = formatNumber(clamp01(p) * 100) + "%"
                result.append("cross-fade(\(fromWeight) \(f), \(toWeight) \(t))")
            }
        }
        guard hasInterpolatedImage else { return nil }
        return result.joined(separator: ", ")
    }

    // MARK: - Utilities

    private static func clamp01(_ value: Double) -> Double { min(1, max(0, value)) }

    package static func formatNumber(_ value: Double) -> String {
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

    /// Overflow-safe LCM for repeatable lists.
    static func safeLCM(_ a: Int, _ b: Int) -> Int? {
        guard a > 0, b > 0 else { return nil }
        let (product, overflow) = (a / gcd(a, b)).multipliedReportingOverflow(by: b)
        return overflow ? nil : product
    }
}
