import JavaScript
import simd

enum DOMPoint {
    typealias Snapshot = GeometrySnapshot<SIMD4<Double>>

    static func install(in context: JSContext, isWindow: Bool) {
        let (base, mutable) = Snapshot.install(
            in: context,
            name: "DOMPoint",
            factory: "fromPoint",
            defaults: SIMD4(0, 0, 0, 1),
            fields: [("x", \.x), ("y", \.y), ("z", \.z), ("w", \.w)]
        )
        if isWindow { context.installGlobalAlias("SVGPoint", for: mutable) }
        base.method("matrixTransform", length: 0) { [weak context] receiver, arguments in
            _ = try Snapshot.from(receiver)
            guard let context else { return .undefined }
            let matrix = try DOMMatrixInit(arguments.first ?? .undefined, in: context)
            // Matrix getters can update this point during dictionary conversion.
            let point = try Snapshot.from(receiver)
            let object = context.makeHostObject(prototype: mutable)
            object.hostState = Snapshot(matrix.value * point, readOnly: false)
            return .object(object)
        }
    }
}

/// Geometry Interfaces §6.1. Dictionary conversion precedes validating the
/// affine aliases and the optional is2D flag. Matrix subscripts are column, row.
struct DOMMatrixInit {
    let value: simd_double4x4
    let is2D: Bool

    init(_ input: JSValue, in context: JSContext) throws {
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

        func member(_ column: Int, _ row: Int) -> String { "m\(column + 1)\(row + 1)" }

        // Web IDL reads inherited members first and sorts each dictionary by name.
        let affine = [("a", 0, 0), ("b", 0, 1), ("c", 1, 0), ("d", 1, 1), ("e", 3, 0), ("f", 3, 1)]
        let aliases = try affine.map { try number($0.0) }
        let entries = try affine.map { try number(member($0.1, $0.2)) }
        let flag = try context.property("is2D", of: input)
        var matrix = matrix_identity_double4x4
        var planar = true
        for column in 0..<4 {
            for row in 0..<4 where row >= 2 || column == 2 {
                guard let value = try number(member(column, row)) else { continue }
                if value != matrix[column][row] { planar = false }
                matrix[column][row] = value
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
    }
}
