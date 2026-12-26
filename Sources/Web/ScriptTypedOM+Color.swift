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

/// Supported color spaces for `CSSColorValue` subclasses and `.to(colorSpace)`.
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
        case "rgb", "srgb": self = .rgb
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

/// CSS Color 5 / Typed OM backing state for `CSSColorValue` and all 7 subclasses.
final class ColorStyleValue: StyleValueState {
    let space: TypedColorSpace
    var c0: JSObject
    var c1: JSObject
    var c2: JSObject
    var alpha: JSObject

    init(space: TypedColorSpace, c0: JSObject, c1: JSObject, c2: JSObject, alpha: JSObject) {
        self.space = space
        self.c0 = c0
        self.c1 = c1
        self.c2 = c2
        self.alpha = alpha
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(.object(c0))
        graph.visit(.object(c1))
        graph.visit(.object(c2))
        graph.visit(.object(alpha))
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

    private func serializeAlpha(_ object: JSObject, context: JSContext) throws -> String? {
        if let keyword = object.hostState as? KeywordStyleValue { return keyword.value }
        if let unit = object.hostState as? UnitStyleValue {
            let value = unit.unit == "percent" ? unit.value / 100 : unit.value
            if abs(value - 1) < 1e-12 { return nil }
            return try object.typedValue()?.text(context) ?? "1"
        }
        return try object.typedValue()?.text(context)
    }

    private static func formatNumber(_ value: Double) -> String {
        let cleaned = abs(value) < 1e-12 ? 0 : value
        return CSSTypedNumber.unit(cleaned, "number").cssText
    }
}

/// Exact CSS Color 4 color space math using unclamped linear sRGB as the 3D connection space.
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
            0.4123907992659595 * c.x + 0.3575843393838780 * c.y + 0.1804807884018343 * c.z,
            0.21263900587151036 * c.x + 0.7151686787677560 * c.y + 0.07219231536073371 * c.z,
            0.01933081871559185 * c.x + 0.11919477979462599 * c.y + 0.9505321522496607 * c.z
        )
    }

    static func xyzD65ToLinearSRGB(_ c: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(
            3.2409699419045213 * c.x - 1.5373831775700935 * c.y - 0.4986107602930033 * c.z,
            -0.9692436362808798 * c.x + 1.8759675015077206 * c.y + 0.04155505740717561 * c.z,
            0.05563007969699361 * c.x - 0.20397695888897657 * c.y + 1.0569715142428786 * c.z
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

    static func labToLinearSRGB(_ lab: SIMD3<Double>) -> SIMD3<Double> {
        let f1 = (lab.x + 16.0) / 116.0
        let f0 = lab.y / 500.0 + f1
        let f2 = f1 - lab.z / 200.0
        let x = f0 * f0 * f0 > epsilon ? f0 * f0 * f0 : (116.0 * f0 - 16.0) / kappa
        let y = lab.x > kappa * epsilon ? f1 * f1 * f1 : lab.x / kappa
        let z = f2 * f2 * f2 > epsilon ? f2 * f2 * f2 : (116.0 * f2 - 16.0) / kappa
        return xyzD65ToLinearSRGB(xyzD50ToD65(SIMD3(x, y, z) * d50White))
    }

    static func linearSRGBToLab(_ linear: SIMD3<Double>) -> SIMD3<Double> {
        let xyz = xyzD65ToD50(linearSRGBToXYZD65(linear)) / d50White
        func f(_ t: Double) -> Double {
            t > epsilon ? cbrt(t) : (kappa * t + 16.0) / 116.0
        }
        let fx = f(xyz.x)
        let fy = f(xyz.y)
        let fz = f(xyz.z)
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

    static func toLinearSRGB(space: TypedColorSpace, c0: Double, c1: Double, c2: Double) -> SIMD3<Double> {
        switch space {
        case .rgb:
            return srgbToLinear(SIMD3(c0, c1, c2))
        case .hsl:
            return srgbToLinear(hslToSRGB(h: c0, sPercent: c1, lPercent: c2))
        case .hwb:
            return srgbToLinear(hwbToSRGB(h: c0, wPercent: c1, bPercent: c2))
        case .lab:
            return labToLinearSRGB(SIMD3(c0, c1, c2))
        case .lch:
            let rad = c2 * .pi / 180
            return labToLinearSRGB(SIMD3(c0, c1 * cos(rad), c1 * sin(rad)))
        case .oklab:
            return oklabToLinearSRGB(SIMD3(c0, c1, c2))
        case .oklch:
            let rad = c2 * .pi / 180
            return oklabToLinearSRGB(SIMD3(c0, c1 * cos(rad), c1 * sin(rad)))
        }
    }

    static func fromLinearSRGB(_ linear: SIMD3<Double>, to space: TypedColorSpace) -> (Double, Double, Double)
    {
        func clean(_ v: Double) -> Double { abs(v) < 1e-12 ? 0 : v }
        switch space {
        case .rgb:
            let srgb = linearToSRGB(linear)
            return (clean(srgb.x), clean(srgb.y), clean(srgb.z))
        case .hsl:
            let hsl = srgbToHSL(linearToSRGB(linear))
            return (clean(hsl.h), clean(hsl.sPercent), clean(hsl.lPercent))
        case .hwb:
            let hwb = srgbToHWB(linearToSRGB(linear))
            return (clean(hwb.h), clean(hwb.wPercent), clean(hwb.bPercent))
        case .lab:
            let lab = linearSRGBToLab(linear)
            return (clean(lab.x), clean(lab.y), clean(lab.z))
        case .lch:
            let lab = linearSRGBToLab(linear)
            let chroma = hypot(lab.y, lab.z)
            let hue = chroma < 1e-4 ? 0 : normalizeHue(atan2(lab.z, lab.y) * 180 / .pi)
            return (clean(lab.x), clean(chroma), clean(hue))
        case .oklab:
            let oklab = linearSRGBToOKLab(linear)
            return (clean(oklab.x), clean(oklab.y), clean(oklab.z))
        case .oklch:
            let oklab = linearSRGBToOKLab(linear)
            let chroma = hypot(oklab.y, oklab.z)
            let hue = chroma < 1e-6 ? 0 : normalizeHue(atan2(oklab.z, oklab.y) * 180 / .pi)
            return (clean(oklab.x), clean(chroma), clean(hue))
        }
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
                let spaceName = try context.string(arg)
                guard let target = TypedColorSpace(colorSpaceName: spaceName) else {
                    throw JSError.type("Unknown CSS color space '\(spaceName)'")
                }
                return .object(try convert(state, to: target))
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
    }

    private func installColorSubclass(_ space: TypedColorSpace) {
        let names = space.channelNames
        let kinds = space.channelKinds
        let interface = install(space.interfaceKind, inheriting: .color, length: 3) { interfaces, arguments in
            let c0 = try interfaces.colorChannel(arguments[0], kind: kinds.0)
            let c1 = try interfaces.colorChannel(arguments[1], kind: kinds.1)
            let c2 = try interfaces.colorChannel(arguments[2], kind: kinds.2)
            let alpha: JSObject
            if arguments.count > 3, case .undefined = arguments[3] {
                alpha = interfaces.make(.number(1))
            } else if arguments.count > 3 {
                alpha = try interfaces.colorChannel(arguments[3], kind: .percentOrNumber(percentReference: 1))
            } else {
                alpha = interfaces.make(.number(1))
            }
            return ColorStyleValue(space: space, c0: c0, c1: c1, c2: c2, alpha: alpha)
        }

        func requireSpace(_ receiver: JSValue) throws -> ColorStyleValue {
            let state: ColorStyleValue = try Self.state(receiver, space.interfaceKind)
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

    private func convert(_ source: ColorStyleValue, to target: TypedColorSpace) throws -> JSObject {
        let kinds = source.space.channelKinds
        let v0 = try resolveChannelValue(source.c0, kind: kinds.0)
        let v1 = try resolveChannelValue(source.c1, kind: kinds.1)
        let v2 = try resolveChannelValue(source.c2, kind: kinds.2)
        let alphaValue = min(
            1,
            max(0, try resolveChannelValue(source.alpha, kind: .percentOrNumber(percentReference: 1)))
        )

        let out: (Double, Double, Double)
        if source.space == target {
            out = (v0, v1, v2)
        } else {
            let linear = TypedColorMath.toLinearSRGB(space: source.space, c0: v0, c1: v1, c2: v2)
            out = TypedColorMath.fromLinearSRGB(linear, to: target)
        }
        return makeColor(space: target, c0: out.0, c1: out.1, c2: out.2, alpha: alphaValue)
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
            ColorStyleValue(space: space, c0: o0, c1: o1, c2: o2, alpha: alphaObj)
        )
    }

    // MARK: Parsing & Reification

    func parseColorValue(_ text: String) -> JSObject? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.asciiLowercased
        if lower == "currentcolor" { return make(.keyword, KeywordStyleValue("currentcolor")) }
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
            ColorStyleValue(space: space, c0: c0, c1: c1, c2: c2, alpha: alpha)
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
