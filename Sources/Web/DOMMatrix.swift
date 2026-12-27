import Foundation
import JavaScript
import simd

enum DOMMatrix {
    private typealias Snapshot = GeometrySnapshot<DOMMatrixValue>

    static func installLazy(in context: JSContext, isWindow: Bool, pointPrototype: JSObject)
        -> () -> (readOnly: JSObject, mutable: JSObject)
    {
        var installed: (readOnly: JSObject, mutable: JSObject)?
        let ensure: () -> (readOnly: JSObject, mutable: JSObject) = { [weak context, weak pointPrototype] in
            if let installed { return installed }
            guard let context, let pointPrototype else {
                preconditionFailure("Realm closed during DOMMatrix initialization")
            }
            let pair = install(in: context, isWindow: isWindow, pointPrototype: pointPrototype, staged: true)
            installed = pair
            return pair
        }
        context.registerClonePrototype(for: Snapshot.self) { snapshot in
            let pair = ensure()
            return snapshot.readOnly ? pair.readOnly : pair.mutable
        }
        let group = isWindow ? LazyWebAPIs.domMatrixWindow : LazyWebAPIs.domMatrixWorker
        context.defineLazyGlobals(schema: group.schema) { [weak context] index in
            guard let context else { return }
            let pair = ensure()
            let name = group[index]
            context.exposeLazyGlobal(name, for: name == "DOMMatrixReadOnly" ? pair.readOnly : pair.mutable)
        }
        return ensure
    }

    @discardableResult
    static func install(
        in context: JSContext,
        isWindow: Bool,
        pointPrototype: JSObject,
        staged: Bool = false
    ) -> (readOnly: JSObject, mutable: JSObject) {
        func interface(_ name: String, parent: JSObject? = nil) -> JSHostInterface {
            let readOnly = parent == nil
            let initialize: (JSObject, [JSValue]) throws -> Void = { [weak context] object, args in
                guard let context else { return }
                let input = args.first ?? .undefined
                let matrix: DOMMatrixValue
                if case .undefined = input {
                    matrix = DOMMatrixValue()
                } else {
                    var numbers: [Double] = []
                    if try context.forEachIterable(input, { numbers.append(try context.number($0)) }) {
                        matrix = try DOMMatrixValue(elements: numbers)
                    } else {
                        let string = try context.string(input)
                        guard isWindow else { throw JSError.type("CSS transforms require a Window") }
                        matrix = try DOMMatrixValue(css: string)
                    }
                }
                object.hostState = Snapshot(matrix, readOnly: readOnly)
            }
            let binding =
                staged
                ? context.makeLazyHostInterface(
                    name,
                    length: 0,
                    inheriting: parent,
                    initialize: initialize
                )
                : context.installHostInterface(
                    name,
                    length: 0,
                    inheriting: parent,
                    initialize: initialize
                )
            let prototype = binding.prototype
            if case .object(let constructor) = prototype["constructor"] {
                func factory(_ name: String, kind: JSTypedElementKind? = nil) {
                    constructor[name] = .object(
                        context.makeHostFunction(name, length: kind == nil ? 0 : 1) {
                            [weak context, weak prototype] args in
                            guard let context, let prototype else { return .undefined }
                            let input = args.first ?? .undefined
                            let matrix: DOMMatrixValue
                            if let kind {
                                matrix = try fromArray(input, kind: kind, in: context)
                            } else {
                                matrix = try DOMMatrixValue(input, in: context)
                            }
                            let object = context.makeHostObject(prototype: prototype)
                            object.hostState = Snapshot(matrix, readOnly: readOnly)
                            return .object(object)
                        }
                    )
                }
                factory("fromMatrix")
                factory("fromFloat32Array", kind: .float32)
                factory("fromFloat64Array", kind: .float64)
            }
            return binding
        }

        let base = interface("DOMMatrixReadOnly")
        let derived = interface("DOMMatrix", parent: base.prototype)
        let immutable = base.prototype
        let mutable = derived.prototype
        if !staged {
            context.registerClonePrototype(for: Snapshot.self) { $0.readOnly ? immutable : mutable }
        }
        if isWindow {
            if !staged {
                context.installGlobalAlias("SVGMatrix", for: mutable)
                context.installGlobalAlias("WebKitCSSMatrix", for: mutable)
            }
            base.method("toString", length: 0) { receiver, _ in
                .string(try Snapshot.from(receiver).serialized())
            }
            derived.method("setMatrixValue", length: 1) { [weak context] receiver, args in
                _ = try Snapshot.from(receiver, mutable: true)
                guard let context, case .object(let object) = receiver, let input = args.first else {
                    throw JSError.type("Expected a CSS transform list")
                }
                let matrix = try DOMMatrixValue(css: context.string(input))
                try Snapshot.store(matrix, in: object)
                return receiver
            }
        }

        let fields = DOMMatrixValue.affine + DOMMatrixValue.elements
        for (name, column, row) in fields {
            base.getter(name) { .number(try Snapshot.from($0).value[column][row]) }
            derived.accessor(
                name,
                get: { .number(try Snapshot.from($0, mutable: true).value[column][row]) },
                set: { [weak context] receiver, input in
                    _ = try Snapshot.from(receiver, mutable: true)
                    guard let context, case .object(let object) = receiver else { return }
                    let number = try context.number(input)
                    var matrix = try Snapshot.from(receiver)
                    matrix.set(number, column: column, row: row)
                    try Snapshot.store(matrix, in: object)
                }
            )
        }
        base.getter("is2D") { .boolean(try Snapshot.from($0).is2D) }
        base.getter("isIdentity") { .boolean(try Snapshot.from($0).isIdentity) }
        base.method("toJSON", length: 0) { [weak context] receiver, _ in
            let matrix = try Snapshot.from(receiver)
            guard let object = try context?.makeObject() else { return .undefined }
            for (name, column, row) in fields { object[name] = .number(matrix.value[column][row]) }
            object["is2D"] = .boolean(matrix.is2D)
            object["isIdentity"] = .boolean(matrix.isIdentity)
            return .object(object)
        }
        base.method("transformPoint", length: 0) { [weak context] receiver, args in
            _ = try Snapshot.from(receiver)
            guard let context else { return .undefined }
            let point = try DOMPoint.dictionary(args.first ?? .undefined, in: context)
            let matrix = try Snapshot.from(receiver)
            let result = context.makeHostObject(prototype: pointPrototype)
            result.hostState = DOMPoint.Snapshot(matrix.value * point, readOnly: false)
            return .object(result)
        }
        for kind in [JSTypedElementKind.float32, .float64] {
            base.method("to" + kind.rawValue, length: 0) { [weak context] receiver, _ in
                let numbers = try Snapshot.from(receiver).elements
                guard let context else { return .undefined }
                let bytes =
                    kind == .float32
                    ? numbers.map(Float.init).withUnsafeBytes { Array($0) }
                    : numbers.withUnsafeBytes { Array($0) }
                return try context.makeBufferView(
                    .typedArray(kind),
                    bytes: bytes,
                    byteOffset: 0,
                    byteLength: bytes.count
                )
            }
        }

        for operation in Operation.allCases {
            if operation != .preMultiply {
                base.method(operation.rawValue, length: 0) { [weak context] receiver, args in
                    _ = try Snapshot.from(receiver)
                    guard let context else { return .undefined }
                    let update = try operation.prepare(args, in: context)
                    var matrix = try Snapshot.from(receiver)
                    update(&matrix)
                    let object = context.makeHostObject(prototype: mutable)
                    object.hostState = Snapshot(matrix, readOnly: false)
                    return .object(object)
                }
            }
            if let name = operation.mutatingName {
                derived.method(name, length: 0) { [weak context] receiver, args in
                    _ = try Snapshot.from(receiver, mutable: true)
                    guard let context, case .object(let object) = receiver else { return .undefined }
                    let update = try operation.prepare(args, in: context)
                    var matrix = try Snapshot.from(receiver)
                    update(&matrix)
                    try Snapshot.store(matrix, in: object)
                    return receiver
                }
            }
        }
        return (immutable, mutable)
    }

    static func snapshot(_ transform: CGAffineTransform, in context: JSContext, prototype: JSObject) throws
        -> JSValue
    {
        let matrix = try DOMMatrixValue(elements: [
            transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty,
        ])
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = Snapshot(matrix, readOnly: false)
        return .object(object)
    }

    private static func fromArray(
        _ input: JSValue,
        kind: JSTypedElementKind,
        in context: JSContext
    ) throws -> DOMMatrixValue {
        let view = try context.bufferView(input)
        guard view.kind == .typedArray(kind) else { throw JSError.type("Expected a \(kind.rawValue)") }
        let count = view.byteLength / view.elementSize
        guard count == 6 || count == 16 else { throw JSError.type("Expected 6 or 16 elements") }
        let bytes = try context.bufferSourceBytes(input, operation: "DOMMatrix")
        let elements = bytes.withUnsafeBytes { buffer in
            (0..<count).map { index -> Double in
                let offset = index * view.elementSize
                if kind == .float32 {
                    return Double(buffer.loadUnaligned(fromByteOffset: offset, as: Float.self))
                }
                return buffer.loadUnaligned(fromByteOffset: offset, as: Double.self)
            }
        }
        return try DOMMatrixValue(elements: elements)
    }
}

extension DOMMatrix {
    private enum Operation: String, CaseIterable {
        case translate, scale, scaleNonUniform, scale3d, rotate, rotateFromVector, rotateAxisAngle
        case skewX, skewY, multiply, preMultiply, flipX, flipY, inverse

        var mutatingName: String? {
            switch self {
            case .scaleNonUniform, .flipX, .flipY: nil
            case .inverse: "invertSelf"
            default: rawValue + "Self"
            }
        }

        /// Finish Web IDL conversions before reading the receiver's current matrix.
        func prepare(_ args: [JSValue], in context: JSContext) throws -> (inout DOMMatrixValue) -> Void {
            func supplied(_ index: Int) -> Bool {
                guard args.indices.contains(index) else { return false }
                if case .undefined = args[index] { return false }
                return true
            }
            func number(_ index: Int, _ fallback: Double = 0) throws -> Double {
                supplied(index) ? try context.number(args[index]) : fallback
            }
            func vector(_ start: Int) throws -> SIMD3<Double> {
                try SIMD3(number(start), number(start + 1), number(start + 2))
            }
            switch self {
            case .translate:
                let offset = try vector(0)
                return { $0.translate(offset) }
            case .scale, .scaleNonUniform, .scale3d:
                let x = try number(0, 1)
                let factors: SIMD3<Double>
                let origin: SIMD3<Double>
                if self == .scale3d {
                    factors = SIMD3(repeating: x)
                    origin = try vector(1)
                } else if self == .scaleNonUniform {
                    factors = try SIMD3(x, number(1, 1), 1)
                    origin = .zero
                } else {
                    factors = try SIMD3(x, number(1, x), number(2, 1))
                    origin = try vector(3)
                }
                return { $0.scale(factors, origin: origin) }
            case .rotate:
                let angles = try vector(0)
                if !supplied(1) && !supplied(2) {
                    return { $0.rotate(SIMD3(0, 0, 1), degrees: angles.x) }
                }
                return {
                    $0.rotate(SIMD3(0, 0, 1), degrees: angles.z)
                    $0.rotate(SIMD3(0, 1, 0), degrees: angles.y)
                    $0.rotate(SIMD3(1, 0, 0), degrees: angles.x)
                }
            case .rotateFromVector:
                let x = try number(0)
                let y = try number(1)
                let angle = x == 0 && y == 0 ? 0 : atan2(y, x) * 180 / .pi
                return { $0.rotate(SIMD3(0, 0, 1), degrees: angle) }
            case .rotateAxisAngle:
                let axis = try vector(0)
                let angle = try number(3)
                return { $0.rotate(axis, degrees: angle) }
            case .skewX, .skewY:
                let angle = try number(0)
                return { $0.skew(self == .skewX ? angle : 0, self == .skewY ? angle : 0) }
            case .multiply, .preMultiply:
                let matrix = try DOMMatrixValue(args.first ?? .undefined, in: context)
                return { $0.multiply(matrix, before: self == .preMultiply) }
            case .flipX: return { $0.scale(SIMD3(-1, 1, 1)) }
            case .flipY: return { $0.scale(SIMD3(1, -1, 1)) }
            case .inverse: return { $0.invert() }
            }
        }
    }
}
