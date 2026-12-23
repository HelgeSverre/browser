import CSS
import JavaScript

/// What a typed CSS value holds. Values refer to their parts as script objects, because scripts can
/// change a part after it became part of another value.
class TypedValueState: JSReferenceHolder {
    func visitReferences(_ graph: inout JSReferenceGraph) {}

    /// CSS Typed OM 1 §6. `active` holds the values that are being serialized.
    func text(in active: [TypedValueState] = []) throws -> String { "" }
}

/// The state of a `CSSStyleValue`, as opposed to a part of one.
class StyleValueState: TypedValueState {}

/// A value that scripts can only read as text. It belongs to the property it came from.
final class OpaqueStyleValue: StyleValueState {
    let source: String
    let property: String

    init(_ source: String, property: String) {
        self.source = source
        self.property = property
    }

    override func text(in active: [TypedValueState]) throws -> String { source }
}

final class KeywordStyleValue: StyleValueState {
    var value: String
    init(_ value: String) { self.value = value }
    override func text(in active: [TypedValueState]) throws -> String {
        serializedCSSIdentifier(JSString(value)).text
    }
}

class NumericStyleValue: StyleValueState {
    var number: CSSTypedNumber { .number(0) }
    override final func text(in active: [TypedValueState]) throws -> String { number.cssText }
}

final class UnitStyleValue: NumericStyleValue {
    var value: Double
    let unit: String

    init(_ value: Double, _ unit: String) {
        self.value = value
        self.unit = unit
    }

    override var number: CSSTypedNumber { .unit(value, unit) }
}

final class MathStyleValue: NumericStyleValue {
    let kind: CSSMathOperator
    private(set) var operands: [JSObject]

    init(_ kind: CSSMathOperator, _ operands: [JSObject]) {
        self.kind = kind
        self.operands = operands
    }

    override var number: CSSTypedNumber { .math(kind, operands.map(\.typedNumber)) }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        operands.claimStorage()
        for operand in operands { graph.visit(.object(operand)) }
    }
}

/// An indexed list of parts: numbers, unparsed segments or transform functions.
private protocol TypedValueList: AnyObject {
    var items: [JSValue] { get }
}

private final class NumericArrayState: TypedValueList, JSReferenceHolder {
    private(set) var items: [JSValue]
    init(_ items: [JSObject]) { self.items = items.map(JSValue.object) }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        items.claimStorage()
        for item in items { graph.visit(item) }
    }
}

final class UnparsedStyleValue: StyleValueState, TypedValueList {
    /// Strings and `CSSVariableReferenceValue` objects.
    var items: [JSValue]
    init(_ items: [JSValue]) { self.items = items }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        items.claimStorage()
        for item in items { graph.visit(item) }
    }

    override func text(in active: [TypedValueState]) throws -> String {
        // A fallback can contain the reference it belongs to.
        guard !active.contains(where: { $0 === self }) else {
            throw JSError.type("A CSS value cannot contain itself")
        }
        return try items.map { item in
            switch item {
            case .object(let object): try object.typedValue()?.text(in: active + [self]) ?? ""
            case .string(let text): text.text
            default: ""
            }
        }.joined()
    }
}

private final class VariableReferenceState: TypedValueState {
    var variable: String
    private(set) var fallback: JSObject?

    init(_ variable: String, fallback: JSObject?) {
        self.variable = variable
        self.fallback = fallback
    }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(fallback.map(JSValue.object))
    }

    override func text(in active: [TypedValueState]) throws -> String {
        guard let fallback = try fallback?.typedValue()?.text(in: active) else { return "var(\(variable))" }
        return "var(\(variable),\(fallback))"
    }
}

final class TransformStyleValue: StyleValueState, TypedValueList {
    /// `CSSTransformComponent` objects.
    var items: [JSValue]
    init(_ items: [JSValue]) { self.items = items }

    override func visitReferences(_ graph: inout JSReferenceGraph) {
        items.claimStorage()
        for item in items { graph.visit(item) }
    }

    override func text(in active: [TypedValueState]) throws -> String {
        try items.map { try TransformComponentState.from($0).text() }.joined(separator: " ")
    }
}

extension JSObject {
    func typedValue() -> TypedValueState? { hostState as? TypedValueState }

    /// The current number of an object that is known to be a `CSSNumericValue`.
    var typedNumber: CSSTypedNumber { (hostState as? NumericStyleValue)?.number ?? .number(0) }
}

/// CSS Typed OM 1. The interfaces of typed CSS values in a window.
final class TypedOMInterfaces {
    enum Kind: String {
        case styleValue = "CSSStyleValue"
        case keyword = "CSSKeywordValue"
        case image = "CSSImageValue"
        case unparsed = "CSSUnparsedValue"
        case variable = "CSSVariableReferenceValue"
        case numeric = "CSSNumericValue"
        case unit = "CSSUnitValue"
        case math = "CSSMathValue"
        case sum = "CSSMathSum"
        case product = "CSSMathProduct"
        case negate = "CSSMathNegate"
        case invert = "CSSMathInvert"
        case min = "CSSMathMin"
        case max = "CSSMathMax"
        case clamp = "CSSMathClamp"
        case numericArray = "CSSNumericArray"
        case transform = "CSSTransformValue"
        case component = "CSSTransformComponent"
        case translate = "CSSTranslate"
        case rotate = "CSSRotate"
        case scale = "CSSScale"
        case skew = "CSSSkew"
        case skewX = "CSSSkewX"
        case skewY = "CSSSkewY"
        case perspective = "CSSPerspective"
        case matrix = "CSSMatrixComponent"

        init(_ kind: CSSMathOperator) {
            switch kind {
            case .sum: self = .sum
            case .product: self = .product
            case .negate: self = .negate
            case .invert: self = .invert
            case .min: self = .min
            case .max: self = .max
            case .clamp: self = .clamp
            }
        }
    }

    unowned let context: JSContext
    private var prototypes: [Kind: JSObject] = [:]
    let matrixPrototype: JSObject

    init(_ bridge: ScriptBridge) {
        context = bridge.context
        matrixPrototype = bridge.matrixPrototype
        installStyleValue()
        installNumericValues()
        installMathValues()
        installUnparsedValues()
        installTransforms()
    }

    // MARK: Interfaces

    /// An interface that scripts cannot construct.
    @discardableResult
    func install(
        _ kind: Kind,
        inheriting parent: Kind? = nil,
        configure: (JSHostInterface) -> Void
    ) -> JSObject {
        let prototype = context.installHostInterface(
            kind.rawValue,
            inheriting: parent.flatMap { prototypes[$0] },
            configure: configure
        )
        prototypes[kind] = prototype
        return prototype
    }

    func install(
        _ kind: Kind,
        inheriting parent: Kind? = nil,
        length: Int,
        construct: @escaping (TypedOMInterfaces, [JSValue]) throws -> TypedValueState
    ) -> JSHostInterface {
        let interface = context.installHostInterface(
            kind.rawValue,
            length: length,
            inheriting: parent.flatMap { prototypes[$0] }
        ) { [weak self] object, arguments in
            guard let self else { throw JSError.host("Context closed") }
            guard arguments.count >= length else {
                throw JSError.type("\(kind.rawValue) requires \(length) arguments")
            }
            let state = try construct(self, arguments)
            attach(state, to: object)
        }
        prototypes[kind] = interface.prototype
        return interface
    }

    /// Adds a static operation to the constructor of an interface.
    private func installStatic(
        _ name: String,
        on prototype: JSObject,
        length: Int,
        _ body: @escaping (TypedOMInterfaces, [JSValue]) throws -> JSValue
    ) {
        guard case .object(let constructor) = prototype["constructor"] else { return }
        constructor[name] = .object(
            context.makeHostFunction(name, length: length) { [weak self] arguments in
                guard let self else { throw JSError.host("Context closed") }
                guard arguments.count >= length else { throw JSError.type("Missing arguments for \(name)") }
                return try body(self, arguments)
            }
        )
    }

    static func state<State>(_ receiver: JSValue, _ kind: Kind) throws -> State {
        guard case .object(let object) = receiver, let state = object.hostState as? State else {
            throw JSError.type("Expected a \(kind.rawValue)")
        }
        return state
    }

    // MARK: Objects

    func make(_ kind: Kind, _ state: TypedValueState) -> JSObject {
        let object = context.makeHostObject(prototype: prototypes[kind]!)
        attach(state, to: object)
        return object
    }

    private func attach(_ state: TypedValueState, to object: JSObject) {
        object.hostState = state
        switch state {
        case let state as UnparsedStyleValue:
            installItems(of: state, on: object) { [weak self, weak state] index, value in
                guard let self, let state else { return }
                let item = try unparsedSegment(value)
                if index == state.items.count { state.items.append(item) } else { state.items[index] = item }
            }
        case let state as TransformStyleValue:
            installItems(of: state, on: object) { [weak state] index, value in
                guard let state else { return }
                _ = try TransformComponentState.from(value)
                if index == state.items.count {
                    state.items.append(value)
                } else {
                    state.items[index] = value
                }
            }
        default: break
        }
    }

    /// Indexed properties. A list with a setter also accepts the index after the last item.
    private func installItems(
        of state: some TypedValueList,
        on object: JSObject,
        set: ((Int, JSValue) throws -> Void)? = nil
    ) {
        var setIndex: ((Int, JSValue) throws -> Void)?
        if let set {
            setIndex = { [weak state] index, value in
                guard let state else { return }
                guard index <= state.items.count else {
                    throw JSError.range("The index is past the end of the CSS value")
                }
                try set(index, value)
            }
        }
        object.defineLiveProperties(
            writable: set != nil,
            indexed: true,
            setIndex: setIndex,
            keys: { [weak state] in state?.items.indices.map(String.init) ?? [] },
            value: { [weak state] key in
                guard let state, let index = Int(key), String(index) == key,
                    state.items.indices.contains(index)
                else { return nil }
                return state.items[index]
            }
        )
    }

    func make(_ number: CSSTypedNumber) -> JSObject {
        switch number {
        case .unit(let value, let unit): make(.unit, UnitStyleValue(value, unit))
        case .math(let kind, let operands):
            make(Kind(kind), MathStyleValue(kind, operands.map { make($0) }))
        }
    }

    func make(_ value: CSSTypedValue, property: String) -> JSObject {
        switch value {
        case .keyword(let keyword): make(.keyword, KeywordStyleValue(keyword))
        case .number(let number): make(number)
        case .unparsed(let segments): make(segments)
        case .transform(let list):
            make(.transform, TransformStyleValue(list.map { .object(make($0)) }))
        case .image(let text): make(.image, OpaqueStyleValue(text, property: property))
        case .other(let text): make(.styleValue, OpaqueStyleValue(text, property: property))
        }
    }

    private func make(_ segments: [CSSUnparsedSegment]) -> JSObject {
        let items = segments.map { segment -> JSValue in
            switch segment {
            case .text(let text): return .string(text)
            case .variable(let name, let fallback):
                let fallback = fallback.map { make($0) }
                return .object(make(.variable, VariableReferenceState(name, fallback: fallback)))
            }
        }
        return make(.unparsed, UnparsedStyleValue(items))
    }

    // MARK: Conversion

    /// Web IDL `double`.
    func double(_ value: JSValue) throws -> Double {
        let number = try context.number(value)
        guard number.isFinite else { throw JSError.type("Expected a finite number") }
        return number
    }

    /// CSS Typed OM 1 §4.3. A `CSSNumberish` as an object.
    func numeric(_ value: JSValue) throws -> JSObject {
        if case .object(let object) = value, object.hostState is NumericStyleValue { return object }
        return make(.number(try double(value)))
    }

    private func unparsedSegment(_ value: JSValue) throws -> JSValue {
        if case .object(let object) = value, object.hostState is VariableReferenceState { return value }
        return .string(try context.string(value))
    }

    // MARK: Style values

    private func installStyleValue() {
        let prototype = install(.styleValue) { interface in
            interface.method("toString", length: 0) { receiver, _ in
                let state: StyleValueState = try Self.state(receiver, .styleValue)
                return .string(try state.text())
            }
        }
        for name in ["parse", "parseAll"] {
            installStatic(name, on: prototype, length: 2) { interfaces, arguments in
                let context = interfaces.context
                let property = try StylePropertyMapState.property(context.string(arguments[0]))
                let text = try context.string(arguments[1])
                guard let value = StyleSheet.propertyValue(text, for: property),
                    property.hasPrefix("--") || !value.isEmpty
                else {
                    throw JSError.type("Invalid value for \(property)")
                }
                let values = CSSTypedValue.reify(value, for: property).map {
                    JSValue.object(interfaces.make($0, property: property))
                }
                return name == "parse" ? values.first ?? .null : try context.makeArray(values)
            }
        }

        let keyword = install(.keyword, inheriting: .styleValue, length: 1) { interfaces, arguments in
            KeywordStyleValue(try interfaces.keyword(arguments[0]))
        }
        keyword.accessor(
            "value",
            get: {
                let state: KeywordStyleValue = try Self.state($0, .keyword)
                return .string(state.value)
            },
            set: { [weak self] receiver, value in
                let state: KeywordStyleValue = try Self.state(receiver, .keyword)
                guard let self else { return }
                state.value = try self.keyword(value)
            }
        )
        install(.image, inheriting: .styleValue) { _ in }
    }

    private func keyword(_ value: JSValue) throws -> String {
        let text = try context.string(value)
        guard !text.isEmpty else { throw JSError.type("A CSS keyword cannot be empty") }
        return text
    }

    // MARK: Numbers

    private func installNumericValues() {
        let prototype = install(.numeric, inheriting: .styleValue) { interface in
            func method(
                _ name: String,
                _ body: @escaping (TypedOMInterfaces, JSObject, [JSValue]) throws -> JSValue
            ) {
                interface.method(name, length: 0) { [weak self] receiver, arguments in
                    let _: NumericStyleValue = try Self.state(receiver, .numeric)
                    guard let self, case .object(let object) = receiver else { return .undefined }
                    return try body(self, object, arguments)
                }
            }
            func operation(_ name: String, _ kind: CSSMathOperator, opposite: Bool = false) {
                method(name) { interfaces, object, arguments in
                    var operands = try arguments.map(interfaces.numeric)
                    if opposite {
                        operands = try operands.map {
                            kind == .sum ? interfaces.negated($0) : try interfaces.inverted($0)
                        }
                    }
                    return .object(try interfaces.combine(kind, object, operands))
                }
            }
            operation("add", .sum)
            operation("sub", .sum, opposite: true)
            operation("mul", .product)
            operation("div", .product, opposite: true)
            operation("min", .min)
            operation("max", .max)
            method("equals") { interfaces, object, arguments in
                let numbers = try arguments.map { try interfaces.numeric($0).typedNumber }
                return .boolean(numbers.allSatisfy { $0 == object.typedNumber })
            }
            method("toSum") { interfaces, object, arguments in
                let units = try arguments.map { try interfaces.unit($0, error: "SyntaxError") }
                guard let addends = object.typedNumber.addends(in: units) else {
                    throw JSError.type("The value has other units")
                }
                return .object(interfaces.make(.math(.sum, addends)))
            }
            method("type") { interfaces, object, _ in
                let result = try interfaces.context.makeObject()
                guard let type = object.typedNumber.type else { return .object(result) }
                var entries = type.powers.map { ($0.key.rawValue, JSValue.number(Double($0.value))) }
                if let hint = type.percentHint { entries.append(("percentHint", .string(hint.rawValue))) }
                // Web IDL §3.2.17 orders the members of a dictionary by name.
                for (name, value) in entries.sorted(by: { $0.0 < $1.0 }) { result[name] = value }
                return .object(result)
            }
            interface.method("to", length: 1) { [weak self] receiver, arguments in
                let state: NumericStyleValue = try Self.state(receiver, .numeric)
                guard let self, let argument = arguments.first else { throw JSError.type("Missing unit") }
                let unit = try self.unit(argument, error: "SyntaxError")
                guard let value = state.number.converted(to: unit) else {
                    throw JSError.type("Cannot convert the value to \(unit)")
                }
                return .object(make(.unit(value, unit)))
            }
        }
        installStatic("parse", on: prototype, length: 1) { interfaces, arguments in
            guard let number = CSSTypedNumber(parsing: try interfaces.context.string(arguments[0])) else {
                throw JSHostException("SyntaxError", "Expected a CSS number")
            }
            return .object(interfaces.make(number))
        }

        let unit = install(.unit, inheriting: .numeric, length: 2) { interfaces, arguments in
            UnitStyleValue(try interfaces.double(arguments[0]), try interfaces.unit(arguments[1], error: nil))
        }
        unit.accessor(
            "value",
            get: {
                let state: UnitStyleValue = try Self.state($0, .unit)
                return .number(state.value)
            },
            set: { [weak self] receiver, value in
                let state: UnitStyleValue = try Self.state(receiver, .unit)
                if let self { state.value = try double(value) }
            }
        )
        unit.getter("unit") {
            let state: UnitStyleValue = try Self.state($0, .unit)
            return .string(state.unit)
        }
    }

    private func unit(_ value: JSValue, error: String?) throws -> String {
        let unit = try context.string(value).asciiLowercased
        guard CSSNumericType(unit: unit) != nil else {
            let message = "Unknown CSS unit"
            throw error.map { JSHostException($0, message) as any Error } ?? JSError.type(message)
        }
        return unit
    }

    private func negated(_ object: JSObject) -> JSObject {
        switch object.hostState {
        case let state as MathStyleValue where state.kind == .negate: state.operands[0]
        case let state as UnitStyleValue: make(.unit(-state.value, state.unit))
        default: make(.negate, MathStyleValue(.negate, [object]))
        }
    }

    private func inverted(_ object: JSObject) throws -> JSObject {
        switch object.hostState {
        case let state as MathStyleValue where state.kind == .invert: return state.operands[0]
        case let state as UnitStyleValue where state.unit == "number":
            guard state.value != 0 else { throw JSError.range("Division by zero") }
            return make(.number(1 / state.value))
        default: return make(.invert, MathStyleValue(.invert, [object]))
        }
    }

    /// Applies an operation. Units that agree give a single number instead of a calculation.
    private func combine(_ kind: CSSMathOperator, _ object: JSObject, _ others: [JSObject]) throws -> JSObject
    {
        var operands = [object]
        if let state = object.hostState as? MathStyleValue, state.kind == kind { operands = state.operands }
        operands += others
        let units = operands.compactMap { $0.hostState as? UnitStyleValue }
        if units.count == operands.count {
            let numbers = units.map(\.value)
            if kind == .product {
                let dimensions = units.lazy.map(\.unit).filter { $0 != "number" }
                if dimensions.count <= 1 {
                    return make(.unit(numbers.reduce(1, *), dimensions.first ?? "number"))
                }
            } else if units.allSatisfy({ $0.unit == units[0].unit }) {
                let value =
                    switch kind {
                    case .min: numbers.min()!
                    case .max: numbers.max()!
                    default: numbers.reduce(0, +)
                    }
                return make(.unit(value, units[0].unit))
            }
        }
        return make(Kind(kind), try calculation(kind, operands))
    }

    private func calculation(_ kind: CSSMathOperator, _ operands: [JSObject]) throws -> MathStyleValue {
        let state = MathStyleValue(kind, operands)
        guard state.number.type != nil else { throw JSError.type("The CSS units cannot be combined") }
        return state
    }

    // MARK: Calculations

    private func installMathValues() {
        install(.math, inheriting: .numeric) { interface in
            interface.getter("operator") {
                let state: MathStyleValue = try Self.state($0, .math)
                return .string(state.kind.rawValue)
            }
        }
        install(.numericArray) { interface in
            interface.getter("length") {
                let state: NumericArrayState = try Self.state($0, .numericArray)
                return .number(Double(state.items.count))
            }
            context.installValueIterable(on: interface.prototype)
        }
        func mathState(_ receiver: JSValue, _ operation: CSSMathOperator) throws -> MathStyleValue {
            let state: MathStyleValue = try Self.state(receiver, Kind(operation))
            guard state.kind == operation else {
                throw JSError.type("Expected a \(Kind(operation).rawValue)")
            }
            return state
        }
        let lists = JSHostSlot("values")
        for operation in [CSSMathOperator.sum, .product, .min, .max] {
            let interface = install(Kind(operation), inheriting: .math, length: 0) { interfaces, arguments in
                let operands = try arguments.map(interfaces.numeric)
                guard !operands.isEmpty else {
                    throw JSHostException("SyntaxError", "A calculation needs at least one value")
                }
                return try interfaces.calculation(operation, operands)
            }
            interface.getter("values") { [weak self] receiver in
                let state = try mathState(receiver, operation)
                guard let self, case .object(let object) = receiver else { return .undefined }
                if let list = lists[object] { return list }
                let list = context.makeHostObject(prototype: prototypes[.numericArray]!)
                let items = NumericArrayState(state.operands)
                list.hostState = items
                installItems(of: items, on: list)
                lists[object] = .object(list)
                return .object(list)
            }
        }
        for operation in [CSSMathOperator.negate, .invert] {
            let interface = install(Kind(operation), inheriting: .math, length: 1) { interfaces, arguments in
                try interfaces.calculation(operation, [interfaces.numeric(arguments[0])])
            }
            interface.getter("value") { .object(try mathState($0, operation).operands[0]) }
        }
        let clamp = install(.clamp, inheriting: .math, length: 3) { interfaces, arguments in
            try interfaces.calculation(.clamp, arguments.prefix(3).map(interfaces.numeric))
        }
        for (index, name) in ["lower", "value", "upper"].enumerated() {
            clamp.getter(name) { .object(try mathState($0, .clamp).operands[index]) }
        }
    }

    /// CSS Typed OM 1 §4.3.5. The functions of the `CSS` namespace that create numbers.
    func installFactories(on namespace: JSObject) {
        let names = [
            "number", "percent", "cap", "ch", "em", "ex", "ic", "lh", "rcap", "rch", "rem", "rex", "ric",
            "rlh", "vw", "vh", "vi", "vb", "vmin", "vmax", "svw", "svh", "svi", "svb", "svmin", "svmax",
            "lvw",
            "lvh", "lvi", "lvb", "lvmin", "lvmax", "dvw", "dvh", "dvi", "dvb", "dvmin", "dvmax", "cqw", "cqh",
            "cqi", "cqb", "cqmin", "cqmax", "cm", "mm", "Q", "in", "pt", "pc", "px", "deg", "grad", "rad",
            "turn", "s", "ms", "Hz", "kHz", "dpi", "dpcm", "dppx", "fr",
        ]
        for name in names {
            let unit = name.asciiLowercased
            namespace[name] = .object(
                context.makeHostFunction(name, length: 1) { [weak self] arguments in
                    guard let self else { throw JSError.host("Context closed") }
                    guard let value = arguments.first else { throw JSError.type("Missing number") }
                    return .object(make(.unit(try double(value), unit)))
                }
            )
        }
    }

    // MARK: Unparsed values

    private func installUnparsedValues() {
        let unparsed = install(.unparsed, inheriting: .styleValue, length: 1) { interfaces, arguments in
            var items: [JSValue] = []
            guard
                try interfaces.context.forEachIterable(
                    arguments[0],
                    { items.append(try interfaces.unparsedSegment($0)) }
                )
            else { throw JSError.type("Expected a sequence of segments") }
            return UnparsedStyleValue(items)
        }
        unparsed.getter("length") {
            let state: UnparsedStyleValue = try Self.state($0, .unparsed)
            return .number(Double(state.items.count))
        }
        context.installValueIterable(on: unparsed.prototype)

        let variable = install(.variable, length: 1) { interfaces, arguments in
            let name = try interfaces.customProperty(arguments[0])
            switch arguments.dropFirst().first ?? .undefined {
            case .undefined, .null: return VariableReferenceState(name, fallback: nil)
            case .object(let object) where object.hostState is UnparsedStyleValue:
                return VariableReferenceState(name, fallback: object)
            default: throw JSError.type("Expected a CSSUnparsedValue")
            }
        }
        variable.accessor(
            "variable",
            get: {
                let state: VariableReferenceState = try Self.state($0, .variable)
                return .string(state.variable)
            },
            set: { [weak self] receiver, value in
                let state: VariableReferenceState = try Self.state(receiver, .variable)
                if let self { state.variable = try customProperty(value) }
            }
        )
        variable.getter("fallback") {
            let state: VariableReferenceState = try Self.state($0, .variable)
            return state.fallback.map(JSValue.object) ?? .null
        }
    }

    private func customProperty(_ value: JSValue) throws -> String {
        let name = try context.string(value)
        guard name.hasPrefix("--"), CSSTypedValue.isProperty(name) else {
            throw JSError.type("Expected the name of a custom property")
        }
        return name
    }
}
