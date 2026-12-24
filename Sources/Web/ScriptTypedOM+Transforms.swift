import CSS
import JavaScript
import simd

/// One function of a transform. Its arguments are `CSSNumericValue` objects, except for the matrix
/// and for a perspective of `none`.
final class TransformComponentState: TypedValueState {
    let kind: TypedOMInterfaces.Kind
    /// By name: the members of the interface.
    fileprivate(set) var arguments: [(name: String, value: JSObject)]
    fileprivate var storedIs2D: Bool

    fileprivate init(
        _ kind: TypedOMInterfaces.Kind,
        _ arguments: [(name: String, value: JSObject)],
        is2D: Bool
    ) {
        self.kind = kind
        self.arguments = arguments
        storedIs2D = is2D
    }

    /// CSS Typed OM 1 §4.4. Skews are always flat and a perspective never is.
    var is2D: Bool {
        get { storedIs2D }
        set {
            switch kind {
            case .skew, .skewX, .skewY, .perspective: break
            default: storedIs2D = newValue
            }
        }
    }

    static func from(_ value: JSValue, kind: TypedOMInterfaces.Kind? = nil) throws -> TransformComponentState
    {
        let state: TransformComponentState = try TypedOMInterfaces.state(value, kind ?? .component)
        guard kind == nil || state.kind == kind else {
            throw JSError.type("Expected a \(kind!.rawValue)")
        }
        return state
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        arguments.claimStorage()
        for argument in arguments { graph.visit(.object(argument.value)) }
    }

    private func matrixArgument() throws -> DOMMatrixValue {
        try GeometrySnapshot<DOMMatrixValue>.from(.object(arguments[0].value))
    }

    override func text(_ context: JSContext) throws -> String {
        if kind == .matrix {
            var matrix = try matrixArgument()
            matrix.is2D = is2D
            return try matrix.serialized()
        }
        var name = kind.functionName
        var texts = try arguments.map { try $0.value.typedValue()?.text(context) ?? "" }
        func unit(_ index: Int) -> UnitStyleValue? { arguments[index].value.hostState as? UnitStyleValue }
        switch kind {
        case .translate, .rotate, .scale:
            if !is2D {
                name += "3d"
            } else if kind == .rotate {
                texts = [texts[3]]
            } else {
                texts.removeLast()
                if kind == .scale, texts[0] == texts[1] { texts.removeLast() }
            }
        case .skew:
            if unit(1)?.value == 0 { texts.removeLast() }
        case .perspective:
            // The function does not accept a negative length.
            if let length = unit(0), length.value < 0 {
                texts = [CSSTypedNumber.math(.sum, [.unit(length.value, length.unit)]).cssText]
            }
        default: break
        }
        return "\(name)(\(texts.joined(separator: ", ")))"
    }

    /// CSS Typed OM 1 §4.4. Throws if a length depends on something other than its unit.
    func matrix(_ context: JSContext) throws -> DOMMatrixValue {
        func number(_ index: Int, _ unit: String) throws -> Double {
            let number = try arguments[index].value.numericState?.number(context)
            guard let value = try number?.converted(to: unit, checkpoint: context.hostIterationStep) else {
                throw JSError.type("The transform has no matrix without a layout")
            }
            return value
        }
        func vector(_ unit: String) throws -> SIMD3<Double> {
            SIMD3(
                try number(0, unit),
                try number(1, unit),
                is2D ? (kind == .scale ? 1 : 0) : try number(2, unit)
            )
        }
        var result = DOMMatrixValue()
        switch kind {
        case .translate: result.translate(try vector("px"))
        case .scale: result.scale(try vector("number"))
        case .rotate:
            let axis = is2D ? SIMD3(0, 0, 1) : try vector("number")
            result.rotate(axis, degrees: try number(3, "deg"))
        case .skew: result.skew(try number(0, "deg"), try number(1, "deg"))
        case .skewX: result.skew(try number(0, "deg"), 0)
        case .skewY: result.skew(0, try number(0, "deg"))
        case .perspective:
            if arguments[0].value.hostState is NumericStyleValue {
                // CSS Transforms 2 §6.1. Distances below a pixel count as one.
                result.set(-1 / max(1, try number(0, "px")), column: 2, row: 3)
            }
        case .matrix:
            result = try matrixArgument()
            if is2D, !result.is2D {
                let flat = DOMMatrixValue.affine.map { result.value[$0.1][$0.2] }
                result = try DOMMatrixValue(elements: flat)
            }
        default: break
        }
        result.is2D = is2D
        return result
    }
}

extension TypedOMInterfaces.Kind {
    fileprivate var functionName: String {
        switch self {
        case .translate: "translate"
        case .rotate: "rotate"
        case .scale: "scale"
        case .skew: "skew"
        case .skewX: "skewX"
        case .skewY: "skewY"
        default: "perspective"
        }
    }
}

extension TypedOMInterfaces {
    private enum Argument {
        case length, lengthPercentage, number, angle
        /// A length or the keyword `none`.
        case perspective
    }

    func make(_ transform: CSSTypedTransform) -> JSObject {
        func component(_ kind: Kind, _ values: [(String, CSSTypedNumber)], is2D: Bool = true) -> JSObject {
            make(kind, TransformComponentState(kind, values.map { ($0.0, make($0.1)) }, is2D: is2D))
        }
        switch transform {
        case .translate(let x, let y, let z, let is2D):
            return component(.translate, [("x", x), ("y", y), ("z", z)], is2D: is2D)
        case .scale(let x, let y, let z, let is2D):
            return component(.scale, [("x", x), ("y", y), ("z", z)], is2D: is2D)
        case .rotate(let x, let y, let z, let angle, let is2D):
            return component(.rotate, [("x", x), ("y", y), ("z", z), ("angle", angle)], is2D: is2D)
        case .skew(let x, let y): return component(.skew, [("ax", x), ("ay", y)])
        case .skewX(let x): return component(.skewX, [("ax", x)])
        case .skewY(let y): return component(.skewY, [("ay", y)])
        case .perspective(let length?): return component(.perspective, [("length", length)], is2D: false)
        case .perspective(nil):
            let none = make(.keyword, KeywordStyleValue("none"))
            return make(
                .perspective,
                TransformComponentState(.perspective, [("length", none)], is2D: false)
            )
        case .matrix(let elements):
            let matrix = (try? DOMMatrixValue(elements: elements)) ?? DOMMatrixValue()
            return make(
                .matrix,
                TransformComponentState(.matrix, [("matrix", make(matrix))], is2D: elements.count == 6)
            )
        }
    }

    private func make(_ matrix: DOMMatrixValue) -> JSObject {
        let object = context.makeHostObject(prototype: matrixPrototype)
        object.hostState = GeometrySnapshot(matrix, readOnly: false)
        return object
    }

    private func argument(_ value: JSValue, _ kind: Argument) throws -> JSObject {
        if kind == .perspective {
            if case .object(let object) = value, object.hostState is NumericStyleValue {
                return try argument(value, .length)
            }
            if case .object(let object) = value, let keyword = object.hostState as? KeywordStyleValue {
                guard keyword.value.asciiLowercased == "none" else { throw JSError.type("Expected none") }
                return object
            }
            guard try context.string(value).asciiLowercased == "none" else {
                throw JSError.type("Expected a length or none")
            }
            return make(.keyword, KeywordStyleValue("none"))
        }
        let object = try numeric(value)
        guard let type = object.numericState?.type else { throw JSError.type("Invalid number") }
        let matches =
            switch kind {
            case .length, .perspective: type.matches(.length)
            case .lengthPercentage: type.matches(.length, percentages: true)
            case .number: type.matches(nil)
            case .angle: type.matches(.angle)
            }
        guard matches else { throw JSError.type("The number has the wrong type") }
        return object
    }

    func installTransforms() {
        installTransformValue()
        install(.component) { interface in
            interface.method("toString", length: 0) { [weak self] receiver, _ in
                let state = try TransformComponentState.from(receiver)
                guard let self else { throw JSError.host("Context closed") }
                return .string(try state.text(context))
            }
            interface.method("toMatrix", length: 0) { [weak self] receiver, _ in
                let state = try TransformComponentState.from(receiver)
                guard let self else { throw JSError.host("Context closed") }
                return .object(make(try state.matrix(context)))
            }
            interface.accessor(
                "is2D",
                get: { .boolean(try TransformComponentState.from($0).is2D) },
                set: { try TransformComponentState.from($0).is2D = $1.isTruthy }
            )
        }
        installComponent(
            .translate,
            [("x", .lengthPercentage), ("y", .lengthPercentage), ("z", .length)],
            required: 2
        ) {
            interfaces,
            values in
            let depth = values.count > 2 ? values[2] : .undefined
            var is2D = true
            if case .undefined = depth {} else { is2D = false }
            let z = is2D ? interfaces.make(.unit(0, "px")) : try interfaces.argument(depth, .length)
            return ([values[0], values[1], .object(z)], is2D)
        }
        installComponent(.scale, [("x", .number), ("y", .number), ("z", .number)], required: 2) {
            interfaces,
            values in
            let depth = values.count > 2 ? values[2] : .undefined
            if case .undefined = depth {
                return ([values[0], values[1], .object(interfaces.make(.number(1)))], true)
            }
            return ([values[0], values[1], depth], false)
        }
        let rotation: [(name: String, type: Argument)] = [
            ("x", .number), ("y", .number), ("z", .number), ("angle", .angle),
        ]
        installComponent(.rotate, rotation, required: 1) { interfaces, values in
            if values.count >= 4 { return (Array(values.prefix(4)), false) }
            guard values.count == 1 else { throw JSError.type("CSSRotate takes 1 or 4 arguments") }
            let zero = JSValue.object(interfaces.make(.number(0)))
            return ([zero, zero, .object(interfaces.make(.number(1))), values[0]], true)
        }
        installComponent(.skew, [("ax", .angle), ("ay", .angle)], required: 2) { ($1, true) }
        installComponent(.skewX, [("ax", .angle)], required: 1) { ($1, true) }
        installComponent(.skewY, [("ay", .angle)], required: 1) { ($1, true) }
        installComponent(.perspective, [("length", .perspective)], required: 1) { ($1, false) }
        installMatrixComponent()
    }

    /// `complete` supplies every member from the arguments of the constructor, and whether the function
    /// is flat.
    private func installComponent(
        _ kind: Kind,
        _ members: [(name: String, type: Argument)],
        required: Int,
        complete: @escaping (TypedOMInterfaces, [JSValue]) throws -> ([JSValue], Bool)
    ) {
        let interface = install(kind, inheriting: .component, length: required) { interfaces, arguments in
            let (values, is2D) = try complete(interfaces, arguments)
            let typed = try zip(members, values).map { member, value in
                (name: member.name, value: try interfaces.argument(value, member.type))
            }
            return TransformComponentState(kind, typed, is2D: is2D)
        }
        for (index, member) in members.enumerated() {
            interface.accessor(
                member.name,
                get: { .object(try TransformComponentState.from($0, kind: kind).arguments[index].value) },
                set: { [weak self] receiver, value in
                    let state = try TransformComponentState.from(receiver, kind: kind)
                    if let self { state.arguments[index].value = try argument(value, member.type) }
                }
            )
        }
    }

    private func installMatrixComponent() {
        let interface = install(.matrix, inheriting: .component, length: 1) { interfaces, arguments in
            let matrix = try GeometrySnapshot<DOMMatrixValue>.from(arguments[0])
            var is2D = matrix.is2D
            switch arguments.dropFirst().first ?? .undefined {
            case .undefined, .null: break
            case .object:
                let flag = try interfaces.context.property("is2D", of: arguments[1])
                if case .undefined = flag {} else { is2D = flag.isTruthy }
            default: throw JSError.type("Expected CSSMatrixComponentOptions")
            }
            return TransformComponentState(.matrix, [("matrix", interfaces.make(matrix))], is2D: is2D)
        }
        interface.accessor(
            "matrix",
            get: { .object(try TransformComponentState.from($0, kind: .matrix).arguments[0].value) },
            set: { receiver, value in
                let state = try TransformComponentState.from(receiver, kind: .matrix)
                _ = try GeometrySnapshot<DOMMatrixValue>.from(value, mutable: true)
                guard case .object(let matrix) = value else { return }
                state.arguments[0].value = matrix
            }
        )
    }

    private func installTransformValue() {
        let interface = install(.transform, inheriting: .styleValue, length: 1) { interfaces, arguments in
            var items: [JSValue] = []
            guard
                try interfaces.context.forEachIterable(
                    arguments[0],
                    {
                        _ = try TransformComponentState.from($0)
                        items.append($0)
                    }
                )
            else { throw JSError.type("Expected a sequence of transform functions") }
            guard !items.isEmpty else { throw JSError.type("A transform needs at least one function") }
            return TransformStyleValue(items)
        }
        func components(_ receiver: JSValue) throws -> [TransformComponentState] {
            let state: TransformStyleValue = try Self.state(receiver, .transform)
            return try state.items.map { try TransformComponentState.from($0) }
        }
        interface.getter("length") { .number(Double(try components($0).count)) }
        interface.getter("is2D") { .boolean(try components($0).allSatisfy(\.is2D)) }
        interface.method("toMatrix", length: 0) { [weak self] receiver, _ in
            let components = try components(receiver)
            guard let self else { throw JSError.host("Context closed") }
            var result = DOMMatrixValue()
            for component in components { result.multiply(try component.matrix(context)) }
            return .object(make(result))
        }
        context.installValueIterable(on: interface.prototype)
    }
}
