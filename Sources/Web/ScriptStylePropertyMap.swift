import CSS
import DOM
import JavaScript

/// CSS Typed OM 1 §3. The declarations of a rule or element, or the computed values of an element.
final class StylePropertyMapState {
    enum Source {
        case specified(StyleDeclarationBinding)
        case computed(ComputedStyleReader)
    }

    private let source: Source

    init(_ source: Source) { self.source = source }

    static func from(_ receiver: JSValue) throws -> StylePropertyMapState {
        guard case .object(let object) = receiver, let state = object.hostState as? StylePropertyMapState
        else { throw JSError.type("Expected a StylePropertyMapReadOnly") }
        return state
    }

    static func writable(_ receiver: JSValue) throws -> StyleDeclarationBinding {
        guard case .specified(let binding) = try from(receiver).source else {
            throw JSError.type("Expected a StylePropertyMap")
        }
        return binding
    }

    /// The canonical name of a property. Throws for an unknown one.
    static func property(_ name: String) throws -> String {
        let property = canonicalCSSProperty(name)
        guard CSSTypedValue.isProperty(property) else { throw JSError.type("Unknown CSS property \(name)") }
        return property
    }

    /// The property that the first argument names.
    static func property(in arguments: [JSValue], _ context: JSContext) throws -> String {
        guard let name = arguments.first else { throw JSError.type("Missing property name") }
        return try property(context.string(name))
    }

    /// The properties in the order of iteration: standard ones, then prefixed and custom ones.
    func names(in declarations: CSSStyleDeclaration?) -> [String] {
        let names: [String]
        switch source {
        case .specified: names = declarations?.longhands.propertyNames ?? []
        case .computed(let reader):
            names = Set(reader.names().map(canonicalCSSProperty)).filter {
                !StyleSheet.isShorthand($0) && !reader.value($0).isEmpty
            }
        }
        func rank(_ name: String) -> Int { name.hasPrefix("--") ? 2 : name.hasPrefix("-") ? 1 : 0 }
        return names.sorted {
            rank($0) == rank($1)
                ? $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) : rank($0) < rank($1)
        }
    }

    /// The current declarations. A computed map has none.
    func declarations() -> CSSStyleDeclaration? {
        guard case .specified(let binding) = source else { return nil }
        return binding.read()
    }

    /// The typed items of a property, which are none if it is not declared.
    func values(for property: String, in declarations: CSSStyleDeclaration?) -> [CSSTypedValue] {
        switch source {
        case .specified:
            guard let declarations else { return [] }
            // A later shorthand replaces the value of an earlier longhand.
            var text = StyleSheet.isShorthand(property) ? "" : declarations.longhands.value(for: property)
            if text.isEmpty { text = declarations.value(for: property) }
            return text.isEmpty ? [] : CSSTypedValue.reify(text, for: property)
        case .computed(let reader):
            let text = reader.value(property)
            return text.isEmpty
                ? []
                : CSSTypedValue.reify(text, for: property).map {
                    $0.computed(for: property, pixels: reader.pixels)
                }
        }
    }
}

private enum StyleValueArgument {
    case value(StyleValueState)
    case text(String)
}

extension ScriptBridge {
    /// `prototype` is the interface that also changes the declarations.
    func installStylePropertyMaps(staged: Bool = false) -> (readOnly: JSObject, prototype: JSObject) {
        let context = self.context
        let configureReadOnly: (JSHostInterface) -> Void = { interface in
            for name in ["get", "getAll", "has"] {
                interface.method(name, length: 1) { [weak self] receiver, arguments in
                    let state = try StylePropertyMapState.from(receiver)
                    guard let self else { return .undefined }
                    let property = try StylePropertyMapState.property(in: arguments, context)
                    let values = state.values(for: property, in: state.declarations())
                    switch name {
                    case "has": return .boolean(!values.isEmpty)
                    case "get":
                        return values.first.map { .object(self.typedOM.make($0, property: property)) }
                            ?? .undefined
                    default: return try typedArray(values, property: property)
                    }
                }
            }
            interface.getter("size") {
                let state = try StylePropertyMapState.from($0)
                return .number(Double(state.names(in: state.declarations()).count))
            }
            context.installPairIteration(
                "StylePropertyMap",
                on: interface,
                require: StylePropertyMapState.from,
                snapshot: { state in
                    let declarations = state.declarations()?.longhands
                    return (names: state.names(in: declarations), declarations: declarations)
                }
            ) { [weak self] state, snapshot, index in
                let names = snapshot.names
                guard let self, names.indices.contains(index) else { return nil }
                let values = state.values(for: names[index], in: snapshot.declarations)
                guard let list = try? typedArray(values, property: names[index]) else { return nil }
                return (names[index], list)
            }
        }
        let readOnly =
            staged
            ? context.makeLazyHostInterface("StylePropertyMapReadOnly", configure: configureReadOnly)
            : context.installHostInterface("StylePropertyMapReadOnly", configure: configureReadOnly)
        let configureWritable: (JSHostInterface) -> Void = { interface in
            for name in ["set", "append"] {
                interface.method(name, length: 1) { [weak self] receiver, arguments in
                    let binding = try StylePropertyMapState.writable(receiver)
                    guard let self else { return .undefined }
                    guard let first = arguments.first else { throw JSError.type("Missing property name") }
                    // Web IDL converts every argument first. That can run scripts that change the
                    // declarations.
                    let propertyName = try context.string(first)
                    let values = try arguments.dropFirst().map(styleValue)
                    let property = try StylePropertyMapState.property(propertyName)
                    let current = binding.read()
                    let text = try declaration(
                        values,
                        for: property,
                        appendingTo: name == "set" ? nil : current
                    )
                    guard let value = StyleSheet.propertyValue(text, for: property, in: binding.kind) else {
                        throw JSError.type("Invalid value for \(property)")
                    }
                    // A later shorthand must not override the new value, so the declaration moves to the end.
                    binding.write(
                        current.removing(property: property)
                            .setting(property: property, value: value, important: false)
                    )
                    return .undefined
                }
            }
            interface.method("delete", length: 1) { [weak self] receiver, arguments in
                let binding = try StylePropertyMapState.writable(receiver)
                guard let self else { return .undefined }
                let property = try StylePropertyMapState.property(in: arguments, context)
                let current = binding.read()
                if current.propertyNames.contains(property) {
                    binding.write(current.removing(property: property))
                } else if current.longhands.propertyNames.contains(property) {
                    binding.write(current.longhands.removing(property: property))
                }
                return .undefined
            }
            interface.method("clear", length: 0) { receiver, _ in
                let binding = try StylePropertyMapState.writable(receiver)
                if !binding.read().propertyNames.isEmpty { binding.replace(with: "") }
                return .undefined
            }
        }
        let writable =
            staged
            ? context.makeLazyHostInterface(
                "StylePropertyMap",
                inheriting: readOnly,
                configure: configureWritable
            )
            : context.installHostInterface(
                "StylePropertyMap",
                inheriting: readOnly,
                configure: configureWritable
            )
        return (readOnly, writable)
    }

    private func typedArray(_ values: [CSSTypedValue], property: String) throws -> JSValue {
        try context.makeArray(values.map { .object(typedOM.make($0, property: property)) })
    }

    /// Web IDL `(CSSStyleValue or USVString)`. Nothing after this conversion runs scripts.
    private func styleValue(_ value: JSValue) throws -> StyleValueArgument {
        if case .object(let object) = value, let state = object.hostState as? StyleValueState {
            return .value(state)
        }
        return .text(try context.string(value))
    }

    /// CSS Typed OM 1 §3.2. The text of a declaration with these values.
    private func declaration(
        _ values: [StyleValueArgument],
        for property: String,
        appendingTo current: CSSStyleDeclaration?
    ) throws -> String {
        guard !values.isEmpty else { throw JSError.type("Missing value for \(property)") }
        let isList = CSSTypedValue.isList(property)
        guard isList || (values.count == 1 && current == nil) else {
            throw JSError.type("\(property) is not a list")
        }
        var texts: [String] = []
        if let current {
            let text = current.value(for: property)
            if !text.isEmpty {
                if case .unparsed? = CSSTypedValue.reify(text, for: property).first {
                    throw JSError.type("Cannot append to a value with variables")
                }
                texts.append(text)
            }
        }
        for value in values {
            switch value {
            case .text(let text): texts.append(text)
            case .value(is UnparsedStyleValue) where values.count > 1 || current != nil:
                throw JSError.type("An unparsed value must be the only one")
            case .value(let state): texts.append(try self.text(of: state, for: property))
            }
        }
        return texts.joined(separator: ", ")
    }

    private func text(of value: StyleValueState, for property: String) throws -> String {
        switch value {
        case let value as OpaqueStyleValue where value.property != property:
            throw JSError.type("The value belongs to \(value.property)")
        case is TransformStyleValue where property != "transform":
            throw JSError.type("\(property) does not accept a transform")
        case is PositionStyleValue
        where !property.hasPrefix("--") && !TypedOMInterfaces.isPositionProperty(property):
            throw JSError.type("\(property) does not accept a position")
        case is ColorStyleValue
        where !property.hasPrefix("--") && !TypedOMInterfaces.isColorProperty(property):
            throw JSError.type("\(property) does not accept a color")
        case let value as NumericStyleValue:
            guard let number = CSSTypedValue.adapted(try value.number(context), to: property) else {
                throw JSError.type("\(property) does not accept the number")
            }
            return try context.text(of: number.textGraph)
        default: return try value.text(context)
        }
    }

    func makeStylePropertyMap(_ source: StylePropertyMapState.Source) -> JSObject {
        let prototypes = stylePropertyMaps
        let object: JSObject
        switch source {
        case .specified: object = context.makeHostObject(prototype: prototypes.prototype)
        case .computed: object = context.makeHostObject(prototype: prototypes.readOnly)
        }
        object.hostState = StylePropertyMapState(source)
        return object
    }

    /// A map of the declarations that `binding` reads, which stays the same object.
    func installStylePropertyMap(
        _ name: String,
        on interface: JSHostInterface,
        binding: @escaping (JSValue) throws -> StyleDeclarationBinding
    ) {
        let cache = JSHostSlot(name)
        interface.getter(name) { [weak self] receiver in
            let declarations = try binding(receiver)
            guard let self, case .object(let object) = receiver else { return .undefined }
            if let map = cache[object] { return map }
            let map = JSValue.object(makeStylePropertyMap(.specified(declarations)))
            cache[object] = map
            return map
        }
    }

    /// CSS Typed OM 1 §3.1.
    func installComputedStyleMap(on interface: JSHostInterface) {
        let cache = JSHostSlot("computedStyleMap")
        interface.method("computedStyleMap", length: 0) { [weak self] receiver, _ in
            guard let self, case .object(let object) = receiver else {
                throw JSError.type("Expected an Element")
            }
            let node = try wrappedElement(from: receiver)
            if let map = cache[object] { return map }
            let map = JSValue.object(makeStylePropertyMap(.computed(computedValues(of: node))))
            cache[object] = map
            return map
        }
    }
}
