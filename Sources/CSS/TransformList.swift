import Foundation
import simd

/// A CSS transform list. Lengths resolve through a caller-supplied function, so
/// the same list serves elements with a reference box and absolute contexts.
package struct AbsoluteTransformList {
    package enum Operation {
        case matrix([Double])
        case translate(SIMD3<Double>)
        case scale(SIMD3<Double>)
        case rotate(SIMD3<Double>, degrees: Double)
        case skew(Double, Double)
        case perspective(Double?)
    }

    /// The axis a length argument belongs to. Percentages resolve against the
    /// reference box's width or height; a depth has no percentage basis.
    package enum Axis { case x, y, z }

    package private(set) var operations: [Operation] = []
    package private(set) var is2D = true

    /// Accept only absolute lengths, as DOMMatrix and other box-free contexts require.
    package init?(_ source: String) {
        self.init(source) { text, _ in
            switch CSSLength.absoluteValue(text) {
            case .length(let value): value
            case .number(0): 0
            default: nil
            }
        }
    }

    package init?(_ source: String, length: (String, Axis) -> Double?) {
        let input = CSSMathReduction.reducingArguments(CSSComponentScanner.strippingComments(source))
            .trimmingCSSWhitespace()
        if input.lowercased() == "none" { return }
        let valid = CSSPropertyValue.visitTransforms(input) { name, body in
            let args = CSSComponentScanner.splitTopLevel(body, separator: ",", keepEmptyLast: true)
                .map { $0.trimmingCSSWhitespace() }
            guard let operation = Self.operation(name, args, length: length) else { return false }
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

    /// CSS Transforms 2 §6: post-multiply each function in list order.
    package var matrix: simd_double4x4 {
        operations.reduce(matrix_identity_double4x4) { $0 * $1.matrix }
    }

    private static func operation(
        _ name: String,
        _ args: [String],
        length: (String, Axis) -> Double?
    ) -> Operation? {
        func number(_ text: String) -> Double? {
            guard case .number(let value) = CSSLength.absoluteValue(text) else { return nil }
            return value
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
        case ("translate", 1...2), ("translate3d", 3):
            guard let x = length(args[0], .x), let y = args.count > 1 ? length(args[1], .y) : 0,
                let z = args.count > 2 ? length(args[2], .z) : 0
            else { return nil }
            return .translate(SIMD3(x, y, z))
        case ("translatex", 1), ("translatey", 1), ("translatez", 1):
            let axis: Axis = name == "translatex" ? .x : name == "translatey" ? .y : .z
            guard let value = length(args[0], axis) else { return nil }
            return .translate(vector(value, 0, 0))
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
            guard let depth = length(args[0], .z), depth >= 0 else { return nil }
            return .perspective(max(1, depth))
        default: return nil
        }
    }
}

extension AbsoluteTransformList.Operation {
    /// Column-major, applied to column vectors. Subscripts are column, row.
    package var matrix: simd_double4x4 {
        var result = matrix_identity_double4x4
        switch self {
        case .matrix(let values):
            if values.count == 6 {
                result[0] = SIMD4(values[0], values[1], 0, 0)
                result[1] = SIMD4(values[2], values[3], 0, 0)
                result[3] = SIMD4(values[4], values[5], 0, 1)
            } else {
                for column in 0..<4 {
                    result[column] = SIMD4(values[column * 4..<column * 4 + 4])
                }
            }
        case .translate(let offset):
            result[3] = SIMD4(offset, 1)
        case .scale(let factors):
            result = simd_double4x4(diagonal: SIMD4(factors, 1))
        case .rotate(let axis, let degrees):
            guard axis != .zero, degrees != 0 else { break }
            let radians = degrees * (.pi / 180)
            if axis.x == 0 && axis.y == 0 {
                // A quaternion conversion can perturb m33 even for a purely 2D rotation.
                let angle = axis.z < 0 ? -radians : radians
                result[0] = SIMD4(cos(angle), sin(angle), 0, 0)
                result[1] = SIMD4(-sin(angle), cos(angle), 0, 0)
            } else {
                result = simd_double4x4(simd_quatd(angle: radians, axis: simd_normalize(axis)))
            }
        case .skew(let x, let y):
            result[1][0] = tan(x * (.pi / 180))
            result[0][1] = tan(y * (.pi / 180))
        case .perspective(let depth):
            if let depth { result[2][3] = -1 / depth }
        }
        return result
    }
}
