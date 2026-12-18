import Foundation

/// A CSS transform list that can be evaluated without an element or a reference box.
package struct AbsoluteTransformList {
    package enum Operation {
        case matrix([Double])
        case translate(SIMD3<Double>)
        case scale(SIMD3<Double>)
        case rotate(SIMD3<Double>, degrees: Double)
        case skew(Double, Double)
        case perspective(Double?)
    }

    package private(set) var operations: [Operation] = []
    package private(set) var is2D = true

    package init?(_ source: String) {
        let input = CSSComponentScanner.strippingComments(source).trimmingCSSWhitespace()
        if input.lowercased() == "none" { return }
        let valid = CSSPropertyValue.visitTransforms(input) { name, body in
            let args = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
            guard let operation = Self.operation(name, args) else { return false }
            switch name {
            case "matrix3d", "perspective", "rotate3d", "rotatex", "rotatey", "rotatez", "scale3d",
                "scalez", "translate3d", "translatez":
                is2D = false
            default: break
            }
            operations.append(operation)
            return true
        }
        if !valid { return nil }
    }

    private static func operation(_ name: String, _ args: [String]) -> Operation? {
        func number(_ text: String) -> Double? {
            guard case .number(let value) = CSSLength.absoluteValue(text) else { return nil }
            return value
        }
        func length(_ text: String) -> Double? {
            switch CSSLength.absoluteValue(text) {
            case .length(let value): return value
            case .number(0): return 0
            default: return nil
            }
        }
        func scale(_ text: String) -> Double? {
            if text.hasSuffix("%") { return cssNumber(String(text.dropLast())).map { $0 / 100 } }
            return number(text)
        }
        func vector(_ x: Double, _ y: Double, _ z: Double) -> SIMD3<Double> {
            switch name.last {
            case "y": return SIMD3(y, x, z)
            case "z": return SIMD3(z, y, x)
            default: return SIMD3(x, y, z)
            }
        }
        switch (name, args.count) {
        case ("matrix", 6), ("matrix3d", 16):
            let values = args.compactMap(number)
            return values.count == args.count ? .matrix(values) : nil
        case ("translate", 1...2), ("translate3d", 3), ("translatex", 1), ("translatey", 1),
            ("translatez", 1):
            guard let x = length(args[0]), let y = args.count > 1 ? length(args[1]) : 0,
                let z = args.count > 2 ? length(args[2]) : 0
            else { return nil }
            return .translate(vector(x, y, z))
        case ("scale", 1...2), ("scale3d", 3), ("scalex", 1), ("scaley", 1), ("scalez", 1):
            guard let x = scale(args[0]), let y = args.count > 1 ? scale(args[1]) : (name == "scale" ? x : 1),
                let z = args.count > 2 ? scale(args[2]) : 1
            else { return nil }
            return .scale(vector(x, y, z))
        case ("rotate", 1), ("rotatex", 1), ("rotatey", 1), ("rotatez", 1):
            guard let angle = cssAngle(args[0]) else { return nil }
            return .rotate(name == "rotate" ? SIMD3(0, 0, 1) : vector(1, 0, 0), degrees: angle)
        case ("rotate3d", 4):
            guard let x = number(args[0]), let y = number(args[1]), let z = number(args[2]),
                let angle = cssAngle(args[3])
            else { return nil }
            return .rotate(SIMD3(x, y, z), degrees: angle)
        case ("skew", 1...2), ("skewx", 1), ("skewy", 1):
            guard let x = cssAngle(args[0]), let y = args.count > 1 ? cssAngle(args[1]) : 0 else {
                return nil
            }
            return name == "skewy" ? .skew(0, x) : .skew(x, y)
        case ("perspective", 1):
            if args[0].lowercased() == "none" { return .perspective(nil) }
            guard let depth = length(args[0]), depth >= 0 else { return nil }
            return .perspective(max(1, depth))
        default: return nil
        }
    }
}
