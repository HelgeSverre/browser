import JavaScript
import simd

extension SIMD4<Double>: GeometryValue {}

enum DOMPoint {
    typealias Snapshot = GeometrySnapshot<SIMD4<Double>>

    private static let defaults = SIMD4<Double>(0, 0, 0, 1)
    private static var fields: [(String, WritableKeyPath<SIMD4<Double>, Double>)] {
        [("x", \.x), ("y", \.y), ("z", \.z), ("w", \.w)]
    }

    static func dictionary(_ input: JSValue, in context: JSContext) throws -> SIMD4<Double> {
        try Snapshot.dictionary(
            input,
            in: context,
            defaults: defaults,
            members: fields.sorted { $0.0 < $1.0 }
        )
    }

    static func install(in context: JSContext, isWindow: Bool) -> JSObject {
        let (base, mutable) = Snapshot.install(
            in: context,
            name: "DOMPoint",
            factory: "fromPoint",
            defaults: defaults,
            fields: fields
        )
        if isWindow { context.installGlobalAlias("SVGPoint", for: mutable) }
        base.method("matrixTransform", length: 0) { [weak context] receiver, arguments in
            _ = try Snapshot.from(receiver)
            guard let context else { return .undefined }
            let matrix = try DOMMatrixValue(arguments.first ?? .undefined, in: context)
            // Matrix getters can update this point during dictionary conversion.
            let point = try Snapshot.from(receiver)
            let object = context.makeHostObject(prototype: mutable)
            object.hostState = Snapshot(matrix.value * point, readOnly: false)
            return .object(object)
        }
        return mutable
    }
}
