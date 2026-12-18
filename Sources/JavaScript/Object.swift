import Foundation

struct JSAccessor {
    let getter: () -> JSValue
    let setter: ((JSValue) -> Void)?
}

struct JSProperty {
    enum Slot {
        case data(JSValue)
        case accessor(getter: JSObject?, setter: JSObject?)
        /// A property backed by the embedding application.
        case host(JSAccessor)
    }

    var slot: Slot
    /// Only meaningful for data properties.
    var writable = true
    var enumerable = true
    var configurable = true
    /// Creation order within the owning object.
    var sequence = 0

    static func hidden(_ value: JSValue) -> JSProperty {
        JSProperty(slot: .data(value), enumerable: false)
    }

    static func constant(_ value: JSValue) -> JSProperty {
        JSProperty(slot: .data(value), writable: false, enumerable: false, configurable: false)
    }

    var isAccessor: Bool {
        if case .accessor = slot { return true }
        return false
    }

    var isPlainData: Bool {
        if case .data = slot { return writable && enumerable && configurable }
        return false
    }
}

enum JSIntegerIndexedKey {
    case index(Int)
    case invalid
}

/// A unique Symbol value. Symbols use identity semantics.
public final class JSSymbol: Hashable, CustomStringConvertible {
    /// The `[[Description]]` of the symbol.
    let label: String?

    init(_ label: String?) { self.label = label }

    public var description: String { "Symbol(\(label ?? ""))" }

    public static func == (left: JSSymbol, right: JSSymbol) -> Bool { left === right }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// A private name. Each evaluation of a class body creates its own.
final class JSPrivateName: Hashable {
    let name: String

    init(_ name: String) { self.name = name }

    static func == (left: JSPrivateName, right: JSPrivateName) -> Bool { left === right }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// The elements a class constructor installs on each instance.
final class JSClassElements {
    enum FieldKey {
        case property(JSPropertyKey)
        case `private`(JSPrivateName)
    }

    var privateMethods: [(JSPrivateName, JSProperty)] = []
    var fields: [Field] = []

    struct Field {
        let key: FieldKey
        let initializer: JSObject?
        /// The initializer is an anonymous function, which takes the name of a computed key.
        let namesFunction: Bool
    }
}

/// A property key: a string or a symbol.
enum JSPropertyKey: Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
    case string(JSString)
    case symbol(JSSymbol)

    static func string(_ name: String) -> Self { .string(JSString(name)) }

    init(stringLiteral value: String) { self = .string(value) }

    var description: String {
        switch self {
        case .string(let name): name.text
        case .symbol(let symbol): symbol.description
        }
    }

    /// The key as a JavaScript value.
    var value: JSValue {
        switch self {
        case .string(let name): .string(name)
        case .symbol(let symbol): .symbol(symbol)
        }
    }

    /// The name a function takes from this key.
    var functionName: String {
        switch self {
        case .string(let name): name.text
        case .symbol(let symbol): symbol.label.map { "[\($0)]" } ?? ""
        }
    }
}

typealias JSBuiltinBody = (JSInterpreter, JSValue, [JSValue], JSObject?) throws -> JSValue

enum JSCallable {
    /// A function defined through the public host API. It receives no `this` value.
    case native(([JSValue]) throws -> JSValue)
    case host(String)
    /// An intrinsic. The last closure argument is the constructor that `new` was applied to.
    case builtin(JSBuiltinBody, constructs: Bool, initialName: String)
    case user(JSFunctionNode, JSScope)
    case bound(target: JSObject, thisValue: JSValue, arguments: [JSValue])
    /// A proxy whose target is callable. `constructs` records whether the target is a constructor.
    case proxy(constructs: Bool)
}

/// A JavaScript object shared by object, array and function values.
public final class JSObject: CustomStringConvertible {
    enum Kind {
        case ordinary
        case array
        case function
        case error
        case boolean
        case number
        case bigInt
        case string
        case arguments
        case symbol
        case date
        case promise
        case regExp
        case arrayBuffer
        case typedArray
        case dataView
    }

    var kind: Kind
    /// Assigned by native constructors. A script can change both the prototype
    /// and the name of an error without changing its original class.
    enum NativeError: String {
        case syntax = "SyntaxError"
        case reference = "ReferenceError"
        case type = "TypeError"
        case range = "RangeError"
        case eval = "EvalError"
        case uri = "URIError"
        case aggregate = "AggregateError"
        case suppressed = "SuppressedError"
    }
    var nativeError: NativeError?
    var realm: JSRealm?
    var prototype: JSObject?
    private var hostProperties: HostProperties?
    /// Internal data for a native wrapper, independent of its mutable JavaScript prototype.
    package var hostState: AnyObject?

    private final class HostProperties {
        let keys: () -> [String]
        let value: (String) -> JSValue?
        let writable: Bool
        let operations: HostOperations?

        init(
            keys: @escaping () -> [String],
            value: @escaping (String) -> JSValue?,
            writable: Bool,
            operations: HostOperations? = nil
        ) {
            self.keys = keys
            self.value = value
            self.writable = writable
            self.operations = operations
        }
    }

    enum HostOperations {
        case named(set: (String, JSValue) throws -> Void, remove: (String) -> Void)
        case indexed(((Int, JSValue) throws -> Void)?)

        func setter(for key: JSPropertyKey) -> ((JSValue) throws -> Void)? {
            guard case .string(let name) = key else { return nil }
            switch self {
            case .named(let set, _): return { try set(name.text, $0) }
            case .indexed(let set):
                guard let set, let index = JSObject.arrayIndex(name) else { return nil }
                return { try set(index, $0) }
            }
        }
    }

    var hostOperations: HostOperations? { hostProperties?.operations }

    /// Objects created by the host inherit from the intrinsic prototype of the context that reads them.
    var usesIntrinsicPrototype = false
    var extensible = true
    var storage: [JSString: JSProperty] = [:]
    /// Properties keyed by symbols. They share the creation sequence of `storage`.
    var symbolStorage: [JSSymbol: JSProperty] = [:]
    /// Private fields, methods and accessors. Methods are data properties that are not writable.
    var privateElements: [JSPrivateName: JSProperty] = [:]
    /// The time value of a `Date`.
    var dateValue: Double?
    /// The internal slots of Intl formatters.
    var numberFormat: JSNumberFormatState?
    var dateTimeFormat: JSDateTimeFormatState?
    var regExp: JSRegExpState?
    var regExpIteration: JSRegExpIteration?
    /// Owned bytes and detachment state for an ArrayBuffer object.
    var arrayBuffer: JSArrayBuffer?
    /// The backing range for an integer-indexed typed array.
    var typedArray: JSTypedArray?
    /// The backing range for a DataView.
    var dataView: JSDataView?
    /// Set on a class constructor that has fields or private methods.
    var classElements: JSClassElements?
    private var nextSequence = 0
    /// The dense prefix of an array. Indexes past it live in `storage`.
    var elements: [JSValue] = []
    var arrayLength = 0
    var lengthWritable = true
    /// The `[[BooleanData]]`, `[[NumberData]]` or `[[StringData]]` of a wrapper object.
    var primitive: JSValue?
    var callable: JSCallable?
    /// The script values a builtin function works with. Its closure reaches them through this
    /// record, which the cycle pass can enumerate, and holds no strong reference of its own.
    var captures: (any JSReferenceHolder)?
    /// The `[[HomeObject]]` of a method, where its `super` references start their lookup.
    var homeObject: JSObject?
    /// The function environment whose parameters a non-strict arguments object mirrors.
    var parameterScope: JSScope?
    /// Maps an index key of a non-strict arguments object to the parameter it mirrors.
    var mappedParameters: [JSString: String] = [:]
    /// The internal slots of an Array Iterator or String Iterator.
    var iteration: JSIterationState?
    /// The internal slots of a synchronous generator iterator.
    var generator: JSGeneratorExecution?
    /// The `[[MapData]]` or `[[SetData]]` of a Map or Set.
    var collection: JSCollection?
    var weakCollection: JSWeakCollection?
    var weakCollectionIsSet = false
    /// The internal slots of an ECMAScript Promise.
    var promise: JSPromise?
    /// Set for a proxy exotic object, which stores no properties of its own.
    var proxy: JSProxy?

    deinit {
        // Releasing a long chain of objects must not recurse once per link. See `JSRelease`.
        if let remains = Remains(taking: self) { JSRelease.discard(consume remains) }
    }

    /// Creates a plain JavaScript object for values exposed by the host.
    public init() {
        self.kind = .ordinary
        self.usesIntrinsicPrototype = true
    }

    package convenience init(prototype: JSObject?) {
        self.init(prototype: prototype, kind: .ordinary)
    }

    init(prototype: JSObject?, kind: Kind) {
        self.kind = kind
        self.prototype = prototype
    }

    init(hostFunction body: @escaping ([JSValue]) throws -> JSValue) {
        self.kind = .function
        self.usesIntrinsicPrototype = true
        self.callable = .native(body)
    }

    /// Gets or sets an own property. Array indexes and `length` are supported for arrays.
    public subscript(property: String) -> JSValue? {
        get {
            switch ownProperty(property)?.slot {
            case .data(let value): return value
            case .host(let accessor): return accessor.getter()
            default: return nil
            }
        }
        set {
            if case .host(let accessor) = storage[property]?.slot {
                accessor.setter?(newValue ?? .undefined)
            } else {
                if let newValue { realm?.adopt(newValue) }
                defineOwn(property, JSProperty(slot: .data(newValue ?? .undefined)))
            }
        }
    }

    /// Supplies properties whose names can change between script reads.
    /// Explicitly defined properties take precedence over these virtual entries.
    /// Indexed hosts reserve numeric keys even when they have no index setter.
    package func defineLiveProperties(
        writable: Bool = false,
        indexed: Bool = false,
        setIndex: ((Int, JSValue) throws -> Void)? = nil,
        keys: @escaping () -> [String],
        value: @escaping (String) -> JSValue?
    ) {
        hostProperties = HostProperties(
            keys: keys,
            value: value,
            writable: writable,
            operations: indexed || setIndex != nil ? .indexed(setIndex) : nil
        )
    }

    /// Test for an inherited ordinary property without invoking getters,
    /// host callbacks or proxy traps. Stored prototype links are acyclic up
    /// to the first proxy.
    package func inheritsStoredProperty(_ name: String) -> Bool {
        var current = prototype
        while let holder = current, holder.proxy == nil {
            if holder.storage[name] != nil { return true }
            current = holder.prototype
        }
        return false
    }

    /// String keys are managed by the host, including assignments to new names.
    /// Symbols retain ordinary property semantics.
    package func defineNamedProperties(
        keys: @escaping () -> [String],
        value: @escaping (String) -> JSValue?,
        set: @escaping (String, JSValue) throws -> Void,
        remove: @escaping (String) -> Void
    ) {
        hostProperties = HostProperties(
            keys: keys,
            value: value,
            writable: true,
            operations: .named(set: set, remove: remove)
        )
    }

    /// Defines a synchronously evaluated host property. The getter and setter
    /// execute on the same thread as JavaScript evaluation.
    public func defineAccessor(
        _ property: String,
        getter: @escaping () -> JSValue,
        setter: ((JSValue) -> Void)? = nil
    ) {
        defineOwn(property, JSProperty(slot: .host(JSAccessor(getter: getter, setter: setter))))
    }

    package func defineConstant(_ name: String, value: JSValue) {
        defineOwn(name, JSProperty(slot: .data(value), writable: false, configurable: false))
    }

    /// Use callable accessors so lookup and descriptor reflection agree.
    package func defineThrowingAccessor(
        _ property: String,
        getter: @escaping () throws -> JSValue,
        setter: ((JSValue) throws -> Void)? = nil
    ) {
        let get = JSObject(hostFunction: { _ in try getter() })
        realm?.register(get)
        let set = setter.map { setter in
            let function = JSObject(hostFunction: { arguments in
                try setter(arguments.first ?? .undefined)
                return .undefined
            })
            realm?.register(function)
            return function
        }
        defineOwn(property, JSProperty(slot: .accessor(getter: get, setter: set)))
    }

    /// Defines a callable host function on this object.
    public func defineHostFunction(
        _ property: String,
        body: @escaping ([JSValue]) throws -> JSValue
    ) {
        let function = JSObject(hostFunction: body)
        realm?.register(function)
        defineOwn(property, JSProperty(slot: .data(.object(function))))
    }

    public var description: String {
        if kind == .array {
            return "[" + elements.map(JSObject.safeElementDescription).joined(separator: ",") + "]"
        }
        return "[object Object]"
    }

    private static func safeElementDescription(_ value: JSValue) -> String {
        switch value {
        case .object: return "[object Object]"
        default: return value.description
        }
    }

    // MARK: Own properties

    /// Returns the index for a canonical array index string below 2^32 - 1.
    static func arrayIndex(_ key: JSString) -> Int? {
        key.isWellFormed ? arrayIndex(key.text) : nil
    }

    package static func arrayIndex(_ key: String) -> Int? {
        let utf8 = key.utf8
        guard let first = utf8.first, first >= 48, first <= 57, utf8.count <= 10 else { return nil }
        if first == 48 { return utf8.count == 1 ? 0 : nil }
        var value = 0
        for byte in utf8 {
            guard byte >= 48, byte <= 57 else { return nil }
            value = value * 10 + Int(byte - 48)
        }
        return value < 4_294_967_295 ? value : nil
    }

    /// `CanonicalNumericIndexString` for integer-indexed exotic objects. A canonical numeric
    /// spelling that is not a non-negative integral index must not fall through to the prototype.
    static func integerIndexedKey(_ key: JSString) -> JSIntegerIndexedKey? {
        key.isWellFormed ? integerIndexedKey(key.text) : nil
    }

    static func integerIndexedKey(_ key: String) -> JSIntegerIndexedKey? {
        if let index = arrayIndex(key) { return .index(index) }
        if key == "-0" { return .invalid }
        let number = JSNumber.parse(key)
        guard JSNumber.string(from: number) == key else { return nil }
        guard number.isFinite, number >= 0, number.rounded(.towardZero) == number,
            let index = Int(exactly: number)
        else { return .invalid }
        return .index(index)
    }

    func ownProperty(_ key: String) -> JSProperty? {
        ownProperty(JSString(key))
    }

    private func ownProperty(_ key: JSString) -> JSProperty? {
        switch kind {
        case .array:
            if let index = JSObject.arrayIndex(key) {
                if index < elements.count { return JSProperty(slot: .data(elements[index])) }
            } else if key == "length" {
                return JSProperty(
                    slot: .data(.number(Double(arrayLength))),
                    writable: lengthWritable,
                    enumerable: false,
                    configurable: false
                )
            }
        case .string:
            guard case .string(let text) = primitive else { break }
            if key == "length" { return .constant(.number(Double(text.length))) }
            if let index = JSObject.arrayIndex(key), let unit = text.character(at: index) {
                return JSProperty(slot: .data(.string(unit)), writable: false, configurable: false)
            }
        case .arguments:
            guard let name = mappedParameters[key], let binding = parameterScope?.bindings[name],
                var property = storage[key]
            else { break }
            property.slot = .data(binding.value)
            return property
        case .typedArray:
            guard case .index(let index)? = JSObject.integerIndexedKey(key), let view = typedArray,
                !view.isDetached, index < view.length, let value = try? view.element(at: index)
            else { break }
            return JSProperty(slot: .data(value))
        default: break
        }
        if let stored = storage[key] { return stored }
        guard let hostProperties, key.isWellFormed, let value = hostProperties.value(key.text) else {
            return nil
        }
        realm?.adopt(value)
        if case .indexed(let set) = hostProperties.operations {
            let index = Self.arrayIndex(key) != nil
            return JSProperty(slot: .data(value), writable: index && set != nil, enumerable: index)
        }
        return JSProperty(
            slot: .data(value),
            writable: hostProperties.writable,
            enumerable: hostProperties.operations != nil
                || (!hostProperties.writable && Self.arrayIndex(key) != nil)
        )
    }

    func ownProperty(_ key: JSPropertyKey) -> JSProperty? {
        switch key {
        case .string(let name): ownProperty(name)
        case .symbol(let symbol): symbolStorage[symbol]
        }
    }

    func defineOwn(_ key: JSPropertyKey, _ property: JSProperty) {
        switch key {
        case .string(let name): defineOwn(name, property)
        case .symbol(let symbol):
            var stored = property
            if let existing = symbolStorage[symbol] {
                stored.sequence = existing.sequence
            } else {
                stored.sequence = nextSequence
                nextSequence += 1
            }
            symbolStorage[symbol] = stored
        }
    }

    func removeOwn(_ key: JSPropertyKey) {
        switch key {
        case .string(let name): removeOwn(name)
        case .symbol(let symbol): symbolStorage[symbol] = nil
        }
    }

    /// Own symbol keys in creation order.
    func ownSymbols() -> [JSSymbol] {
        symbolStorage.sorted { $0.value.sequence < $1.value.sequence }.map(\.key)
    }

    /// Every own key in specification order: indexes, names, then symbols.
    func allOwnKeys() -> [JSPropertyKey] {
        ownStringKeys().map(JSPropertyKey.string) + ownSymbols().map(JSPropertyKey.symbol)
    }

    /// Creates or replaces an own property without applying any validation.
    func defineOwn(_ key: String, _ property: JSProperty) {
        defineOwn(JSString(key), property)
    }

    private func defineOwn(_ key: JSString, _ property: JSProperty) {
        if kind == .array, let index = JSObject.arrayIndex(key) {
            if index < elements.count {
                if property.isPlainData, case .data(let value) = property.slot {
                    elements[index] = value
                    return
                }
                sparsify(from: index)
            } else if index == elements.count, property.isPlainData, case .data(let value) = property.slot,
                storage.isEmpty || storage[key] == nil
            {
                elements.append(value)
                arrayLength = max(arrayLength, index + 1)
                return
            }
            arrayLength = max(arrayLength, index + 1)
        }
        var stored = property
        if let existing = storage[key] {
            stored.sequence = existing.sequence
        } else {
            stored.sequence = nextSequence
            nextSequence += 1
        }
        storage[key] = stored
        if let name = mappedParameters[key] {
            if case .data(let value) = property.slot { parameterScope?.bindings[name]?.value = value }
            if property.isAccessor || !property.writable { mappedParameters[key] = nil }
        }
    }

    func removeOwn(_ key: String) {
        removeOwn(JSString(key))
    }

    private func removeOwn(_ key: JSString) {
        if kind == .array, let index = JSObject.arrayIndex(key), index < elements.count {
            sparsify(from: index + 1)
            elements.removeLast()
            return
        }
        storage[key] = nil
        mappedParameters[key] = nil
    }

    /// Moves dense elements from `index` onwards into keyed storage.
    func sparsify(from index: Int) {
        guard index < elements.count else { return }
        for position in index..<elements.count {
            storage[String(position)] = JSProperty(slot: .data(elements[position]), sequence: nextSequence)
            nextSequence += 1
        }
        elements.removeSubrange(index...)
    }

    /// Sets the length of an array. Returns false when a non-configurable element stops the truncation.
    func setArrayLength(_ length: Int) -> Bool {
        guard length < arrayLength else {
            arrayLength = length
            return true
        }
        if length < elements.count { elements.removeSubrange(length...) }
        var blocked = -1
        for (key, property) in storage {
            guard let index = JSObject.arrayIndex(key.text), index >= length else { continue }
            if property.configurable { storage[key] = nil } else { blocked = max(blocked, index) }
        }
        arrayLength = max(length, blocked + 1)
        return blocked < 0
    }

    /// Own property keys in specification order: indexes ascending, then names in creation order.
    func ownKeys() -> [String] { ownStringKeys().map(\.text) }

    func ownStringKeys() -> [JSString] {
        var indexes: [Int] = []
        var names: [(Int, JSString)] = []
        for (key, property) in storage {
            if let index = JSObject.arrayIndex(key) {
                indexes.append(index)
            } else {
                names.append((property.sequence, key))
            }
        }
        indexes.sort()
        names.sort { $0.0 < $1.0 }
        var result: [JSString] = []
        if kind == .string, case .string(let text) = primitive {
            result.append(contentsOf: (0..<text.length).map { JSString(String($0)) })
        }
        if kind == .typedArray, let view = typedArray, !view.isDetached {
            result.append(contentsOf: (0..<view.length).map { JSString(String($0)) })
        }
        result.append(contentsOf: (0..<elements.count).map { JSString(String($0)) })
        if let hostProperties {
            result.append(
                contentsOf: hostProperties.keys().filter { storage[$0] == nil }.map { JSString($0) }
            )
        }
        result.append(contentsOf: indexes.map { JSString(String($0)) })
        if kind == .array || kind == .string { result.append("length") }
        result.append(contentsOf: names.map(\.1))
        return result
    }

    /// Drops every reference this object holds so that reference cycles in its graph can be freed.
    package func releaseReferences() {
        hostProperties = nil
        hostState = nil
        storage = [:]
        symbolStorage = [:]
        privateElements = [:]
        classElements = nil
        elements = []
        prototype = nil
        callable = nil
        captures = nil
        homeObject = nil
        primitive = nil
        parameterScope = nil
        iteration = nil
        generator = nil
        regExpIteration = nil
        arrayBuffer = nil
        typedArray = nil
        dataView = nil
        collection?.removeAll()
        collection = nil
        weakCollection?.removeAll()
        weakCollection = nil
        numberFormat = nil
        dateTimeFormat?.releaseReferences()
        dateTimeFormat = nil
        promise?.releaseReferences()
        promise = nil
        proxy = nil
        mappedParameters = [:]
    }
}

/// An environment record.
final class JSScope {
    struct Binding {
        var value: JSValue
        var initialized = true
        var mutable = true
        /// Assigning to an immutable binding throws only in strict code when this is false.
        var throwsOnAssignment = true
        /// Set for `let` and `const` bindings, which a `var` declared by `eval` must not redeclare.
        var lexical = false
        /// Set for bindings created by non-strict `eval`, which `delete` removes.
        var deletable = false
        /// An import resolves through the exporting module's environment on every read.
        var imported: (scope: JSScope, name: String)?
    }

    var parent: JSScope?
    var bindings: [JSString: Binding] = [:]
    var resources: [JSDisposableResource] = []
    /// The binding object of an object environment record: the global object or a `with` target.
    var object: JSObject?
    var isWith = false
    /// `var` declarations are hoisted to the nearest scope that has this set.
    var isVarScope = false
    /// Set for the scope of a `catch` parameter, which a `var` declared by `eval` may redeclare.
    var isCatchParameter = false
    /// The `this` value of a function or script. Arrow functions and blocks leave it unset.
    var thisValue: JSValue?
    /// The host-created object exposed by `import.meta` in a module scope.
    var importMeta: JSObject?
    /// The script or module record that dynamic import expressions report to their host.
    var dynamicImportReferrer: JSDynamicImportReferrer?
    /// The function this scope was created to call. Arrow functions and blocks leave it unset.
    var function: JSObject?
    /// The `new.target` of the call.
    var newTarget: JSObject?
    /// Set for a derived constructor, whose `this` is unavailable until `super` returns.
    var awaitsSuper = false
    /// The private names of a class body, set on the scope of its class definition.
    var privateNames: [JSString: JSPrivateName]?

    init(parent: JSScope?) { self.parent = parent }

    deinit {
        // A chain of closures nests scopes as deeply as objects. See `JSRelease`.
        if let remains = Remains(taking: self) { JSRelease.discard(consume remains) }
    }

    func declare(_ name: String, _ value: JSValue) { bindings[name] = Binding(value: value) }

    func releaseReferences() {
        bindings = [:]
        resources = []
        parent = nil
        object = nil
        thisValue = nil
        importMeta = nil
        dynamicImportReferrer = nil
        function = nil
        newTarget = nil
    }
}

/// UTF-16 views of string values. The engine stores Swift strings, so lone surrogates are not preserved.
enum JSText {
    static func precedes(_ left: String, _ right: String) -> Bool {
        left.utf16.lexicographicallyPrecedes(right.utf16)
    }
}

extension JSObject {
    /// The references an object holds to other script values, and to the records that hold more.
    /// A record moves whole: destroying it inside the drain loop releases its contents at the
    /// same constant depth.
    struct Remains {
        var storage: [JSString: JSProperty] = [:]
        var symbolStorage: [JSSymbol: JSProperty] = [:]
        var privateElements: [JSPrivateName: JSProperty] = [:]
        var elements: [JSValue] = []
        private var hostProperties: HostProperties?
        var prototype: JSObject?
        var homeObject: JSObject?
        var primitive: JSValue?
        var callable: JSCallable?
        var parameterScope: JSScope?
        var hostState: AnyObject?
        var captures: (any JSReferenceHolder)?
        var classElements: JSClassElements?
        var iteration: JSIterationState?
        var generator: JSGeneratorExecution?
        var regExpIteration: JSRegExpIteration?
        var numberFormat: JSNumberFormatState?
        var dateTimeFormat: JSDateTimeFormatState?
        var arrayBuffer: JSArrayBuffer?
        var typedArray: JSTypedArray?
        var dataView: JSDataView?
        var collection: JSCollection?
        var weakCollection: JSWeakCollection?
        var promise: JSPromise?
        var proxy: JSProxy?

        /// Takes the references out of `object`. Returns nil for an object that holds none.
        init?(taking object: JSObject) {
            guard
                !object.storage.isEmpty || !object.symbolStorage.isEmpty
                    || !object.privateElements.isEmpty || !object.elements.isEmpty
                    || object.prototype != nil || object.homeObject != nil || object.primitive != nil
                    || object.callable != nil || object.parameterScope != nil
                    || object.hostState != nil || object.captures != nil
                    || object.classElements != nil || object.iteration != nil
                    || object.generator != nil || object.regExpIteration != nil
                    || object.hostProperties != nil || object.numberFormat != nil
                    || object.dateTimeFormat != nil
                    || object.arrayBuffer != nil || object.typedArray != nil || object.dataView != nil
                    || object.collection != nil || object.weakCollection != nil
                    || object.promise != nil || object.proxy != nil
            else { return nil }
            swap(&storage, &object.storage)
            swap(&symbolStorage, &object.symbolStorage)
            swap(&privateElements, &object.privateElements)
            swap(&elements, &object.elements)
            swap(&prototype, &object.prototype)
            swap(&homeObject, &object.homeObject)
            swap(&primitive, &object.primitive)
            swap(&callable, &object.callable)
            swap(&parameterScope, &object.parameterScope)
            swap(&hostState, &object.hostState)
            swap(&captures, &object.captures)
            swap(&classElements, &object.classElements)
            swap(&iteration, &object.iteration)
            swap(&generator, &object.generator)
            swap(&regExpIteration, &object.regExpIteration)
            swap(&hostProperties, &object.hostProperties)
            swap(&numberFormat, &object.numberFormat)
            swap(&dateTimeFormat, &object.dateTimeFormat)
            swap(&arrayBuffer, &object.arrayBuffer)
            swap(&typedArray, &object.typedArray)
            swap(&dataView, &object.dataView)
            swap(&collection, &object.collection)
            swap(&weakCollection, &object.weakCollection)
            swap(&promise, &object.promise)
            swap(&proxy, &object.proxy)
        }
    }
}

extension JSScope {
    /// The references a scope holds to other script values.
    struct Remains {
        var parent: JSScope?
        var bindings: [JSString: Binding] = [:]
        var resources: [JSDisposableResource] = []
        var object: JSObject?
        var thisValue: JSValue?
        var importMeta: JSObject?
        var function: JSObject?
        var newTarget: JSObject?

        /// Takes the references out of `scope`. Returns nil for a scope that holds none.
        init?(taking scope: JSScope) {
            guard
                scope.parent != nil || !scope.bindings.isEmpty || !scope.resources.isEmpty
                    || scope.object != nil || scope.thisValue != nil || scope.importMeta != nil
                    || scope.function != nil || scope.newTarget != nil
            else { return nil }
            swap(&parent, &scope.parent)
            swap(&bindings, &scope.bindings)
            swap(&resources, &scope.resources)
            swap(&object, &scope.object)
            swap(&thisValue, &scope.thisValue)
            swap(&importMeta, &scope.importMeta)
            swap(&function, &scope.function)
            swap(&newTarget, &scope.newTarget)
        }
    }
}
