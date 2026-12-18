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
            let matrix = try DOMMatrixValue(arguments.first ?? .undefined, in: context)
            // Matrix getters can update this point during dictionary conversion.
            let point = try Snapshot.from(receiver)
            let object = context.makeHostObject(prototype: mutable)
            object.hostState = Snapshot(matrix.value * point, readOnly: false)
            return .object(object)
        }
    }
}
