import CSS
import Foundation
import JavaScript
import simd

/// CSS Typed OM 1 §4.5 `CSSPositionValue` backing state.
final class PositionStyleValue: StyleValueState {
    /// `CSSNumericValue` objects matching `<length-percentage>`.
    var x: JSObject
    var y: JSObject

    init(x: JSObject, y: JSObject) {
        self.x = x
        self.y = y
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(.object(x))
        graph.visit(.object(y))
    }

    override func text(_ context: JSContext) throws -> String {
        let xText = try x.typedValue()?.text(context) ?? ""
        let yText = try y.typedValue()?.text(context) ?? ""
        return "\(xText) \(yText)"
    }
}

/// Supported color spaces for the 7 fixed `CSSColorValue` subclasses.
enum TypedColorSpace: String, CaseIterable {
    case rgb
    case hsl
    case hwb
    case lab
    case lch
    case oklab
    case oklch

    init?(colorSpaceName: String) {
        switch colorSpaceName.asciiLowercased {
        case "rgb": self = .rgb
        case "hsl": self = .hsl
        case "hwb": self = .hwb
        case "lab": self = .lab
        case "lch": self = .lch
        case "oklab": self = .oklab
        case "oklch": self = .oklch
        default: return nil
        }
    }

    var interfaceKind: TypedOMInterfaces.Kind {
        switch self {
        case .rgb: .rgb
        case .hsl: .hsl
        case .hwb: .hwb
        case .lab: .lab
        case .lch: .lch
        case .oklab: .oklab
        case .oklch: .oklch
        }
    }

    var channelNames: (String, String, String) {
        switch self {
        case .rgb: ("r", "g", "b")
        case .hsl: ("h", "s", "l")
        case .hwb: ("h", "w", "b")
        case .lab: ("l", "a", "b")
        case .lch: ("l", "c", "h")
        case .oklab: ("l", "a", "b")
        case .oklch: ("l", "c", "h")
        }
    }

    enum ChannelKind {
        case angle
        case percentOrNumber(percentReference: Double)
    }

    var channelKinds: (ChannelKind, ChannelKind, ChannelKind) {
        switch self {
        case .rgb:
            (
                .percentOrNumber(percentReference: 1), .percentOrNumber(percentReference: 1),
                .percentOrNumber(percentReference: 1)
            )
        case .hsl:
            (.angle, .percentOrNumber(percentReference: 100), .percentOrNumber(percentReference: 100))
        case .hwb:
            (.angle, .percentOrNumber(percentReference: 100), .percentOrNumber(percentReference: 100))
        case .lab:
            (
                .percentOrNumber(percentReference: 100), .percentOrNumber(percentReference: 125),
                .percentOrNumber(percentReference: 125)
            )
        case .lch:
            (.percentOrNumber(percentReference: 100), .percentOrNumber(percentReference: 150), .angle)
        case .oklab:
            (
                .percentOrNumber(percentReference: 1), .percentOrNumber(percentReference: 0.4),
                .percentOrNumber(percentReference: 0.4)
            )
        case .oklch:
            (.percentOrNumber(percentReference: 1), .percentOrNumber(percentReference: 0.4), .angle)
        }
    }
}

/// Predefined color spaces supported by CSS Color 4/5 `color(...)` (`CSSColor`).
enum PredefinedColorFunctionSpace: String, CaseIterable {
    case srgb
    case srgbLinear = "srgb-linear"
    case displayP3 = "display-p3"
    case a98RGB = "a98-rgb"
    case prophotoRGB = "prophoto-rgb"
    case rec2020
    case xyz
    case xyzD50 = "xyz-d50"
    case xyzD65 = "xyz-d65"

    init?(colorSpaceName: String) {
        self.init(rawValue: colorSpaceName.asciiLowercased)
    }

    /// CSS Color 4 §15.5: `xyz` is an alias of `xyz-d65` and serializes as `xyz-d65`.
    var canonicalName: String {
        self == .xyz ? "xyz-d65" : rawValue
    }
}

/// Unified conversion target for `CSSColorValue.prototype.to(colorSpace)`.
enum ColorConversionTarget {
    case subclass(TypedColorSpace)
    case predefined(PredefinedColorFunctionSpace)

    init?(colorSpaceName: String) {
        if let subclass = TypedColorSpace(colorSpaceName: colorSpaceName) {
            self = .subclass(subclass)
        } else if let predefined = PredefinedColorFunctionSpace(colorSpaceName: colorSpaceName) {
            self = .predefined(predefined)
        } else {
            return nil
        }
    }
}

/// Base backing state for `CSSColorValue` so `StylePropertyMap` recognizes all color subclasses,
/// including both the 7 named subclasses and `CSSColor`.
class ColorStyleValue: StyleValueState {
    var alpha: JSObject

    init(alpha: JSObject) {
        self.alpha = alpha
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(.object(alpha))
    }

    func serializeAlpha(_ object: JSObject, context: JSContext) throws -> String? {
        if let keyword = object.hostState as? KeywordStyleValue { return keyword.value }
        if let unit = object.hostState as? UnitStyleValue {
            let value = unit.unit == "percent" ? unit.value / 100 : unit.value
            if abs(value - 1) < 1e-12 { return nil }
            return try object.typedValue()?.text(context) ?? "1"
        }
        return try object.typedValue()?.text(context)
    }

    static func formatNumber(_ value: Double) -> String {
        let cleaned = abs(value) < 1e-12 ? 0 : value
        return CSSTypedNumber.unit(cleaned, "number").cssText
    }
}

/// CSS Color 5 / Typed OM backing state for the 7 named `CSSColorValue` subclasses.
final class FixedColorStyleValue: ColorStyleValue {
    let space: TypedColorSpace
    var c0: JSObject
    var c1: JSObject
    var c2: JSObject

    init(space: TypedColorSpace, c0: JSObject, c1: JSObject, c2: JSObject, alpha: JSObject) {
        self.space = space
        self.c0 = c0
        self.c1 = c1
        self.c2 = c2
        super.init(alpha: alpha)
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(.object(c0))
        graph.visit(.object(c1))
        graph.visit(.object(c2))
        super.visitReferences(&graph)
    }

    override func text(_ context: JSContext) throws -> String {
        let s0 = try serializeChannel(c0, index: 0, context: context)
        let s1 = try serializeChannel(c1, index: 1, context: context)
        let s2 = try serializeChannel(c2, index: 2, context: context)
        let alphaText = try serializeAlpha(alpha, context: context)
        let suffix = alphaText.map { " / \($0)" } ?? ""
        return "\(space.rawValue)(\(s0) \(s1) \(s2)\(suffix))"
    }

    private func serializeChannel(_ object: JSObject, index: Int, context: JSContext) throws -> String {
        if let keyword = object.hostState as? KeywordStyleValue { return keyword.value }
        if space == .rgb, let unit = object.hostState as? UnitStyleValue, unit.unit == "number" {
            return "\(Self.formatNumber(unit.value * 100))%"
        }
        if space == .hsl || space == .hwb, index > 0,
            let unit = object.hostState as? UnitStyleValue, unit.unit == "number"
        {
            return "\(Self.formatNumber(unit.value))%"
        }
        return try object.typedValue()?.text(context) ?? "0"
    }
}

/// CSS Color 5 / Typed OM backing state for `CSSColor` (`color(<colorspace> <channels...> [/ <alpha>])`).
final class ColorFunctionStyleValue: ColorStyleValue {
    /// A `CSSKeywordValue` holding the predefined space name or `<dashed-ident>`.
    var colorSpace: JSObject
    /// Channel `CSSNumericValue` or `CSSKeywordValue('none')` objects.
    var channels: [JSObject]
    /// Cached live array wrapper exposed via `.channels`.
    var channelsObject: JSObject?

    init(colorSpace: JSObject, channels: [JSObject], alpha: JSObject) {
        self.colorSpace = colorSpace
        self.channels = channels
        super.init(alpha: alpha)
    }

    var colorSpaceName: String {
        (colorSpace.hostState as? KeywordStyleValue)?.value ?? ""
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(.object(colorSpace))
        channels.claimStorage()
        for channel in channels { graph.visit(.object(channel)) }
        if let channelsObject { graph.visit(.object(channelsObject)) }
        super.visitReferences(&graph)
    }

    override func text(_ context: JSContext) throws -> String {
        let rawSpace = colorSpaceName
        let serializedSpace: String
        if let predefined = PredefinedColorFunctionSpace(colorSpaceName: rawSpace) {
            serializedSpace = predefined.canonicalName
        } else {
            serializedSpace = rawSpace
        }
        let channelParts = try channels.map { channel -> String in
            if let keyword = channel.hostState as? KeywordStyleValue { return keyword.value }
            return try channel.typedValue()?.text(context) ?? "0"
        }
        let body = ([serializedSpace] + channelParts).joined(separator: " ")
        let alphaText = try serializeAlpha(alpha, context: context)
        let suffix = alphaText.map { " / \($0)" } ?? ""
        return "color(\(body)\(suffix))"
    }
}

/// Exact CSS Color 4 color space math using unclamped CIE XYZ D65 as the 3D connection space.
private enum TypedColorMath {
    private static let kappa = 24389.0 / 27.0
    private static let epsilon = 216.0 / 24389.0
    private static let d50White = SIMD3<Double>(0.3457 / 0.3585, 1.0, (1.0 - 0.3457 - 0.3585) / 0.3585)

    static func srgbTransfer(_ component: Double) -> Double {
        let sign = component < 0 ? -1.0 : 1.0
        let absValue = abs(component)
        if absValue <= 0.0031308 { return sign * 12.92 * absValue }
        return sign * (1.055 * pow(absValue, 1.0 / 2.4) - 0.055)
    }

    static func inverseSRGBTransfer(_ component: Double) -> Double {
        let sign = component < 0 ? -1.0 : 1.0
        let absValue = abs(component)
        if absValue <= 0.04045 { return sign * absValue / 12.92 }
        return sign * pow((absValue + 0.055) / 1.055, 2.4)
    }

    static func srgbToLinear(_ srgb: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(inverseSRGBTransfer(srgb.x), inverseSRGBTransfer(srgb.y), inverseSRGBTransfer(srgb.z))
    }

    static func linearToSRGB(_ linear: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(srgbTransfer(linear.x), srgbTransfer(linear.y), srgbTransfer(linear.z))
    }

    static func linearSRGBToXYZD65(_ c: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(
            0.41239079926595934 * c.x + 0.357584339383878 * c.y + 0.1804807884018343 * c.z,
            0.21263900587151036 * c.x + 0.715168678767756 * c.y + 0.07219231536073371 * c.z,
            0.01933081871559185 * c.x + 0.11919477979462598 * c.y + 0.9505321522496607 * c.z
        )
    }

    static func xyzD65ToLinearSRGB(_ c: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(
            3.2409699419045226 * c.x - 1.537383177570094 * c.y - 0.4986107602930034 * c.z,
            -0.9692436362808796 * c.x + 1.8759675015077202 * c.y + 0.04155505740717559 * c.z,
            0.05563007969699366 * c.x - 0.20397695888897652 * c.y + 1.0569715142428786 * c.z
        )
    }

    static func xyzD65ToD50(_ c: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(
            1.0479298208405488 * c.x + 0.022946793341019088 * c.y - 0.05019222954313557 * c.z,
            0.029627815688159344 * c.x + 0.9904344845732490 * c.y - 0.01707382502938514 * c.z,
            -0.009243058152591178 * c.x + 0.015055144896577895 * c.y + 0.7518742899580008 * c.z
        )
    }

    static func xyzD50ToD65(_ c: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(
            0.9554734527042182 * c.x - 0.023098536874261423 * c.y + 0.0632593086610217 * c.z,
            -0.028369706963208136 * c.x + 1.0099954580058226 * c.y + 0.021041398966943008 * c.z,
            0.012314001688319899 * c.x - 0.020507696433477912 * c.y + 1.3303659366080753 * c.z
        )
    }

    static func labToXYZD65(_ lab: SIMD3<Double>) -> SIMD3<Double> {
        let f1 = (lab.x + 16.0) / 116.0
        let f0 = lab.y / 500.0 + f1
        let f2 = f1 - lab.z / 200.0
        let x = f0 * f0 * f0 > epsilon ? f0 * f0 * f0 : (116.0 * f0 - 16.0) / kappa
        let y = lab.x > kappa * epsilon ? f1 * f1 * f1 : lab.x / kappa
        let z = f2 * f2 * f2 > epsilon ? f2 * f2 * f2 : (116.0 * f2 - 16.0) / kappa
        return xyzD50ToD65(SIMD3(x, y, z) * d50White)
    }

    static func xyzD65ToLab(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
        let scaled = xyzD65ToD50(xyz) / d50White
        func f(_ t: Double) -> Double {
            t > epsilon ? cbrt(t) : (kappa * t + 16.0) / 116.0
        }
        let fx = f(scaled.x)
        let fy = f(scaled.y)
        let fz = f(scaled.z)
        return SIMD3(116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz))
    }

    static func oklabToLinearSRGB(_ oklab: SIMD3<Double>) -> SIMD3<Double> {
        let lms = SIMD3(
            oklab.x + 0.3963377774 * oklab.y + 0.2158037573 * oklab.z,
            oklab.x - 0.1055613458 * oklab.y - 0.0638541728 * oklab.z,
            oklab.x - 0.0894841775 * oklab.y - 1.2914855480 * oklab.z
        )
        let cubed = lms * lms * lms
        return SIMD3(
            4.0767416621 * cubed.x - 3.3077115913 * cubed.y + 0.2309699292 * cubed.z,
            -1.2684380046 * cubed.x + 2.6097574011 * cubed.y - 0.3413193965 * cubed.z,
            -0.0041960863 * cubed.x - 0.7034186147 * cubed.y + 1.7076147010 * cubed.z
        )
    }

    static func linearSRGBToOKLab(_ linear: SIMD3<Double>) -> SIMD3<Double> {
        let lms = SIMD3(
            0.4122214708 * linear.x + 0.5363325363 * linear.y + 0.0514459929 * linear.z,
            0.2119034982 * linear.x + 0.6806995451 * linear.y + 0.1073969566 * linear.z,
            0.0883024619 * linear.x + 0.2817188376 * linear.y + 0.6299787005 * linear.z
        )
        let root = SIMD3(cbrt(lms.x), cbrt(lms.y), cbrt(lms.z))
        return SIMD3(
            0.2104542553 * root.x + 0.7936177850 * root.y - 0.0040720468 * root.z,
            1.9779984951 * root.x - 2.4285922050 * root.y + 0.4505937099 * root.z,
            0.0259040371 * root.x + 0.7827717662 * root.y - 0.8086757660 * root.z
        )
    }

    static func normalizeHue(_ degrees: Double) -> Double {
        let wrapped = degrees.truncatingRemainder(dividingBy: 360)
        return wrapped < 0 ? wrapped + 360 : wrapped
    }

    static func hslToSRGB(h: Double, sPercent: Double, lPercent: Double) -> SIMD3<Double> {
        let hue = normalizeHue(h)
        let s = sPercent / 100
        let l = lPercent / 100
        let chroma = (1 - abs(2 * l - 1)) * s
        let x = chroma * (1 - abs((hue / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = l - chroma / 2
        let rgb: (Double, Double, Double)
        switch hue {
        case 0..<60: rgb = (chroma, x, 0)
        case 60..<120: rgb = (x, chroma, 0)
        case 120..<180: rgb = (0, chroma, x)
        case 180..<240: rgb = (0, x, chroma)
        case 240..<300: rgb = (x, 0, chroma)
        default: rgb = (chroma, 0, x)
        }
        return SIMD3(rgb.0 + m, rgb.1 + m, rgb.2 + m)
    }

    static func srgbToHSL(_ srgb: SIMD3<Double>) -> (h: Double, sPercent: Double, lPercent: Double) {
        let r = srgb.x
        let g = srgb.y
        let b = srgb.z
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let l = (maxC + minC) / 2
        guard delta > 1e-12 else { return (0, 0, l * 100) }
        let denom = 1 - abs(2 * l - 1)
        let s = denom > 1e-12 ? delta / denom : 0
        var h: Double
        if maxC == r {
            h = 60 * (((g - b) / delta).truncatingRemainder(dividingBy: 6))
        } else if maxC == g {
            h = 60 * (((b - r) / delta) + 2)
        } else {
            h = 60 * (((r - g) / delta) + 4)
        }
        if h < 0 { h += 360 }
        return (h, s * 100, l * 100)
    }

    static func hwbToSRGB(h: Double, wPercent: Double, bPercent: Double) -> SIMD3<Double> {
        let w = wPercent / 100
        let b = bPercent / 100
        if w + b >= 1 {
            let gray = w / (w + b)
            return SIMD3(gray, gray, gray)
        }
        let pure = hslToSRGB(h: h, sPercent: 100, lPercent: 50)
        let scale = 1 - w - b
        return SIMD3(pure.x * scale + w, pure.y * scale + w, pure.z * scale + w)
    }

    static func srgbToHWB(_ srgb: SIMD3<Double>) -> (h: Double, wPercent: Double, bPercent: Double) {
        let white = min(srgb.x, min(srgb.y, srgb.z))
        let black = 1 - max(srgb.x, max(srgb.y, srgb.z))
        let (h, _, _) = srgbToHSL(srgb)
        let hue = white + black >= 1 - 1e-9 ? 0 : h
        return (hue, white * 100, black * 100)
    }

    static func toXYZD65(space: TypedColorSpace, c0: Double, c1: Double, c2: Double) -> SIMD3<Double> {
        switch space {
        case .rgb:
            return linearSRGBToXYZD65(srgbToLinear(SIMD3(c0, c1, c2)))
        case .hsl:
            return linearSRGBToXYZD65(srgbToLinear(hslToSRGB(h: c0, sPercent: c1, lPercent: c2)))
        case .hwb:
            return linearSRGBToXYZD65(srgbToLinear(hwbToSRGB(h: c0, wPercent: c1, bPercent: c2)))
        case .lab:
            return labToXYZD65(SIMD3(c0, c1, c2))
        case .lch:
            let rad = c2 * .pi / 180
            return labToXYZD65(SIMD3(c0, c1 * cos(rad), c1 * sin(rad)))
        case .oklab:
            return linearSRGBToXYZD65(oklabToLinearSRGB(SIMD3(c0, c1, c2)))
        case .oklch:
            let rad = c2 * .pi / 180
            return linearSRGBToXYZD65(oklabToLinearSRGB(SIMD3(c0, c1 * cos(rad), c1 * sin(rad))))
        }
    }

    static func fromXYZD65(_ xyz: SIMD3<Double>, to space: TypedColorSpace) -> (Double, Double, Double) {
        func clean(_ v: Double) -> Double { abs(v) < 1e-12 ? 0 : v }
        switch space {
        case .rgb:
            let srgb = linearToSRGB(xyzD65ToLinearSRGB(xyz))
            return (clean(srgb.x), clean(srgb.y), clean(srgb.z))
        case .hsl:
            let hsl = srgbToHSL(linearToSRGB(xyzD65ToLinearSRGB(xyz)))
            return (clean(hsl.h), clean(hsl.sPercent), clean(hsl.lPercent))
        case .hwb:
            let hwb = srgbToHWB(linearToSRGB(xyzD65ToLinearSRGB(xyz)))
            return (clean(hwb.h), clean(hwb.wPercent), clean(hwb.bPercent))
        case .lab:
            let lab = xyzD65ToLab(xyz)
            return (clean(lab.x), clean(lab.y), clean(lab.z))
        case .lch:
            let lab = xyzD65ToLab(xyz)
            let chroma = hypot(lab.y, lab.z)
            let hue = chroma < 1e-4 ? 0 : normalizeHue(atan2(lab.z, lab.y) * 180 / .pi)
            return (clean(lab.x), clean(chroma), clean(hue))
        case .oklab:
            let oklab = linearSRGBToOKLab(xyzD65ToLinearSRGB(xyz))
            return (clean(oklab.x), clean(oklab.y), clean(oklab.z))
        case .oklch:
            let oklab = linearSRGBToOKLab(xyzD65ToLinearSRGB(xyz))
            let chroma = hypot(oklab.y, oklab.z)
            let hue = chroma < 1e-6 ? 0 : normalizeHue(atan2(oklab.z, oklab.y) * 180 / .pi)
            return (clean(oklab.x), clean(chroma), clean(hue))
        }
    }

    static func toXYZD65(
        predefined space: PredefinedColorFunctionSpace,
        c0: Double,
        c1: Double,
        c2: Double
    ) -> SIMD3<Double> {
        let c = SIMD3(c0, c1, c2)
        switch space {
        case .srgb:
            return linearSRGBToXYZD65(srgbToLinear(c))
        case .srgbLinear:
            return linearSRGBToXYZD65(c)
        case .displayP3:
            let lin = srgbToLinear(c)
            return SIMD3(
                0.4865709486482162 * lin.x + 0.26566769316909306 * lin.y + 0.1982172852343625 * lin.z,
                0.2289745640697488 * lin.x + 0.6917385218365064 * lin.y + 0.079286914093745 * lin.z,
                0.04511338185890264 * lin.y + 1.043944368900976 * lin.z
            )
        case .a98RGB:
            func invA98(_ v: Double) -> Double { (v < 0 ? -1 : 1) * pow(abs(v), 563.0 / 256.0) }
            let lin = SIMD3(invA98(c.x), invA98(c.y), invA98(c.z))
            return SIMD3(
                0.5766690429101305 * lin.x + 0.1855582379065463 * lin.y + 0.1882286462349947 * lin.z,
                0.29734497525053605 * lin.x + 0.6273635662554661 * lin.y + 0.07529145849399788 * lin.z,
                0.02703136138641234 * lin.x + 0.07068885253582723 * lin.y + 0.9913375368376388 * lin.z
            )
        case .prophotoRGB:
            func invProPhoto(_ v: Double) -> Double {
                let a = abs(v)
                return a <= 16.0 / 512.0 ? v / 16.0 : (v < 0 ? -1 : 1) * pow(a, 1.8)
            }
            let lin = SIMD3(invProPhoto(c.x), invProPhoto(c.y), invProPhoto(c.z))
            let xyzD50 = SIMD3(
                0.7977604896723027 * lin.x + 0.13518583717574031 * lin.y + 0.0313493495815248 * lin.z,
                0.2880711282292934 * lin.x + 0.7118432178101014 * lin.y + 0.00008565396060525902 * lin.z,
                0.8251046025104601 * lin.z
            )
            return xyzD50ToD65(xyzD50)
        case .rec2020:
            func invRec2020(_ v: Double) -> Double {
                let alpha = 1.09929682680944
                let beta = 0.018053968510807
                let a = abs(v)
                return a < beta * 4.5 ? v / 4.5 : (v < 0 ? -1 : 1) * pow((a + alpha - 1) / alpha, 1 / 0.45)
            }
            let lin = SIMD3(invRec2020(c.x), invRec2020(c.y), invRec2020(c.z))
            return SIMD3(
                0.6369580483012914 * lin.x + 0.14461690358620832 * lin.y + 0.1688809751641721 * lin.z,
                0.2627002120112671 * lin.x + 0.6779980715188708 * lin.y + 0.05930171646986196 * lin.z,
                0.028072693049087428 * lin.y + 1.060985057710791 * lin.z
            )
        case .xyz, .xyzD65:
            return c
        case .xyzD50:
            return xyzD50ToD65(c)
        }
    }

    static func fromXYZD65(
        _ xyz: SIMD3<Double>,
        to predefined: PredefinedColorFunctionSpace
    ) -> (Double, Double, Double) {
        func clean(_ v: Double) -> Double { abs(v) < 1e-12 ? 0 : v }
        let out: SIMD3<Double>
        switch predefined {
        case .srgb:
            out = linearToSRGB(xyzD65ToLinearSRGB(xyz))
        case .srgbLinear:
            out = xyzD65ToLinearSRGB(xyz)
        case .displayP3:
            let lin = SIMD3(
                2.493496911941425 * xyz.x - 0.9313836179191239 * xyz.y - 0.40271078445071684 * xyz.z,
                -0.8294889695615747 * xyz.x + 1.7626640603183463 * xyz.y + 0.023624685841943577 * xyz.z,
                0.03584583024378447 * xyz.x - 0.07617238926804182 * xyz.y + 0.9568845240076872 * xyz.z
            )
            out = linearToSRGB(lin)
        case .a98RGB:
            let lin = SIMD3(
                2.0415879038107465 * xyz.x - 0.5650069742788596 * xyz.y - 0.34473135077832956 * xyz.z,
                -0.9692436362808798 * xyz.x + 1.8759675015077206 * xyz.y + 0.04155505740717561 * xyz.z,
                0.013444280632031142 * xyz.x - 0.11836239223101838 * xyz.y + 1.0151749943912054 * xyz.z
            )
            func enc(_ v: Double) -> Double { (v < 0 ? -1 : 1) * pow(abs(v), 256.0 / 563.0) }
            out = SIMD3(enc(lin.x), enc(lin.y), enc(lin.z))
        case .prophotoRGB:
            let xyzD50 = xyzD65ToD50(xyz)
            let lin = SIMD3(
                1.3457989731028281 * xyzD50.x - 0.25560752214902 * xyzD50.y - 0.05110628506753401 * xyzD50.z,
                -0.5446224939028347 * xyzD50.x + 1.5082327413132781 * xyzD50.y + 0.02053603239147973
                    * xyzD50.z,
                1.2119675456389454 * xyzD50.z
            )
            func enc(_ v: Double) -> Double {
                let a = abs(v)
                return a >= 1.0 / 512.0 ? (v < 0 ? -1 : 1) * pow(a, 1.0 / 1.8) : 16.0 * v
            }
            out = SIMD3(enc(lin.x), enc(lin.y), enc(lin.z))
        case .rec2020:
            let lin = SIMD3(
                1.7166511879712674 * xyz.x - 0.35567078377639233 * xyz.y - 0.25336628137365974 * xyz.z,
                -0.6666843518324892 * xyz.x + 1.6164812366349395 * xyz.y + 0.01576854581391113 * xyz.z,
                0.017639857445310783 * xyz.x - 0.042770613257808524 * xyz.y + 0.9421031212354738 * xyz.z
            )
            func enc(_ v: Double) -> Double {
                let alpha = 1.09929682680944
                let beta = 0.018053968510807
                let a = abs(v)
                return a > beta ? (v < 0 ? -1 : 1) * (alpha * pow(a, 0.45) - (alpha - 1)) : 4.5 * v
            }
            out = SIMD3(enc(lin.x), enc(lin.y), enc(lin.z))
        case .xyz, .xyzD65:
            out = xyz
        case .xyzD50:
            out = xyzD65ToD50(xyz)
        }
        return (clean(out.x), clean(out.y), clean(out.z))
    }
}

extension TypedOMInterfaces {
    static let positionProperties: Set<String> = [
        "object-position", "background-position", "perspective-origin",
        "mask-position", "offset-anchor", "offset-position",
    ]

    static let colorProperties: Set<String> = [
        "color", "background-color", "border-top-color", "border-right-color",
        "border-bottom-color", "border-left-color", "border-block-start-color",
        "border-block-end-color", "border-inline-start-color", "border-inline-end-color",
        "outline-color", "text-decoration-color", "column-rule-color", "caret-color",
        "accent-color", "fill", "stroke", "stop-color", "flood-color", "lighting-color",
        "-webkit-text-fill-color", "-webkit-text-stroke-color",
    ]

    static func isPositionProperty(_ property: String) -> Bool {
        positionProperties.contains(property)
    }

    static func isColorProperty(_ property: String) -> Bool {
        colorProperties.contains(property)
    }

    // MARK: Installation

    func installPositionAndColorValues() {
        installPositionValue()
        installColorValues()
    }

    private func installPositionValue() {
        let position = install(.position, inheriting: .styleValue, length: 2) { interfaces, arguments in
            let x = try interfaces.lengthPercentageNumeric(arguments[0])
            let y = try interfaces.lengthPercentageNumeric(arguments[1])
            return PositionStyleValue(x: x, y: y)
        }
        position.accessor(
            "x",
            get: {
                let state: PositionStyleValue = try Self.state($0, .position)
                return .object(state.x)
            },
            set: { [weak self] receiver, value in
                let state: PositionStyleValue = try Self.state(receiver, .position)
                if let self { state.x = try lengthPercentageNumeric(value) }
            }
        )
        position.accessor(
            "y",
            get: {
                let state: PositionStyleValue = try Self.state($0, .position)
                return .object(state.y)
            },
            set: { [weak self] receiver, value in
                let state: PositionStyleValue = try Self.state(receiver, .position)
                if let self { state.y = try lengthPercentageNumeric(value) }
            }
        )
    }

    private func lengthPercentageNumeric(_ value: JSValue) throws -> JSObject {
        guard case .object(let object) = value,
            let numeric = object.numericState,
            let type = numeric.type,
            type.matches(.length, percentages: true)
        else {
            throw JSError.type("Expected a CSSNumericValue representing a length or percentage")
        }
        return object
    }

    private func installColorValues() {
        let base = install(.color, inheriting: .styleValue) { interface in
            interface.method("to", length: 1) { [weak self] receiver, arguments in
                let state: ColorStyleValue = try Self.state(receiver, .color)
                guard let self else { throw JSError.host("Context closed") }
                guard let arg = arguments.first else { throw JSError.type("Missing color space") }
                let spaceName = try extractKeywordish(arg)
                return .object(try convert(state, to: spaceName))
            }
        }
        installStatic("parse", on: base, length: 1) { interfaces, arguments in
            let text = try interfaces.context.string(arguments[0])
            guard let parsed = interfaces.parseColorValue(text) else {
                throw JSHostException("SyntaxError", "Invalid CSS color")
            }
            return .object(parsed)
        }

        for space in TypedColorSpace.allCases {
            installColorSubclass(space)
        }
        installCSSColorInterface()
    }

    private func installColorSubclass(_ space: TypedColorSpace) {
        let names = space.channelNames
        let kinds = space.channelKinds
        let interface = install(space.interfaceKind, inheriting: .color, length: 3) { interfaces, arguments in
            let c0 = try interfaces.colorChannel(arguments[0], kind: kinds.0)
            let c1 = try interfaces.colorChannel(arguments[1], kind: kinds.1)
            let c2 = try interfaces.colorChannel(arguments[2], kind: kinds.2)
            let alpha = try interfaces.optionalColorAlpha(arguments.dropFirst(3).first)
            return FixedColorStyleValue(space: space, c0: c0, c1: c1, c2: c2, alpha: alpha)
        }

        func requireSpace(_ receiver: JSValue) throws -> FixedColorStyleValue {
            let state: FixedColorStyleValue = try Self.state(receiver, space.interfaceKind)
            guard state.space == space else {
                throw JSError.type("Expected a \(space.interfaceKind.rawValue)")
            }
            return state
        }

        interface.accessor(
            names.0,
            get: { .object(try requireSpace($0).c0) },
            set: { [weak self] receiver, value in
                let state = try requireSpace(receiver)
                if let self { state.c0 = try colorChannel(value, kind: kinds.0) }
            }
        )
        interface.accessor(
            names.1,
            get: { .object(try requireSpace($0).c1) },
            set: { [weak self] receiver, value in
                let state = try requireSpace(receiver)
                if let self { state.c1 = try colorChannel(value, kind: kinds.1) }
            }
        )
        interface.accessor(
            names.2,
            get: { .object(try requireSpace($0).c2) },
            set: { [weak self] receiver, value in
                let state = try requireSpace(receiver)
                if let self { state.c2 = try colorChannel(value, kind: kinds.2) }
            }
        )
        interface.accessor(
            "alpha",
            get: { .object(try requireSpace($0).alpha) },
            set: { [weak self] receiver, value in
                let state = try requireSpace(receiver)
                if let self {
                    state.alpha = try colorChannel(value, kind: .percentOrNumber(percentReference: 1))
                }
            }
        )
    }

    private func installCSSColorInterface() {
        let interface = install(.colorFunction, inheriting: .color, length: 2) { interfaces, arguments in
            let colorSpace = try interfaces.validatedColorFunctionSpace(arguments[0])
            let channels = try interfaces.validatedColorChannels(arguments[1])
            let alpha = try interfaces.optionalColorAlpha(arguments.dropFirst(2).first)
            return ColorFunctionStyleValue(colorSpace: colorSpace, channels: channels, alpha: alpha)
        }

        func requireColorFunction(_ receiver: JSValue) throws -> ColorFunctionStyleValue {
            try Self.state(receiver, .colorFunction)
        }

        interface.accessor(
            "colorSpace",
            get: { .object(try requireColorFunction($0).colorSpace) },
            set: { [weak self] receiver, value in
                let state = try requireColorFunction(receiver)
                if let self { state.colorSpace = try validatedColorFunctionSpace(value) }
            }
        )
        interface.accessor(
            "channels",
            get: { [weak self] receiver in
                let state = try requireColorFunction(receiver)
                guard let self else { throw JSError.host("Context closed") }
                return .object(try liveChannelsObject(for: state))
            },
            set: { [weak self] receiver, value in
                let state = try requireColorFunction(receiver)
                if let self { state.channels = try validatedColorChannels(value) }
            }
        )
        interface.accessor(
            "alpha",
            get: { .object(try requireColorFunction($0).alpha) },
            set: { [weak self] receiver, value in
                let state = try requireColorFunction(receiver)
                if let self {
                    state.alpha = try colorChannel(value, kind: .percentOrNumber(percentReference: 1))
                }
            }
        )
    }

    private func liveChannelsObject(for state: ColorFunctionStyleValue) throws -> JSObject {
        if let existing = state.channelsObject { return existing }
        let object: JSObject
        if case .object(let ctor) = context.globalObject["Array"],
            case .object(let proto) = ctor["prototype"]
        {
            object = context.makeHostObject(prototype: proto)
        } else {
            object = try context.makeObject()
        }
        object.defineThrowingAccessor(
            "length",
            getter: { [weak state] in .number(Double(state?.channels.count ?? 0)) },
            setter: { [weak self, weak state] value in
                guard let self, let state else { return }
                let raw = try context.number(value)
                guard raw.isFinite, raw >= 0, raw == raw.rounded(.towardZero), raw <= Double(Int.max) else {
                    throw JSError.range("Invalid channels array length")
                }
                let target = Int(raw)
                if target < state.channels.count {
                    state.channels.removeSubrange(target..<state.channels.count)
                } else if target > state.channels.count {
                    throw JSError.type("Cannot extend CSSColor channels with empty slots")
                }
            }
        )
        object.defineLiveProperties(
            writable: true,
            indexed: true,
            setIndex: { [weak self, weak state] index, value in
                guard let self, let state else { return }
                guard index <= state.channels.count else {
                    throw JSError.range("The index is past the end of CSSColor channels")
                }
                let channel = try colorChannel(value, kind: .percentOrNumber(percentReference: 1))
                if index == state.channels.count {
                    state.channels.append(channel)
                } else {
                    state.channels[index] = channel
                }
            },
            keys: { [weak state] in state?.channels.indices.map(String.init) ?? [] },
            value: { [weak state] key in
                guard let state, let index = Int(key), String(index) == key,
                    state.channels.indices.contains(index)
                else { return nil }
                return .object(state.channels[index])
            }
        )
        state.channelsObject = object
        return object
    }

    private func optionalColorAlpha(_ value: JSValue?) throws -> JSObject {
        guard let value else { return make(.number(1)) }
        if case .undefined = value { return make(.number(1)) }
        return try colorChannel(value, kind: .percentOrNumber(percentReference: 1))
    }

    private func extractKeywordish(_ value: JSValue) throws -> String {
        if case .object(let object) = value, let keyword = object.hostState as? KeywordStyleValue {
            return keyword.value
        }
        return try context.string(value)
    }

    private func validatedColorFunctionSpace(_ value: JSValue) throws -> JSObject {
        let name = try extractKeywordish(value)
        if let predefined = PredefinedColorFunctionSpace(colorSpaceName: name) {
            return make(.keyword, KeywordStyleValue(predefined.canonicalName))
        }
        if name.hasPrefix("--"), CSSTypedValue.isProperty(name) {
            return make(.keyword, KeywordStyleValue(name))
        }
        throw JSError.type("Invalid CSSColor color space '\(name)'")
    }

    private func validatedColorChannels(_ value: JSValue) throws -> [JSObject] {
        var channels: [JSObject] = []
        let iterable = try context.forEachIterable(value) { item in
            channels.append(try colorChannel(item, kind: .percentOrNumber(percentReference: 1)))
        }
        guard iterable else {
            throw JSError.type("Expected a sequence of color channel values")
        }
        return channels
    }

    private func colorChannel(_ value: JSValue, kind: TypedColorSpace.ChannelKind) throws -> JSObject {
        if case .string(let text) = value, text.text.asciiLowercased == "none" {
            return make(.keyword, KeywordStyleValue("none"))
        }
        if case .object(let object) = value, let keyword = object.hostState as? KeywordStyleValue {
            guard keyword.value.asciiLowercased == "none" else {
                throw JSError.type("Only the 'none' keyword is valid for a color channel")
            }
            return object
        }
        switch kind {
        case .angle:
            if case .object(let object) = value, let numeric = object.numericState {
                guard let type = numeric.type, type.matches(.angle) || type.matches(nil) else {
                    throw JSError.type("Expected an angle or number for color hue channel")
                }
                return object
            }
            return make(.unit(try double(value), "deg"))
        case .percentOrNumber:
            if case .object(let object) = value, let numeric = object.numericState {
                guard let type = numeric.type, type.matches(nil) || type.matches(.percent) else {
                    throw JSError.type("Expected a number or percentage for color channel")
                }
                return object
            }
            return make(.number(try double(value)))
        }
    }

    private func resolveChannelValue(
        _ object: JSObject,
        kind: TypedColorSpace.ChannelKind
    ) throws -> Double {
        if object.hostState is KeywordStyleValue { return 0 }
        guard let numeric = object.numericState else {
            throw JSError.type("Invalid color channel value")
        }
        let number = try numeric.number(context)
        switch kind {
        case .angle:
            if let deg = try number.converted(to: "deg", checkpoint: context.hostIterationStep) {
                return deg
            }
            if let plain = try number.converted(to: "number", checkpoint: context.hostIterationStep) {
                return plain
            }
            throw JSError.type("Cannot convert hue channel to degrees")
        case .percentOrNumber(let reference):
            if let percent = try number.converted(to: "percent", checkpoint: context.hostIterationStep) {
                return percent * reference / 100
            }
            if let plain = try number.converted(to: "number", checkpoint: context.hostIterationStep) {
                return plain
            }
            throw JSError.type("Cannot convert color channel to numeric value")
        }
    }

    private func convert(_ source: ColorStyleValue, to targetName: String) throws -> JSObject {
        let alphaValue = min(
            1,
            max(0, try resolveChannelValue(source.alpha, kind: .percentOrNumber(percentReference: 1)))
        )

        // Same-space clone for custom dashed-ident CSSColor spaces.
        if let customSource = source as? ColorFunctionStyleValue,
            PredefinedColorFunctionSpace(colorSpaceName: customSource.colorSpaceName) == nil
        {
            if targetName == customSource.colorSpaceName {
                let clonedChannels = try customSource.channels.map { ch -> JSObject in
                    if let kw = ch.hostState as? KeywordStyleValue {
                        return make(.keyword, KeywordStyleValue(kw.value))
                    }
                    let val = try resolveChannelValue(ch, kind: .percentOrNumber(percentReference: 1))
                    return make(.number(val))
                }
                return makeColorFunction(
                    spaceName: customSource.colorSpaceName,
                    channels: clonedChannels,
                    alpha: make(.number(alphaValue))
                )
            }
            throw JSError.type("Cannot convert custom CSS color space '\(customSource.colorSpaceName)'")
        }

        guard let target = ColorConversionTarget(colorSpaceName: targetName) else {
            throw JSError.type("Unknown CSS color space '\(targetName)'")
        }

        let xyz: SIMD3<Double>
        if let fixed = source as? FixedColorStyleValue {
            let kinds = fixed.space.channelKinds
            let v0 = try resolveChannelValue(fixed.c0, kind: kinds.0)
            let v1 = try resolveChannelValue(fixed.c1, kind: kinds.1)
            let v2 = try resolveChannelValue(fixed.c2, kind: kinds.2)
            if case .subclass(let targetSpace) = target, targetSpace == fixed.space {
                return makeColor(space: targetSpace, c0: v0, c1: v1, c2: v2, alpha: alphaValue)
            }
            xyz = TypedColorMath.toXYZD65(space: fixed.space, c0: v0, c1: v1, c2: v2)
        } else if let fn = source as? ColorFunctionStyleValue {
            guard let sourceSpace = PredefinedColorFunctionSpace(colorSpaceName: fn.colorSpaceName) else {
                throw JSError.type("Cannot convert custom CSS color space '\(fn.colorSpaceName)'")
            }
            let channelKind = TypedColorSpace.ChannelKind.percentOrNumber(percentReference: 1)
            let v0 = fn.channels.count > 0 ? try resolveChannelValue(fn.channels[0], kind: channelKind) : 0
            let v1 = fn.channels.count > 1 ? try resolveChannelValue(fn.channels[1], kind: channelKind) : 0
            let v2 = fn.channels.count > 2 ? try resolveChannelValue(fn.channels[2], kind: channelKind) : 0
            if case .predefined(let targetPredefined) = target,
                sourceSpace.canonicalName == targetPredefined.canonicalName
            {
                return makeColorFunction(
                    spaceName: targetPredefined.canonicalName,
                    c0: v0,
                    c1: v1,
                    c2: v2,
                    alpha: alphaValue
                )
            }
            xyz = TypedColorMath.toXYZD65(predefined: sourceSpace, c0: v0, c1: v1, c2: v2)
        } else {
            throw JSError.type("Unsupported CSSColorValue state")
        }

        switch target {
        case .subclass(let targetSpace):
            let out = TypedColorMath.fromXYZD65(xyz, to: targetSpace)
            return makeColor(space: targetSpace, c0: out.0, c1: out.1, c2: out.2, alpha: alphaValue)
        case .predefined(let targetPredefined):
            let out = TypedColorMath.fromXYZD65(xyz, to: targetPredefined)
            return makeColorFunction(
                spaceName: targetPredefined.canonicalName,
                c0: out.0,
                c1: out.1,
                c2: out.2,
                alpha: alphaValue
            )
        }
    }

    private func makeColor(
        space: TypedColorSpace,
        c0: Double,
        c1: Double,
        c2: Double,
        alpha: Double
    ) -> JSObject {
        let o0: JSObject
        let o1: JSObject
        let o2: JSObject
        switch space {
        case .rgb:
            o0 = make(.number(c0))
            o1 = make(.number(c1))
            o2 = make(.number(c2))
        case .hsl, .hwb:
            o0 = make(.unit(c0, "deg"))
            o1 = make(.unit(c1, "percent"))
            o2 = make(.unit(c2, "percent"))
        case .lab, .oklab:
            o0 = make(.number(c0))
            o1 = make(.number(c1))
            o2 = make(.number(c2))
        case .lch, .oklch:
            o0 = make(.number(c0))
            o1 = make(.number(c1))
            o2 = make(.unit(c2, "deg"))
        }
        let alphaObj = make(.number(alpha))
        return make(
            space.interfaceKind,
            FixedColorStyleValue(space: space, c0: o0, c1: o1, c2: o2, alpha: alphaObj)
        )
    }

    private func makeColorFunction(
        spaceName: String,
        c0: Double,
        c1: Double,
        c2: Double,
        alpha: Double
    ) -> JSObject {
        makeColorFunction(
            spaceName: spaceName,
            channels: [make(.number(c0)), make(.number(c1)), make(.number(c2))],
            alpha: make(.number(alpha))
        )
    }

    private func makeColorFunction(
        spaceName: String,
        channels: [JSObject],
        alpha: JSObject
    ) -> JSObject {
        make(
            .colorFunction,
            ColorFunctionStyleValue(
                colorSpace: make(.keyword, KeywordStyleValue(spaceName)),
                channels: channels,
                alpha: alpha
            )
        )
    }

    // MARK: Parsing & Reification

    func parseColorValue(_ text: String) -> JSObject? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.asciiLowercased
        if lower == "currentcolor" { return make(.keyword, KeywordStyleValue("currentcolor")) }
        if let parsed = parseColorFunction(trimmed) { return parsed }
        if let parsed = parseFunctionalColor(lower) { return parsed }
        guard let rgba = parseColor(trimmed) else { return nil }
        return makeColor(
            space: .rgb,
            c0: Double(rgba.x),
            c1: Double(rgba.y),
            c2: Double(rgba.z),
            alpha: Double(rgba.w)
        )
    }

    private func parseColorFunction(_ trimmed: String) -> JSObject? {
        guard let open = trimmed.firstIndex(of: "("), trimmed.last == ")" else { return nil }
        let name = String(trimmed[..<open]).asciiLowercased
        guard name == "color" else { return nil }
        let body = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerBody = body.asciiLowercased
        // Relative colors (`color(from ...)`) fall back to resolved CSSRGB via `parseColor`.
        if lowerBody.hasPrefix("from ") || lowerBody.hasPrefix("from\t") || lowerBody.hasPrefix("from\n") {
            return nil
        }
        // Reject comma-separated arguments inside color().
        guard splitTopLevel(body, separator: ",").count == 1 else { return nil }
        let slashParts = splitTopLevel(body, separator: "/")
        guard slashParts.count == 1 || slashParts.count == 2 else { return nil }
        if slashParts.count == 2, slashParts[1].isEmpty { return nil }

        let mainTokens = splitTopLevelWhitespace(slashParts[0])
        guard let rawSpace = mainTokens.first else { return nil }
        let channelTokens = Array(mainTokens.dropFirst())

        let canonicalSpace: String
        if let predefined = PredefinedColorFunctionSpace(colorSpaceName: rawSpace) {
            guard channelTokens.count == 3 else { return nil }
            canonicalSpace = predefined.canonicalName
        } else if rawSpace.hasPrefix("--"), CSSTypedValue.isProperty(rawSpace) {
            guard !channelTokens.isEmpty else { return nil }
            canonicalSpace = rawSpace
        } else {
            return nil
        }

        var parsedChannels: [JSObject] = []
        parsedChannels.reserveCapacity(channelTokens.count)
        for token in channelTokens {
            guard
                let parsed = parseColorToken(
                    token.asciiLowercased,
                    kind: .percentOrNumber(percentReference: 1),
                    isRGB: false
                )
            else { return nil }
            parsedChannels.append(parsed)
        }

        let alpha: JSObject
        if slashParts.count == 2 {
            let alphaTokens = splitTopLevelWhitespace(slashParts[1])
            guard alphaTokens.count == 1,
                let parsedAlpha = parseColorToken(
                    alphaTokens[0].asciiLowercased,
                    kind: .percentOrNumber(percentReference: 1),
                    isRGB: false
                )
            else { return nil }
            alpha = parsedAlpha
        } else {
            alpha = make(.number(1))
        }

        return makeColorFunction(spaceName: canonicalSpace, channels: parsedChannels, alpha: alpha)
    }

    private func parseFunctionalColor(_ lower: String) -> JSObject? {
        guard let open = lower.firstIndex(of: "("), lower.last == ")" else { return nil }
        let name = String(lower[..<open])
        let body = String(lower[lower.index(after: open)..<lower.index(before: lower.endIndex)])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Relative colors (`from ...`) fall back to resolved CSSRGB via `parseColor`.
        if body.hasPrefix("from ") || body.hasPrefix("from\t") || body.hasPrefix("from\n") {
            return nil
        }
        let space: TypedColorSpace
        switch name {
        case "rgb", "rgba": space = .rgb
        case "hsl", "hsla": space = .hsl
        case "hwb": space = .hwb
        case "lab": space = .lab
        case "lch": space = .lch
        case "oklab": space = .oklab
        case "oklch": space = .oklch
        default: return nil
        }
        // Validate against the CSS color parser first so invalid CSS syntax never passes.
        guard parseColor(lower) != nil else { return nil }
        guard let tokens = splitColorComponents(body) else { return nil }
        let kinds = space.channelKinds
        guard let c0 = parseColorToken(tokens.c0, kind: kinds.0, isRGB: space == .rgb),
            let c1 = parseColorToken(tokens.c1, kind: kinds.1, isRGB: space == .rgb),
            let c2 = parseColorToken(tokens.c2, kind: kinds.2, isRGB: space == .rgb)
        else { return nil }
        let alpha: JSObject
        if let rawAlpha = tokens.alpha {
            guard
                let parsedAlpha = parseColorToken(
                    rawAlpha,
                    kind: .percentOrNumber(percentReference: 1),
                    isRGB: false
                )
            else { return nil }
            alpha = parsedAlpha
        } else {
            alpha = make(.number(1))
        }
        return make(
            space.interfaceKind,
            FixedColorStyleValue(space: space, c0: c0, c1: c1, c2: c2, alpha: alpha)
        )
    }

    private func splitColorComponents(_ body: String) -> (c0: String, c1: String, c2: String, alpha: String?)?
    {
        let commaParts = splitTopLevel(body, separator: ",")
        if commaParts.count > 1 {
            guard commaParts.count == 3 || commaParts.count == 4 else { return nil }
            return (
                commaParts[0],
                commaParts[1],
                commaParts[2],
                commaParts.count == 4 ? commaParts[3] : nil
            )
        }
        let slashParts = splitTopLevel(body, separator: "/")
        guard slashParts.count == 1 || slashParts.count == 2 else { return nil }
        let mainTokens = splitTopLevelWhitespace(slashParts[0])
        guard mainTokens.count == 3 else { return nil }
        let alphaToken = slashParts.count == 2 ? slashParts[1] : nil
        if let alphaToken, alphaToken.isEmpty { return nil }
        return (mainTokens[0], mainTokens[1], mainTokens[2], alphaToken)
    }

    private func parseColorToken(
        _ token: String,
        kind: TypedColorSpace.ChannelKind,
        isRGB: Bool
    ) -> JSObject? {
        if token == "none" { return make(.keyword, KeywordStyleValue("none")) }
        guard let number = CSSTypedNumber(parsing: token) else { return nil }
        if isRGB, case .unit(let value, let unit) = number.root, unit == "number" {
            return make(.number(value / 255))
        }
        switch kind {
        case .angle:
            if case .unit(let value, let unit) = number.root, unit == "number" {
                return make(.unit(value, "deg"))
            }
            guard let type = number.type, type.matches(.angle) || type.matches(nil) else { return nil }
            return make(number)
        case .percentOrNumber:
            guard let type = number.type, type.matches(nil) || type.matches(.percent) else { return nil }
            return make(number)
        }
    }

    func parsePositionValue(_ text: String) -> JSObject? {
        let tokens = splitTopLevelWhitespace(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard (1...4).contains(tokens.count) else { return nil }

        enum Axis { case horizontal, vertical }
        func keywordInfo(_ token: String) -> (axis: Axis?, percent: Double)? {
            switch token.asciiLowercased {
            case "left": return (.horizontal, 0)
            case "right": return (.horizontal, 100)
            case "top": return (.vertical, 0)
            case "bottom": return (.vertical, 100)
            case "center": return (nil, 50)
            default: return nil
            }
        }
        func numericLengthPercent(_ token: String) -> CSSTypedNumber? {
            guard let number = CSSTypedNumber(parsing: token) else { return nil }
            if number == .number(0) { return .unit(0, "px") }
            guard let type = number.type, type.matches(.length, percentages: true) else { return nil }
            return number
        }
        func edgeOffset(edge: String, offset: CSSTypedNumber) -> CSSTypedNumber {
            switch edge.asciiLowercased {
            case "right", "bottom":
                return .math(.sum, [.unit(100, "percent"), .math(.negate, [offset])])
            default:
                return offset
            }
        }

        let xNumber: CSSTypedNumber
        let yNumber: CSSTypedNumber
        switch tokens.count {
        case 1:
            if let kw = keywordInfo(tokens[0]) {
                if kw.axis == .vertical {
                    xNumber = .unit(50, "percent")
                    yNumber = .unit(kw.percent, "percent")
                } else {
                    xNumber = .unit(kw.percent, "percent")
                    yNumber = .unit(50, "percent")
                }
            } else if let n = numericLengthPercent(tokens[0]) {
                xNumber = n
                yNumber = .unit(50, "percent")
            } else {
                return nil
            }
        case 2:
            let k0 = keywordInfo(tokens[0])
            let k1 = keywordInfo(tokens[1])
            if let k0, let k1 {
                if k0.axis == .vertical && k1.axis == .horizontal {
                    xNumber = .unit(k1.percent, "percent")
                    yNumber = .unit(k0.percent, "percent")
                } else if k0.axis == .vertical && k1.axis == nil {
                    xNumber = .unit(50, "percent")
                    yNumber = .unit(k0.percent, "percent")
                } else if k0.axis == nil && k1.axis == .horizontal {
                    xNumber = .unit(k1.percent, "percent")
                    yNumber = .unit(50, "percent")
                } else if k0.axis != k1.axis || (k0.axis == nil && k1.axis == nil) {
                    xNumber = .unit(k0.percent, "percent")
                    yNumber = .unit(k1.percent, "percent")
                } else {
                    return nil
                }
            } else {
                let first: CSSTypedNumber? =
                    k0.map { .unit($0.percent, "percent") } ?? numericLengthPercent(tokens[0])
                let second: CSSTypedNumber? =
                    k1.map { .unit($0.percent, "percent") } ?? numericLengthPercent(tokens[1])
                guard k0?.axis != .vertical, k1?.axis != .horizontal, let first, let second else {
                    return nil
                }
                xNumber = first
                yNumber = second
            }
        case 3:
            guard let k0 = keywordInfo(tokens[0]) else { return nil }
            if let offset = numericLengthPercent(tokens[1]), let axis0 = k0.axis,
                let k2 = keywordInfo(tokens[2])
            {
                if axis0 == .horizontal, k2.axis != .horizontal {
                    xNumber = edgeOffset(edge: tokens[0], offset: offset)
                    yNumber = .unit(k2.percent, "percent")
                } else if axis0 == .vertical, k2.axis != .vertical {
                    xNumber = .unit(k2.percent, "percent")
                    yNumber = edgeOffset(edge: tokens[0], offset: offset)
                } else {
                    return nil
                }
            } else if let k1 = keywordInfo(tokens[1]), let axis1 = k1.axis,
                let offset = numericLengthPercent(tokens[2])
            {
                if k0.axis != .vertical && axis1 == .vertical {
                    xNumber = .unit(k0.percent, "percent")
                    yNumber = edgeOffset(edge: tokens[1], offset: offset)
                } else if k0.axis != .horizontal && axis1 == .horizontal {
                    xNumber = edgeOffset(edge: tokens[1], offset: offset)
                    yNumber = .unit(k0.percent, "percent")
                } else {
                    return nil
                }
            } else {
                return nil
            }
        case 4:
            guard let k0 = keywordInfo(tokens[0]), let axis0 = k0.axis,
                let o0 = numericLengthPercent(tokens[1]),
                let k2 = keywordInfo(tokens[2]), let axis2 = k2.axis,
                let o2 = numericLengthPercent(tokens[3]),
                axis0 != axis2
            else { return nil }
            if axis0 == .horizontal {
                xNumber = edgeOffset(edge: tokens[0], offset: o0)
                yNumber = edgeOffset(edge: tokens[2], offset: o2)
            } else {
                xNumber = edgeOffset(edge: tokens[2], offset: o2)
                yNumber = edgeOffset(edge: tokens[0], offset: o0)
            }
        default:
            return nil
        }

        return make(.position, PositionStyleValue(x: make(xNumber), y: make(yNumber)))
    }

    private func splitTopLevel(_ text: String, separator: Character) -> [String] {
        var result: [String] = []
        var depth = 0
        var start = text.startIndex
        for index in text.indices {
            let ch = text[index]
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth = max(0, depth - 1)
            } else if ch == separator && depth == 0 {
                result.append(String(text[start..<index]).trimmingCharacters(in: .whitespacesAndNewlines))
                start = text.index(after: index)
            }
        }
        result.append(String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines))
        return result
    }

    private func splitTopLevelWhitespace(_ text: String) -> [String] {
        var tokens: [String] = []
        var depth = 0
        var start: String.Index?
        for index in text.indices {
            let ch = text[index]
            if depth == 0 && ch.isWhitespace {
                if let first = start {
                    tokens.append(String(text[first..<index]))
                    start = nil
                }
                continue
            }
            if ch == "(" { depth += 1 } else if ch == ")" { depth = max(0, depth - 1) }
            start = start ?? index
        }
        if let first = start { tokens.append(String(text[first...])) }
        return tokens
    }
}
