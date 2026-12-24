import CSS
import Foundation
import JavaScript
import simd

/// Geometry Interfaces §6.1. Dictionary conversion precedes validating the
/// affine aliases and the optional is2D flag. Matrix subscripts are column, row.
struct DOMMatrixValue: GeometryValue {
    var value = matrix_identity_double4x4
    var is2D = true
    static let affine = [("a", 0, 0), ("b", 0, 1), ("c", 1, 0), ("d", 1, 1), ("e", 3, 0), ("f", 3, 1)]
    static let elements = (0..<4).flatMap { column in
        (0..<4).map { row in (member(column, row), column, row) }
    }
    static func member(_ column: Int, _ row: Int) -> String { "m\(column + 1)\(row + 1)" }

    init() {}

    /// DOMMatrix2DInit reads just the inherited affine members. In particular
    /// getters for is2D or any 3D entry must not be invoked by a canvas API.
    static func affineTransform(_ input: JSValue, in context: JSContext) throws -> CGAffineTransform? {
        let matrix = try DOMMatrixValue(input, in: context, affineOnly: true).value
        guard affine.allSatisfy({ matrix[$0.1][$0.2].isFinite }) else { return nil }
        return CGAffineTransform(
            a: matrix[0][0],
            b: matrix[0][1],
            c: matrix[1][0],
            d: matrix[1][1],
            tx: matrix[3][0],
            ty: matrix[3][1]
        )
    }

    init(_ input: JSValue, in context: JSContext, affineOnly: Bool = false) throws {
        switch input {
        case .undefined, .null:
            value = matrix_identity_double4x4
            is2D = true
            return
        case .object: break
        default: throw JSError.type("Expected a matrix dictionary")
        }

        func number(_ name: String) throws -> Double? {
            let member = try context.property(name, of: input)
            if case .undefined = member { return nil }
            return try context.number(member)
        }

        // Web IDL reads inherited members first and sorts each dictionary by name.
        let affine = Self.affine
        let aliases = try affine.map { try number($0.0) }
        let entries = try affine.map { try number(Self.member($0.1, $0.2)) }
        let flag: JSValue = affineOnly ? .undefined : try context.property("is2D", of: input)
        var matrix = matrix_identity_double4x4
        var planar = true
        if !affineOnly {
            for column in 0..<4 {
                for row in 0..<4 where row >= 2 || column == 2 {
                    guard let value = try number(Self.member(column, row)) else { continue }
                    if value != matrix[column][row] { planar = false }
                    matrix[column][row] = value
                }
            }
        }
        for (index, (_, column, row)) in affine.enumerated() {
            if let long = entries[index], let short = aliases[index],
                long != short && !(long.isNaN && short.isNaN)
            {
                throw JSError.type("Conflicting matrix aliases")
            }
            if let value = entries[index] ?? aliases[index] { matrix[column][row] = value }
        }
        if case .undefined = flag {
            is2D = planar
        } else {
            guard !flag.isTruthy || planar else { throw JSError.type("Expected a 2D matrix") }
            is2D = flag.isTruthy
        }
        value = matrix
        if is2D { restoreImplicitDimensions() }
    }

    /// Only the six affine entries participate in a 2D dictionary or clone.
    var serializedGeometry: Self {
        var copy = self
        if is2D { copy.restoreImplicitDimensions() }
        return copy
    }

    private mutating func restoreImplicitDimensions() {
        for (_, column, row) in Self.elements where row >= 2 || column == 2 {
            value[column][row] = matrix_identity_double4x4[column][row]
        }
    }
    init(elements: [Double]) throws {
        guard elements.count == 6 || elements.count == 16 else {
            throw JSError.type("Expected a sequence of 6 or 16 elements")
        }
        is2D = elements.count == 6
        for ((_, column, row), number) in zip(is2D ? Self.affine : Self.elements, elements) {
            value[column][row] = number
        }
    }

    init(css: String) throws {
        if css.isEmpty { return }
        guard let list = AbsoluteTransformList(css) else {
            throw JSHostException("SyntaxError", "Expected an absolute CSS transform list")
        }
        value = list.matrix
        is2D = list.is2D
    }

    var isIdentity: Bool { value == matrix_identity_double4x4 }
    var elements: [Double] { Self.elements.map { value[$0.1][$0.2] } }

    func serialized(number: (Double) -> String = { JSValue.number($0).description }) throws -> String {
        let numbers = is2D ? Self.affine.map { value[$0.1][$0.2] } : elements
        guard numbers.allSatisfy(\.isFinite) else {
            throw JSHostException("InvalidStateError", "Cannot serialize a non-finite matrix")
        }
        let body = numbers.map(number).joined(separator: ", ")
        return (is2D ? "matrix(" : "matrix3d(") + body + ")"
    }

    mutating func set(_ number: Double, column: Int, row: Int) {
        if (row >= 2 || column == 2) && number != matrix_identity_double4x4[column][row] {
            is2D = false
        }
        value[column][row] = number
    }

    mutating func multiply(_ other: Self, before: Bool = false) {
        value = before ? other.value * value : value * other.value
        is2D = is2D && other.is2D
    }

    mutating func translate(_ offset: SIMD3<Double>) {
        var translation = matrix_identity_double4x4
        translation[3] = SIMD4(offset, 1)
        value = value * translation
        if offset.z != 0 { is2D = false }
    }

    mutating func scale(_ factors: SIMD3<Double>, origin: SIMD3<Double> = .zero) {
        if origin != .zero { translate(origin) }
        value = value * simd_double4x4(diagonal: SIMD4(factors, 1))
        if origin != .zero { translate(-origin) }
        if factors.z != 1 { is2D = false }
    }

    mutating func rotate(_ axis: SIMD3<Double>, degrees: Double) {
        if axis.x != 0 || axis.y != 0 { is2D = false }
        guard axis != .zero, degrees != 0 else { return }
        let radians = degrees * (.pi / 180)
        if axis.x == 0 && axis.y == 0 {
            // A quaternion conversion can perturb m33 even for a purely 2D rotation.
            let angle = axis.z < 0 ? -radians : radians
            let c = cos(angle)
            let s = sin(angle)
            var rotation = matrix_identity_double4x4
            rotation[0] = SIMD4(c, s, 0, 0)
            rotation[1] = SIMD4(-s, c, 0, 0)
            value = value * rotation
            return
        }
        let rotation = simd_quatd(angle: radians, axis: simd_normalize(axis))
        value = value * simd_double4x4(rotation)
    }

    mutating func skew(_ x: Double, _ y: Double) {
        var skew = matrix_identity_double4x4
        skew[1][0] = tan(x * (.pi / 180))
        skew[0][1] = tan(y * (.pi / 180))
        value = value * skew
    }

    mutating func invert() {
        guard value.determinant != 0 else {
            let invalid = SIMD4<Double>(repeating: .nan)
            value = simd_double4x4(invalid, invalid, invalid, invalid)
            is2D = false
            return
        }
        value = value.inverse
        // The implicit dimensions of a 2D matrix must remain exact after inversion.
        if is2D { restoreImplicitDimensions() }
    }
}
