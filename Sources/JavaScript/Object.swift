import Foundation
import Synchronization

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
public final class JSSymbol: Hashable, CustomStringConvertible, Sendable {
    /// The `[[Description]]` of the symbol.
    let label: String?
    /// Whether `Symbol.for` made the symbol, with the description as its key.
    let isRegistered: Bool

    init(_ label: String?, isRegistered: Bool = false) {
        self.label = label
        self.isRegistered = isRegistered
    }

    private struct Registry {
        struct Entry { weak var symbol: JSSymbol? }
        var entries: [String: Entry] = [:]
        var sweepCount = 64
    }

    private static let registry = Mutex(Registry())

    /// ECMAScript §20.4.2.2. All realms share the GlobalSymbolRegistry. No script can tell when an
    /// unreferenced symbol is made again.
    static func registered(_ key: String) -> JSSymbol {
        registry.withLock { registry in
            if let symbol = registry.entries[key]?.symbol { return symbol }
            if registry.entries.count >= registry.sweepCount {
                registry.entries = registry.entries.filter { $0.value.symbol != nil }
                registry.sweepCount = max(64, registry.entries.count * 2)
            }
            let symbol = JSSymbol(key, isRegistered: true)
            registry.entries[key] = .init(symbol: symbol)
            return symbol
        }
    }

    public var description: String { "Symbol(\(label ?? ""))" }

    public static func == (left: JSSymbol, right: JSSymbol) -> Bool { left === right }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// A private name. Each evaluation of a class body creates its own.
final class JSPrivateName: Hashable, Sendable {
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
    case host(String)
    /// An intrinsic. The last closure argument is the constructor that `new` was applied to.
    case builtin(JSBuiltinBody, constructs: Bool, initialName: String)
    case user(JSFunctionNode, JSScope)
    case bound(target: JSObject, thisValue: JSValue, arguments: [JSValue])
    /// A proxy whose target is callable. `constructs` records whether the target is a constructor.
    case proxy(constructs: Bool)
}

/// An immutable, process-wide key table shared by lazy own-property descriptors
/// across realms.
package final class JSLazyPropertySchema: Sendable {
    let keys: [JSString]
    let indexByKey: FastStringMap<JSString, Int>

    package init(_ keys: [JSString]) {
        self.keys = keys
        var index = FastStringMap<JSString, Int>()
        index.reserveCapacity(keys.count)
        for (position, key) in keys.enumerated() where index[key] == nil {
            index[key] = position
        }
        self.indexByKey = index
    }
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

    let kind: Kind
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
    /// Intrinsic prototypes are retained by the interpreter, so releasing a
    /// reference to one cannot trigger nested object destruction.
    var isIntrinsicPrototype = false
    /// ECMAScript B.3.6, the [[IsHTMLDDA]] slot: the object acts like `undefined` in conditions,
    /// `typeof` and loose comparisons.
    var isHTMLDDA = false
    /// The position that the cycle pass `graphPass` gave this object. The fields above and
    /// this one share a word, which keeps the object the size it had without them.
    var graphPosition: Int32 = 0
    var graphPass: UInt64 = 0
    private(set) var realm: JSRealm?
    /// Holds one reference, which a walk along the prototype chain need not count again.
    private(set) var prototypeRef: Unmanaged<JSObject>?
    var prototype: JSObject? {
        @inline(__always) get { prototypeRef?.takeUnretainedValue() }
        set {
            let previous = prototypeRef
            prototypeRef = newValue.map(Unmanaged.passRetained)
            previous?.release()
        }
    }
    private var hostProperties: HostProperties? {
        didSet { refreshShapeID() }
    }
    /// Internal data for a native wrapper, independent of its mutable JavaScript prototype.
    package var hostState: AnyObject?
    /// HostEnsureCanAddPrivateElement allows an exotic host object to reject private brands.
    package var allowsPrivateElements = true

    private final class LazyPropertyTable {
        let schema: JSLazyPropertySchema
        let sequenceBase: Int32
        /// Bitset of slots resolved (materialized or deleted).
        /// Allocated on first touch so untouched tables hold no bitset buffer.
        var resolved: [UInt64] = []
        let materialize: (Int) -> JSProperty?
        var next: LazyPropertyTable?

        init(schema: JSLazyPropertySchema, sequenceBase: Int32, materialize: @escaping (Int) -> JSProperty?) {
            self.schema = schema
            self.sequenceBase = sequenceBase
            self.materialize = materialize
        }

        @inline(__always) func isResolved(_ index: Int) -> Bool {
            let word = index >> 6
            guard word < resolved.count else { return false }
            return (resolved[word] & (1 << (index & 63))) != 0
        }

        @inline(__always) func markResolved(_ index: Int) {
            let word = index >> 6
            if word >= resolved.count {
                resolved.append(contentsOf: repeatElement(0, count: word - resolved.count + 1))
            }
            resolved[word] |= (1 << (index & 63))
        }
    }

    private final class HostProperties {
        let keys: (() -> [String])?
        let value: ((String) -> JSValue?)?
        let writable: Bool
        let operations: HostOperations?
        var lazy: LazyPropertyTable?
        /// The accessors of stored properties with the attribute `host`, whose slots hold an index
        /// into this array.
        private var accessors: [JSAccessor?] = []
        private var freeAccessors: [Int] = []

        /// Takes over the lazy properties and the accessors of `previous`, which these replace.
        init(
            keys: (() -> [String])? = nil,
            value: ((String) -> JSValue?)? = nil,
            writable: Bool = false,
            operations: HostOperations? = nil,
            replacing previous: HostProperties? = nil
        ) {
            self.keys = keys
            self.value = value
            self.writable = writable
            self.operations = operations
            self.lazy = previous?.lazy
            self.accessors = previous?.accessors ?? []
            self.freeAccessors = previous?.freeAccessors ?? []
        }

        var isEmpty: Bool {
            keys == nil && value == nil && lazy == nil && accessors.count == freeAccessors.count
        }

        func accessor(at index: Int) -> JSAccessor {
            guard let accessor = accessors[index] else { preconditionFailure("the accessor was removed") }
            return accessor
        }

        func add(_ accessor: JSAccessor) -> Int {
            if let index = freeAccessors.popLast() {
                accessors[index] = accessor
                return index
            }
            accessors.append(accessor)
            return accessors.count - 1
        }

        /// The caller releases the accessor when the object is consistent again: that can run code of
        /// the embedding application, which can use the object.
        func removeAccessor(at index: Int) -> JSAccessor? {
            defer { freeAccessors.append(index) }
            var accessor: JSAccessor?
            swap(&accessor, &accessors[index])
            return accessor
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
    var usesIntrinsicPrototype = false {
        didSet { refreshShapeID() }
    }
    /// The keys, attributes and slots of the stored properties.
    private(set) var shape: JSShape
    /// The values. If there is a buffer, the first `shape.slotCount` slots of it are initialized.
    /// Without one, every slot belongs to a lazy property.
    private var slots: UnsafeMutablePointer<JSValue>?
    /// The identity of `shape`, or 0 while a cache must not remember where this object has a property.
    private(set) var shapeID: UInt32 = 0
    private(set) var slotClass: UInt8 = 0
    /// Private fields, methods and accessors. Methods are data properties that are not writable.
    var privateElements = [JSPrivateName: JSProperty]()
    /// The time value of a `Date`.
    package internal(set) var dateValue: Double?
    /// A built-in constructor creates one of these records. Sharing a discriminated
    /// slot avoids reserving a pointer per built-in on every plain object and closure.
    enum BuiltinSlots {
        case numberFormat(JSNumberFormatState)
        case dateTimeFormat(JSDateTimeFormatState)
        case intl(JSIntlRecord)
        case regExpIteration(JSRegExpIteration)
        case arrayBuffer(JSArrayBuffer)
        case dataView(JSDataView)
        case classElements(JSClassElements)
        case iteration(JSIterationState)
        case generator(JSGeneratorExecution)
        case collection(JSCollection)
        case weakCollection(JSWeakCollection)
        case weakRef(JSWeakRef)
        case finalizationRegistry(JSFinalizationRegistry)
        case promise(JSPromise)
        case iteratorHelper(JSIteratorHelper)
        case wrappedIterator(JSIteratorRecord)
    }

    private(set) var builtinSlots: BuiltinSlots? {
        willSet {
            assert(builtinSlots == nil || newValue == nil, "a built-in record is already installed")
        }
    }

    /// The internal slots of Intl formatters.
    var numberFormat: JSNumberFormatState? {
        get {
            if case .numberFormat(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.numberFormat) }
    }
    var dateTimeFormat: JSDateTimeFormatState? {
        get {
            if case .dateTimeFormat(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.dateTimeFormat) }
    }
    var intl: JSIntlRecord? {
        get {
            if case .intl(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.intl) }
    }
    var regExp: JSRegExpState?
    var regExpIteration: JSRegExpIteration? {
        get {
            if case .regExpIteration(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.regExpIteration) }
    }
    var iteratorHelper: JSIteratorHelper? {
        get {
            if case .iteratorHelper(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.iteratorHelper) }
    }
    /// The iterator behind an object that `Iterator.from` created.
    var wrappedIterator: JSIteratorRecord? {
        get {
            if case .wrappedIterator(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.wrappedIterator) }
    }
    /// Owned bytes and detachment state for an ArrayBuffer object.
    var arrayBuffer: JSArrayBuffer? {
        get {
            if case .arrayBuffer(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.arrayBuffer) }
    }
    /// The backing range for an integer-indexed typed array.
    var typedArray: JSTypedArray? {
        didSet { refreshShapeID() }
    }
    /// The backing range for a DataView.
    var dataView: JSDataView? {
        get {
            if case .dataView(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.dataView) }
    }
    /// Set on a class constructor that has fields or private methods.
    var classElements: JSClassElements? {
        get {
            if case .classElements(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.classElements) }
    }
    /// The dense prefix of an array. Indexes past it are stored properties.
    var elements = JSDenseElements()
    var lengthWritable = true
    var arrayLength = 0
    /// The `[[BooleanData]]`, `[[NumberData]]` or `[[StringData]]` of a wrapper object.
    var primitive: JSValue?
    var callable: JSCallable?
    /// Non-owning mirrors of a `.user` callable's node and closure for the call fast path.
    var userNodeRaw: UnsafeMutableRawPointer?
    var userClosureRaw: UnsafeMutableRawPointer?
    /// A built-in whose call a compiled call site carries out itself, so that the arguments
    /// of the function it calls go straight into that function's registers.
    enum Forwarding: UInt8 {
        case none
        /// `Function.prototype.call`.
        case call
        /// `Function.prototype.apply`.
        case apply
        /// `Reflect.apply`.
        case reflectApply
    }
    /// Shares the padding before `lazyBuiltinLength`.
    var forwarding = Forwarding.none
    private var lazyBuiltinLength: UInt16 = 0
    var lazyPrototypeBase: JSObject?
    private var lazyFunctionNameValue: JSString?
    private static let lazyLengthKey: JSString = "length"
    private static let lazyNameKey: JSString = "name"
    private static let lazyPrototypeKey: JSString = "prototype"

    @inline(__always) private var lazyUserFunctionNode: JSFunctionNode? {
        userNodeRaw.map { Unmanaged<JSFunctionNode>.fromOpaque($0).takeUnretainedValue() }
    }

    @inline(__always) private func lazyLengthValue() -> JSValue? {
        if let node = lazyUserFunctionNode {
            return .number(Double(node.formals == nil ? node.parameters.count : node.length))
        }
        if case .builtin = callable {
            return .number(Double(lazyBuiltinLength))
        }
        return nil
    }

    @inline(__always) private func lazyNameValue() -> JSString? {
        if let override = lazyFunctionNameValue { return override }
        if let node = lazyUserFunctionNode {
            return JSString(node.name ?? node.inferredName ?? "")
        }
        if case .builtin(_, _, let initialName) = callable {
            return JSString(initialName)
        }
        return nil
    }

    /// Gives a user function its `length`, `name` and, with a base for it, `prototype`. Their values
    /// are created when they are needed.
    func configureLazyFunctionProperties(prototypeBase: JSObject?) {
        lazyPrototypeBase = prototypeBase
        addLazyFunctionProperties(constructs: prototypeBase != nil)
    }

    /// Gives a built-in function its `length` and `name`, whose values are created when they are
    /// needed.
    func configureLazyBuiltinProperties(length: Int) {
        guard let storedLength = UInt16(exactly: length) else {
            defineOwn(
                Self.lazyLengthKey,
                JSProperty(slot: .data(.number(Double(length))), writable: false, enumerable: false)
            )
            if case .builtin(_, _, let initialName) = callable {
                defineOwn(
                    Self.lazyNameKey,
                    JSProperty(slot: .data(.string(initialName)), writable: false, enumerable: false)
                )
            }
            return
        }
        lazyBuiltinLength = storedLength
        addLazyFunctionProperties(constructs: false)
    }

    private func addLazyFunctionProperties(constructs: Bool) {
        let start =
            if let shapes = realm?.shapes {
                constructs ? shapes.constructorRoot : shapes.functionRoot
            } else {
                constructs ? JSShapeTable.detachedConstructorRoot : JSShapeTable.detachedFunctionRoot
            }
        if shape.isEmptyRoot, slots == nil {
            shape = start
        } else {
            useDictionaryProperties()
            start.forEachProperty { key, property in
                let count = Int(shape.slotCount)
                shape.add(key, property.attributes)
                if slots != nil { fillSlots(from: count) }
            }
        }
        refreshShapeID()
    }

    /// The value of a lazy property of a function. A new `prototype` object is stored, so that each
    /// lookup finds the same one.
    private func lazyFunctionProperty(at index: Int, _ stored: JSShapeProperty) -> JSProperty? {
        let key = shape.key(at: index)
        let value: JSValue
        if key == .string(Self.lazyLengthKey), let length = lazyLengthValue() {
            value = length
        } else if key == .string(Self.lazyNameKey), let name = lazyNameValue() {
            value = .string(name)
        } else if key == .string(Self.lazyPrototypeKey), let node = lazyUserFunctionNode {
            let prototype = JSObject(prototype: lazyPrototypeBase, kind: .ordinary)
            realm?.register(prototype)
            if !node.isGenerator { prototype.defineOwn("constructor", .hidden(.object(self))) }
            value = .object(prototype)
            configureStored(index, stored.attributes.subtracting(.lazy), value)
        } else {
            return nil
        }
        return JSProperty(slot: .data(value), attributes: stored.attributes, sequence: Int(stored.sequence))
    }

    /// Drops what only the value of a lazy property needs, once the property has another value or is
    /// deleted.
    private func forgetLazyValue(of key: JSShapeKey) {
        if key == .string(Self.lazyNameKey) { lazyFunctionNameValue = nil }
        if key == .string(Self.lazyPrototypeKey) { lazyPrototypeBase = nil }
    }

    func overrideLazyFunctionName(_ name: JSString) -> Bool {
        guard shape.flags.contains(.hasLazy), let index = shape.index(of: .string(Self.lazyNameKey)),
            shape.property(at: index).attributes.contains(.lazy)
        else { return false }
        lazyFunctionNameValue = name
        return true
    }

    /// Registers a table of lazy own-property descriptors backed by a shared schema.
    /// Properties are stored on first descriptor/value access while
    /// preserving the creation order reserved at registration time.
    func defineLazyProperties(
        schema: JSLazyPropertySchema,
        materialize: @escaping (Int) -> JSProperty?
    ) {
        guard !schema.keys.isEmpty else { return }
        useDictionaryProperties()
        let table = LazyPropertyTable(
            schema: schema,
            sequenceBase: shape.reserveSequences(schema.keys.count),
            materialize: materialize
        )
        refreshShapeID()
        shape.forEachProperty { key, _ in
            if case .string(let name) = key, let index = schema.indexByKey[name] { table.markResolved(index) }
        }
        let hostProperties = ensureHostProperties()
        if var tail = hostProperties.lazy {
            while let next = tail.next { tail = next }
            tail.next = table
        } else {
            hostProperties.lazy = table
        }
    }

    private func ensureHostProperties() -> HostProperties {
        if let hostProperties { return hostProperties }
        let properties = HostProperties()
        hostProperties = properties
        return properties
    }

    private func hasUnresolvedLazyProperty(_ key: JSString) -> Bool {
        var current = hostProperties?.lazy
        while let table = current {
            if let index = table.schema.indexByKey[key] {
                return !table.isResolved(index)
            }
            current = table.next
        }
        return false
    }

    private func materializeLazyProperty(_ key: JSString, packed: PackedASCII? = nil) -> JSProperty? {
        var current = hostProperties?.lazy
        while let table = current {
            let indices = table.schema.indexByKey
            let match = if let packed { indices.lookupPacked(packed) } else { indices[key] }
            if let index = match {
                if table.isResolved(index) { return nil }
                table.markResolved(index)
                guard var property = table.materialize(index) else { return nil }
                let sequence = table.sequenceBase + Int32(index)
                property.sequence = Int(sequence)
                setStored(.string(key), property, sequence: sequence)
                return property
            }
            current = table.next
        }
        return nil
    }

    private func consumeLazyPropertySequence(for key: JSString) -> Int32? {
        var current = hostProperties?.lazy
        while let table = current {
            if let index = table.schema.indexByKey[key] {
                guard !table.isResolved(index) else { return nil }
                table.markResolved(index)
                return table.sequenceBase + Int32(index)
            }
            current = table.next
        }
        return nil
    }

    /// Stores all remaining lazy own properties. Used before
    /// integrity levels rewrite stored property attributes.
    func materializeLazyProperties() {
        guard let hostProperties, var current = hostProperties.lazy else { return }
        while true {
            let keys = current.schema.keys
            let base = current.sequenceBase
            for index in keys.indices where !current.isResolved(index) {
                current.markResolved(index)
                guard let property = current.materialize(index) else { continue }
                setStored(.string(keys[index]), property, sequence: base + Int32(index))
            }
            guard let next = current.next else { break }
            current = next
        }
        hostProperties.lazy = nil
        if hostProperties.isEmpty { self.hostProperties = nil }
    }
    /// The script values a builtin function works with. Its closure reaches them through this
    /// record, which the cycle pass can enumerate, and holds no strong reference of its own.
    var captures: (any JSReferenceHolder)?
    /// The `[[HomeObject]]` of a method, where its `super` references start their lookup. Set only for
    /// a function that `needsHomeObject`.
    var homeObject: JSObject?
    /// The function environment whose parameters a non-strict arguments object mirrors.
    var parameterScope: JSScope?
    /// Maps an index key of a non-strict arguments object to the parameter it mirrors.
    var mappedParameters = [Int: String]()
    /// The internal slots of an Array Iterator or String Iterator.
    var iteration: JSIterationState? {
        get {
            if case .iteration(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.iteration) }
    }
    /// The internal slots of a synchronous generator iterator.
    var generator: JSGeneratorExecution? {
        get {
            if case .generator(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.generator) }
    }
    /// The `[[MapData]]` or `[[SetData]]` of a Map or Set.
    var collection: JSCollection? {
        get {
            if case .collection(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.collection) }
    }
    var weakCollection: JSWeakCollection? {
        get {
            if case .weakCollection(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.weakCollection) }
    }
    var weakCollectionIsSet = false
    /// The `[[WeakRefTarget]]` slot of a WeakRef.
    var weakRef: JSWeakRef? {
        get {
            if case .weakRef(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.weakRef) }
    }
    /// The `[[CleanupCallback]]` and `[[Cells]]` slots of a FinalizationRegistry.
    var finalizationRegistry: JSFinalizationRegistry? {
        get {
            if case .finalizationRegistry(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.finalizationRegistry) }
    }
    /// The internal slots of an ECMAScript Promise.
    var promise: JSPromise? {
        get {
            if case .promise(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.promise) }
    }
    /// Set for a proxy exotic object, which stores no properties of its own.
    var proxy: JSProxy? {
        didSet { refreshShapeID() }
    }

    /// An array whose elements all are plain data in `elements` and whose length can change.
    var isPlainArray: Bool {
        kind == .array && proxy == nil && !hasStoredNames && lengthWritable && elements.count == arrayLength
    }

    deinit {
        // Most objects only hold script references in their properties
        // and callable. Move just those fields through the constant-depth
        // release queue. Primitive data needs no queue entry at all.
        func holdsObject(_ value: JSValue) -> Bool {
            if case .object = value { return true }
            return false
        }
        if privateElements.isEmpty, mappedParameters.isEmpty,
            homeObject == nil, parameterScope == nil, hostState == nil, captures == nil,
            builtinSlots == nil, hostProperties == nil, typedArray == nil, proxy == nil,
            prototype == nil || prototype!.isIntrinsicPrototype,
            lazyPrototypeBase == nil || lazyPrototypeBase!.isIntrinsicPrototype,
            primitive.map(holdsObject) != true, !elements.contains(where: holdsObject)
        {
            if callable != nil || storedValues.contains(where: holdsObject) {
                JSRelease.discardProperties(of: self)
            } else {
                StoredValues(taking: self).destroy()
            }
            prototypeRef?.release()
            return
        }
        // Releasing a long chain of objects must not recurse once per link. See `JSRelease`.
        if let remains = Remains(taking: self) { JSRelease.discard(consume remains) }
    }

    /// Creates a plain JavaScript object for values exposed by the host.
    public init() {
        kind = .ordinary
        shape = JSShapeTable.detachedRoot(.ordinary)
        usesIntrinsicPrototype = true
    }

    package convenience init(prototype: JSObject?) {
        self.init(prototype: prototype, kind: .ordinary)
    }

    /// `shapes` are those of the realm that the caller registers the object with.
    init(prototype: JSObject?, kind: Kind, shapes: JSShapeTable? = nil) {
        self.kind = kind
        shape = shapes?.root(kind.shapeClass) ?? JSShapeTable.detachedRoot(kind.shapeClass)
        prototypeRef = prototype.map(Unmanaged.passRetained)
    }

    /// An ordinary object with a buffer that has a value for each slot of `shape`. The caller registers
    /// it with the realm of the shape.
    init(prototype: JSObject, shape: JSShape, _ slots: UnsafeMutablePointer<JSValue>, _ slotClass: UInt8) {
        assert(shape.kindClass == .ordinary && !shape.flags.contains(.hasLazy))
        kind = .ordinary
        self.shape = shape
        self.slots = slots
        self.slotClass = slotClass
        prototypeRef = .passRetained(prototype)
    }

    /// A function defined through the public host API. It receives no `this` value.
    init(hostFunction name: String, length: Int, body: @escaping ([JSValue]) throws -> JSValue) {
        kind = .function
        shape = JSShapeTable.detachedRoot(.function)
        self.usesIntrinsicPrototype = true
        self.callable = .builtin(
            { interpreter, _, arguments, _ in try interpreter.callHost(body, arguments: arguments) },
            constructs: false,
            initialName: name
        )
        configureLazyBuiltinProperties(length: length)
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
            if case .host(let accessor) = storedProperty(.string(property))?.slot {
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
            operations: indexed || setIndex != nil ? .indexed(setIndex) : nil,
            replacing: hostProperties
        )
    }

    /// Test for an inherited ordinary property without invoking getters,
    /// host callbacks or proxy traps. Stored prototype links are acyclic up
    /// to the first proxy.
    package func inheritsStoredProperty(_ name: String) -> Bool {
        let key = JSString(name)
        var current = prototype
        while let holder = current, holder.proxy == nil {
            if holder.shape.index(of: .string(key)) != nil || holder.hasUnresolvedLazyProperty(key) {
                return true
            }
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
            operations: .named(set: set, remove: remove),
            replacing: hostProperties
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
        defineOwn(property, throwingAccessor(property, getter: getter, setter: setter))
    }

    /// Reserve the same own properties as individual accessor definitions,
    /// creating the callable pair only when the descriptor is first needed.
    package func defineLazyThrowingAccessors(
        schema: JSLazyPropertySchema,
        get: @escaping (Int) throws -> JSValue,
        set: @escaping (Int, JSValue) throws -> Void
    ) {
        defineLazyProperties(schema: schema) { [weak self] index in
            self?.throwingAccessor(
                schema.keys[index].text,
                getter: { try get(index) },
                setter: { try set(index, $0) }
            )
        }
    }

    private func throwingAccessor(
        _ name: String,
        getter: @escaping () throws -> JSValue,
        setter: ((JSValue) throws -> Void)?
    ) -> JSProperty {
        let get = JSObject(hostFunction: "get \(name)", length: 0) { _ in try getter() }
        realm?.register(get)
        let set = setter.map { setter in
            let function = JSObject(hostFunction: "set \(name)", length: 1) { arguments in
                try setter(arguments.first ?? .undefined)
                return .undefined
            }
            realm?.register(function)
            return function
        }
        return JSProperty(slot: .accessor(getter: get, setter: set))
    }

    /// Defines a callable host function on this object.
    public func defineHostFunction(
        _ property: String,
        length: Int = 0,
        body: @escaping ([JSValue]) throws -> JSValue
    ) {
        let function = JSObject(hostFunction: property, length: length, body: body)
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
    @inline(__always)
    private static func arrayIndex(word0: UInt64, word1: UInt64, length: UInt8) -> Int? {
        let count = Int(length)
        guard count > 0, count <= 10 else { return nil }
        let first = UInt8(truncatingIfNeeded: word0)
        guard first >= 48, first <= 57 else { return nil }
        if first == 48 { return count == 1 ? 0 : nil }
        var value = Int(first - 48)
        for index in 1..<count {
            let word = index < 8 ? word0 : word1
            let byte = UInt8(truncatingIfNeeded: word >> UInt64((index & 7) &* 8))
            guard byte >= 48, byte <= 57 else { return nil }
            value = value * 10 + Int(byte - 48)
        }
        return value < 4_294_967_295 ? value : nil
    }

    @inline(__always)
    static func arrayIndex(_ key: JSString) -> Int? {
        if let packed = key.packedWords {
            return arrayIndex(word0: packed.word0, word1: packed.word1, length: packed.length)
        }
        return key.isWellFormed ? arrayIndex(key.text) : nil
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
    @inline(__always)
    static func integerIndexedKey(_ key: JSString) -> JSIntegerIndexedKey? {
        if let packed = key.packedWords {
            if let index = arrayIndex(word0: packed.word0, word1: packed.word1, length: packed.length) {
                return .index(index)
            }
            if packed.length == 2 && packed.word0 == 0x302d { return .invalid }
        }
        return key.isWellFormed ? integerIndexedKey(key.text) : nil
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

    /// Whether a name spells a number the way a number is converted to a string. `packed` is its packed
    /// form, or nil when it has none.
    static func isCanonicalNumber(_ name: JSString, _ packed: PackedASCII?) -> Bool {
        packed?.mayBeNumeric != false && integerIndexedKey(name) != nil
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
            guard let index = JSObject.arrayIndex(key), let name = mappedParameters[index],
                let binding = parameterScope?.binding(named: name),
                var property = storedProperty(.string(key))
            else { break }
            property.slot = .data(binding.value)
            return property
        case .typedArray:
            guard case .index(let index)? = JSObject.integerIndexedKey(key), let view = typedArray,
                !view.isOutOfBounds, index < view.length, let value = try? view.element(at: index)
            else { break }
            return JSProperty(slot: .data(value))
        default: break
        }
        if let index = shape.index(of: .string(key)) { return property(at: index) }
        guard let hostProperties else { return nil }
        if hostProperties.lazy != nil, let lazy = materializeLazyProperty(key) { return lazy }
        guard let hostValue = hostProperties.value, key.isWellFormed, let value = hostValue(key.text) else {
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
        case .symbol: storedProperty(key)
        }
    }

    func defineOwn(_ key: JSPropertyKey, _ property: JSProperty, origin: JSKeyOrigin = .fixed) {
        switch key {
        case .string(let name): defineOwn(name, property, origin: origin)
        case .symbol: setStored(key, property, origin: origin)
        }
    }

    func removeOwn(_ key: JSPropertyKey) {
        switch key {
        case .string(let name): removeOwn(name)
        case .symbol: removeStored(key)
        }
    }

    /// Own symbol keys in creation order.
    func ownSymbols() -> [JSSymbol] {
        guard hasStoredSymbols else { return [] }
        var symbols: [JSSymbol] = []
        shape.forEachProperty { key, _ in
            if case .symbol(let symbol) = key { symbols.append(symbol) }
        }
        return symbols
    }

    /// Every own key in specification order: indexes, names, then symbols.
    func allOwnKeys() -> [JSPropertyKey] {
        ownStringKeys().map(JSPropertyKey.string) + ownSymbols().map(JSPropertyKey.symbol)
    }

    /// Creates or replaces an own property without applying any validation.
    func defineOwn(_ key: String, _ property: JSProperty) {
        defineOwn(JSString(key), property)
    }

    private func defineOwn(_ key: JSString, _ property: JSProperty, origin: JSKeyOrigin = .fixed) {
        if hostProperties?.lazy != nil, let sequence = consumeLazyPropertySequence(for: key) {
            setStored(.string(key), property, sequence: sequence, origin: origin)
            return
        }
        if kind == .array, let index = JSObject.arrayIndex(key) {
            if index < elements.count {
                if property.isPlainData, case .data(let value) = property.slot {
                    elements[index] = value
                    return
                }
                sparsify(from: index)
            } else if index == elements.count, property.isPlainData, case .data(let value) = property.slot,
                !hasStoredNames || storedProperty(.string(key)) == nil
            {
                elements.append(value)
                arrayLength = max(arrayLength, index + 1)
                return
            }
            arrayLength = max(arrayLength, index + 1)
        }
        setStored(.string(key), property, origin: origin)
        if !mappedParameters.isEmpty, let index = JSObject.arrayIndex(key), let name = mappedParameters[index]
        {
            if case .data(let value) = property.slot {
                _ = parameterScope?.withBinding(named: name) { $0.value = value }
            }
            if property.isAccessor || !property.writable { mappedParameters[index] = nil }
        }
    }

    func removeOwn(_ key: String) {
        removeOwn(JSString(key))
    }

    private func removeOwn(_ key: JSString) {
        if hostProperties?.lazy != nil {
            _ = consumeLazyPropertySequence(for: key)
        }
        if kind == .array, let index = JSObject.arrayIndex(key), index < elements.count {
            sparsify(from: index + 1)
            elements.removeLast()
            return
        }
        removeStored(.string(key))
        if let index = JSObject.arrayIndex(key) { mappedParameters[index] = nil }
    }

    /// Moves dense elements from `index` onwards into stored properties.
    func sparsify(from index: Int) {
        guard index < elements.count else { return }
        for position in index..<elements.count {
            appendData(JSString(String(position)), elements[position], origin: .data)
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
        // The properties visited are those from before the first deletion.
        shape.forEachProperty { key, property in
            guard case .string(let name) = key, let index = JSObject.arrayIndex(name), index >= length
            else { return }
            if property.attributes.contains(.configurable) {
                removeStored(.string(name))
            } else {
                blocked = max(blocked, index)
            }
        }
        arrayLength = max(length, blocked + 1)
        return blocked < 0
    }

    /// Own property keys in specification order: indexes ascending, then names in creation order.
    func ownKeys() -> [String] { ownStringKeys().map(\.text) }

    func ownStringKeys() -> [JSString] {
        var indexes: [Int] = []
        var names: [(Int, JSString)] = []
        shape.forEachProperty { key, property in
            guard case .string(let name) = key else { return }
            if let index = JSObject.arrayIndex(name) {
                indexes.append(index)
            } else {
                names.append((Int(property.sequence), name))
            }
        }
        var table = hostProperties?.lazy
        // The names of stored properties are in order. Those of lazy ones belong between them.
        let sortsNames = table != nil
        while let current = table {
            let keys = current.schema.keys
            let base = current.sequenceBase
            for index in keys.indices where !current.isResolved(index) {
                let key = keys[index]
                if let arrayIndex = JSObject.arrayIndex(key) {
                    indexes.append(arrayIndex)
                } else {
                    names.append((Int(base) + index, key))
                }
            }
            table = current.next
        }
        indexes.sort()
        if sortsNames { names.sort { $0.0 < $1.0 } }
        var result: [JSString] = []
        if kind == .string, case .string(let text) = primitive {
            result.append(contentsOf: (0..<text.length).map { JSString(String($0)) })
        }
        if kind == .typedArray, let view = typedArray, !view.isOutOfBounds {
            result.append(contentsOf: (0..<view.length).map { JSString(String($0)) })
        }
        result.append(contentsOf: (0..<elements.count).map { JSString(String($0)) })
        if let hostKeys = hostProperties?.keys {
            result.append(
                contentsOf: hostKeys().filter { storedProperty(.string($0)) == nil }.map { JSString($0) }
            )
        }
        result.append(contentsOf: indexes.map { JSString(String($0)) })
        if kind == .array || kind == .string { result.append("length") }
        result.append(contentsOf: names.map(\.1))
        return result
    }

    /// Drops every reference this object holds so that reference cycles in its graph can be freed.
    package func releaseReferences() {
        // Fields with an observer are written only when they hold something: most objects hold none,
        // and a realm releases all of its objects at once.
        if hostProperties != nil { hostProperties = nil }
        hostState = nil
        let storedValues = StoredValues(taking: self)
        shape = JSShapeTable.detachedRoot(kind.shapeClass)
        refreshShapeID()
        storedValues.destroy()
        privateElements = [:]
        elements = JSDenseElements()
        prototype = nil
        callable = nil
        userNodeRaw = nil
        userClosureRaw = nil
        lazyBuiltinLength = 0
        lazyPrototypeBase = nil
        lazyFunctionNameValue = nil
        captures = nil
        homeObject = nil
        primitive = nil
        parameterScope = nil
        if typedArray != nil { typedArray = nil }
        collection?.removeAll()
        weakCollection?.removeAll()
        weakRef?.clear()
        finalizationRegistry?.releaseReferences()
        dateTimeFormat?.releaseReferences()
        promise?.releaseReferences()
        builtinSlots = nil
        if proxy != nil { proxy = nil }
        mappedParameters = [:]
    }
}

/// An environment record.
enum JSBindingLookup {
    case missing
    case value(JSValue)
    case uninitialized
    case imported
}

final class JSScope {
    struct Binding: FastMapStoredValue {
        static var fastMapEmpty: Binding { Binding(value: .undefined) }

        struct Flags: OptionSet {
            let rawValue: UInt8
            static let initialized = Flags(rawValue: 1)
            static let mutable = Flags(rawValue: 2)
            /// Assigning to an immutable binding without this flag throws only in strict code.
            static let throwsOnAssignment = Flags(rawValue: 4)
            /// A `let` or `const` binding, which a `var` declared by `eval` must not redeclare.
            static let lexical = Flags(rawValue: 8)
            /// A binding created by non-strict `eval`, which `delete` removes.
            static let deletable = Flags(rawValue: 16)
            /// `imports` has the binding of another module that this name stands for.
            static let imported = Flags(rawValue: 32)
        }

        var value: JSValue
        /// Shares the padding of the value.
        var flags: Flags

        @inline(__always)
        init(
            value: JSValue,
            initialized: Bool = true,
            mutable: Bool = true,
            throwsOnAssignment: Bool = true,
            lexical: Bool = false,
            deletable: Bool = false
        ) {
            self.value = value
            flags = []
            if initialized { flags.insert(.initialized) }
            if mutable { flags.insert(.mutable) }
            if throwsOnAssignment { flags.insert(.throwsOnAssignment) }
            if lexical { flags.insert(.lexical) }
            if deletable { flags.insert(.deletable) }
        }

        @inline(__always) var initialized: Bool { flags.contains(.initialized) }
        @inline(__always) var mutable: Bool { flags.contains(.mutable) }
        /// Whether `value` is the value of the name.
        @inline(__always) var isReadable: Bool {
            flags.intersection([.initialized, .imported]) == .initialized
        }
        /// Whether an assignment may just replace `value`.
        @inline(__always) var isWritable: Bool {
            flags.intersection([.initialized, .imported, .mutable]) == [.initialized, .mutable]
        }
    }

    /// The binding of another module's environment that an import reads each time.
    struct ImportTarget {
        let scope: JSScope
        let name: String
    }

    /// The state every name lookup reads, stored outside class exclusivity tracking like
    /// `JSInterpreter.ExecutionState`. No access to it runs script or outlives the access.
    private struct Header {
        /// The record this header belongs to.
        var owner: UnsafeMutableRawPointer?
        var parentRaw: UnsafeMutableRawPointer?
        /// The header of the parent, so a walk up the chain loads one pointer per record.
        var parentHeader: UnsafeMutablePointer<Header>?
        /// The layout whose names the table of `bindings` holds in fixed buckets, and the
        /// values of that table. Both are nil for any other table.
        var fixedLayout: UnsafeMutableRawPointer?
        var fixedValues: UnsafeMutablePointer<Binding>?
        /// The position that the cycle pass `graphPass` gave this record.
        var graphPass: UInt64 = 0
        var graphPosition: Int32 = 0
        var layoutID: UnsafeMutableRawPointer?
        var objectRaw: UnsafeMutableRawPointer?
        var varScopeRaw: UnsafeMutableRawPointer?
        var scopeDepth = 0
        var hasDynamicLayout = true
        var hasWith = false
        var bindings = FastStringMap<JSString, Binding>()
    }

    private let header: UnsafeMutablePointer<Header>
    private var parentStorage: JSScope?
    /// Raw, non-owning pointer mirroring `parentStorage` so scope walks do not retain/release.
    var parentRaw: UnsafeMutableRawPointer? {
        @inline(__always) get { header.pointee.parentRaw }
    }
    var parent: JSScope? {
        @inline(__always) get { parentRaw.map { Unmanaged<JSScope>.fromOpaque($0).takeUnretainedValue() } }
        @inline(__always) set {
            parentStorage = newValue
            header.pointee.parentRaw = newValue.map { Unmanaged.passUnretained($0).toOpaque() }
            header.pointee.parentHeader = newValue?.header
        }
    }
    var bindings: FastStringMap<JSString, Binding> {
        @inline(__always) _read { yield header.pointee.bindings }
        @inline(__always) _modify {
            yield &header.pointee.bindings
            // Adding or removing a name ends a fixed layout, and a copied table has other values.
            if header.pointee.fixedLayout != nil { noteFixedLayout() }
        }
    }

    /// Records whether the table still holds a layout in fixed buckets.
    private func noteFixedLayout() {
        (header.pointee.fixedLayout, header.pointee.fixedValues) = header.pointee.bindings.fixedStorage
    }

    var graphPass: UInt64 {
        @inline(__always) get { header.pointee.graphPass }
        @inline(__always) set { header.pointee.graphPass = newValue }
    }
    var graphPosition: Int32 {
        @inline(__always) get { header.pointee.graphPosition }
        @inline(__always) set { header.pointee.graphPosition = newValue }
    }

    /// The header, which a compiled frame keeps for the record it runs in.
    var reference: UnsafeMutableRawPointer {
        @inline(__always) get { UnsafeMutableRawPointer(header) }
    }

    /// The record of a header from `reference`.
    @inline(__always)
    static func record(of reference: UnsafeMutableRawPointer) -> JSScope {
        Unmanaged<JSScope>.fromOpaque(
            reference.assumingMemoryBound(to: Header.self).pointee.owner.unsafelyUnwrapped
        ).takeUnretainedValue()
    }

    /// The layout of the record of a header from `reference`.
    @inline(__always)
    static func layoutID(of reference: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
        reference.assumingMemoryBound(to: Header.self).pointee.layoutID
    }
    var registeredInRealm = false
    /// Intrinsic prototypes are retained by the interpreter, so releasing a
    /// reference to one cannot trigger nested object destruction.
    var isIntrinsicPrototype = false
    var resources: [JSDisposableResource] = []
    /// The binding object of an object environment record: the global object or a `with` target.
    private var objectStorage: JSObject?
    /// Raw, non-owning pointer mirroring `objectStorage` for allocation-free scope walks.
    var objectRaw: UnsafeMutableRawPointer? {
        @inline(__always) get { header.pointee.objectRaw }
        @inline(__always) set { header.pointee.objectRaw = newValue }
    }
    /// Whether this scope or an enclosing scope is a `with` environment.
    var hasWith: Bool {
        @inline(__always) get { header.pointee.hasWith }
        @inline(__always) set { header.pointee.hasWith = newValue }
    }
    var object: JSObject? {
        @inline(__always) get { objectRaw.map { Unmanaged<JSObject>.fromOpaque($0).takeUnretainedValue() } }
        @inline(__always) set {
            objectStorage = newValue
            objectRaw = newValue.map { Unmanaged.passUnretained($0).toOpaque() }
        }
    }
    /// The targets of the bindings with the flag `imported`.
    var imports: [JSString: ImportTarget] = [:]
    var isWith = false
    /// `var` declarations are hoisted to the nearest scope that has this set.
    var isVarScope = false
    /// Raw pointer to the enclosing var scope, set when a scope becomes a var scope.
    var varScopeRaw: UnsafeMutableRawPointer? {
        @inline(__always) get { header.pointee.varScopeRaw }
        @inline(__always) set { header.pointee.varScopeRaw = newValue }
    }
    /// Number of parent links to the root scope.
    var scopeDepth: Int {
        @inline(__always) get { header.pointee.scopeDepth }
        @inline(__always) set { header.pointee.scopeDepth = newValue }
    }
    /// Non-owning token for a fixed, eval-free binding layout.
    var layoutID: UnsafeMutableRawPointer? {
        @inline(__always) get { header.pointee.layoutID }
        @inline(__always) set { header.pointee.layoutID = newValue }
    }
    /// True when this scope or an enclosing scope has a dynamic or untracked binding layout.
    var hasDynamicLayout: Bool {
        @inline(__always) get { header.pointee.hasDynamicLayout }
        @inline(__always) set { header.pointee.hasDynamicLayout = newValue }
    }
    /// Set for the scope of a `catch` parameter, which a `var` declared by `eval` may redeclare.
    var isCatchParameter = false
    /// The `this` value of a function or script. Arrow functions and blocks leave it unset.
    var thisValue: JSValue?
    /// The host-created object exposed by `import.meta` in a module scope.
    var importMeta: JSObject?
    /// The script or module record that dynamic import expressions report to their host.
    var dynamicImportReferrer: JSDynamicImportReferrer?
    /// The function this scope was created to call. Arrow functions and blocks leave it unset, and so
    /// do functions that cannot observe it.
    var function: JSObject?
    /// The `new.target` of the call.
    var newTarget: JSObject?
    /// Set for a derived constructor, whose `this` is unavailable until `super` returns.
    var awaitsSuper = false
    /// The private names of a class body, set on the scope of its class definition.
    var privateNames: [JSString: JSPrivateName]?

    init(parent: JSScope?) {
        header = .allocate(capacity: 1)
        header.initialize(to: Header())
        header.pointee.owner = Unmanaged.passUnretained(self).toOpaque()
        self.parent = parent
        self.hasWith = parent?.hasWith ?? false
        self.varScopeRaw = parent?.varScopeRaw
        self.scopeDepth = parent.map { $0.scopeDepth + 1 } ?? 0
    }

    deinit {
        // A chain of closures nests scopes as deeply as objects. See `JSRelease`.
        if let remains = Remains(taking: self) { JSRelease.discard(consume remains) }
        header.deinitialize(count: 1)
        header.deallocate()
    }

    func declare(_ name: String, _ value: JSValue) {
        let binding = Binding(value: value)
        if !bindings.withValue(JSString(name), { $0 = binding }) {
            bindings[name] = binding
        }
    }

    @inline(__always) func declare(_ identifier: JSIdentifier, _ value: JSValue) {
        if !bindings.withValue(named: identifier, { $0.value = value }) {
            bindings[identifier] = Binding(value: value)
        }
    }

    @inline(__always) func bindValue(named identifier: JSIdentifier, _ value: inout JSValue) {
        bindings.bindValue(named: identifier, &value)
    }

    @inline(__always) func bindValue(packed: PackedASCII?, name: String, _ value: inout JSValue) {
        bindings.bindValue(packed: packed, name: name, &value)
    }

    @inline(__always) func bindLexical(
        packed: PackedASCII?,
        name: String,
        mutable: Bool,
        _ value: inout JSValue
    ) {
        bindings.bindLexical(packed: packed, name: name, mutable: mutable, &value)
    }

    @inline(__always) func binding(named name: String) -> Binding? { bindings[name] }
    /// Makes `name` stand for a binding of another module.
    func declareImport(_ name: String, of target: ImportTarget) {
        var binding = Binding(value: .undefined, mutable: false)
        binding.flags.insert(.imported)
        bindings[name] = binding
        imports[JSString(name)] = target
    }
    /// The target of a binding with the flag `imported`.
    func importedBinding(named name: String) -> ImportTarget? { imports[JSString(name)] }
    func importedBinding(named identifier: JSIdentifier) -> ImportTarget? {
        imports[identifier.longKey ?? JSString(identifier.name)]
    }
    @inline(__always) func bindingLookup(named name: String) -> JSBindingLookup {
        bindings.lookupBinding(named: name)
    }
    @inline(__always) func bindingLookup(named identifier: JSIdentifier) -> JSBindingLookup {
        bindings.lookupBinding(named: identifier)
    }
    @inline(__always) func bindingLookup(named identifier: JSIdentifier, slot: Int) -> JSBindingLookup {
        bindings.lookupBinding(named: identifier, slot: slot)
    }
    @inline(__always) func hasBinding(named identifier: JSIdentifier, slot: Int) -> Bool {
        bindings.hasBinding(named: identifier, slot: slot)
    }
    @inline(__always) func cachedBindingValue(slot: Int, identifier: JSIdentifier) -> JSValue? {
        guard let packed = identifier.packed else { return nil }
        return bindings.cachedValue(slot: slot, expecting: packed)
    }
    @inline(__always) func withCachedBinding<T>(
        slot: Int,
        identifier: JSIdentifier,
        _ body: (UnsafePointer<Binding>) -> T
    ) -> T? {
        guard let packed = identifier.packed else { return nil }
        return bindings.withCachedBinding(slot: slot, expecting: packed, body)
    }
    @inline(__always) func writeCachedBinding(slot: Int, identifier: JSIdentifier, _ value: JSValue) -> Bool {
        guard let packed = identifier.packed else { return false }
        return bindings.writeCachedValue(slot: slot, expecting: packed, value)
    }
    @inline(__always) func incrementCachedBinding(
        slot: Int,
        identifier: JSIdentifier,
        delta: Double,
        prefix: Bool
    ) -> JSValue? {
        guard let packed = identifier.packed else { return nil }
        return bindings.incrementCachedValue(slot: slot, expecting: packed, delta: delta, prefix: prefix)
    }
    @inline(__always) func bindingLookupAndSlot(named identifier: JSIdentifier) -> (JSBindingLookup, Int) {
        bindings.lookupBindingAndSlot(named: identifier)
    }
    @inline(__always) func containsBindingAndSlot(named identifier: JSIdentifier) -> (Bool, Int) {
        bindings.containsBindingAndSlot(named: identifier)
    }
    @inline(__always) func bindingExists(named identifier: JSIdentifier) -> Bool {
        bindings.containsBinding(named: identifier)
    }
    @inline(__always) func withBinding(named identifier: JSIdentifier, _ body: (inout Binding) throws -> Void)
        rethrows -> Bool
    {
        try bindings.withValue(named: identifier, body)
    }
    @inline(__always) var bindingCount: Int { bindings.count }
    @inline(__always) func bindingExists(named name: String) -> Bool { bindings.containsBinding(named: name) }
    @inline(__always) func setBinding(named name: String, _ binding: Binding?) { bindings[name] = binding }
    @inline(__always) func setBinding(named identifier: JSIdentifier, _ binding: Binding?) {
        bindings[identifier] = binding
    }
    @inline(__always) func setBinding(packed: PackedASCII?, name: String, _ binding: Binding?) {
        bindings.setBinding(packed: packed, name: name, binding)
    }
    @inline(__always) func withBinding(
        packed: PackedASCII?,
        name: String,
        _ body: (inout Binding) throws -> Void
    ) rethrows -> Bool {
        if let packed { return try bindings.withValue(packed: packed, body) }
        return try bindings.withValue(JSString(name), body)
    }
    @inline(__always) func bindingExists(packed: PackedASCII?, name: String) -> Bool {
        if let packed { return bindings.containsPacked(packed) }
        return bindings.containsBinding(named: name)
    }
    @inline(__always) func withBinding(named name: String, _ body: (inout Binding) throws -> Void) rethrows
        -> Bool
    {
        try bindings.withValue(JSString(name), body)
    }
    @inline(__always) func reserveBindings(_ minimum: Int) { bindings.reserveCapacity(minimum) }
    @inline(__always) func clearBindings(keepingCapacity: Bool) {
        bindings.removeAll(keepingCapacity: keepingCapacity)
    }

    /// Declares the bindings of `layout` in this record, which holds none yet.
    @inline(__always)
    func install(_ layout: JSEnvironmentLayout, token: UnsafeMutableRawPointer) {
        if layout.isFixed {
            header.pointee.bindings.install(layout.names, capacity: layout.capacity, layout: token)
            noteFixedLayout()
        } else {
            installSlowly(layout)
        }
    }

    @inline(never)
    private func installSlowly(_ layout: JSEnvironmentLayout) {
        reserveBindings(layout.names.count + layout.reserved)
        for name in layout.names { setBinding(named: name.identifier, name.initial) }
    }

    /// Whether the bindings are those of `layout`, each in the bucket the layout gives it.
    func hasFixedLayout(_ layout: UnsafeMutableRawPointer) -> Bool { header.pointee.fixedLayout == layout }

    /// Takes over the bindings of `other`, in a table of its own.
    func copyBindings(of other: JSScope) {
        header.pointee.bindings = other.header.pointee.bindings
        // Compiled functions write through pointers into a table, which has to have one owner.
        header.pointee.bindings.claimStorage()
        noteFixedLayout()
    }

    /// The binding in bucket `slot` of the record `distance` links above the one of `start`,
    /// a header from `reference`.
    ///
    /// A record of `startLayout` fixes the layout of each record above it. Nil when a record
    /// on the way is another one, or when the bindings of the target have changed since they
    /// were declared.
    @inline(__always)
    static func fixedBinding(
        from start: UnsafeMutableRawPointer,
        startLayout: UnsafeMutableRawPointer,
        distance: Int,
        targetLayout: UnsafeMutableRawPointer,
        slot: Int
    ) -> UnsafeMutablePointer<Binding>? {
        var header = start.assumingMemoryBound(to: Header.self)
        if distance > 0 {
            guard header.pointee.layoutID == startLayout else { return nil }
            var remaining = distance
            repeat {
                guard let parent = header.pointee.parentHeader else { return nil }
                header = parent
                remaining -= 1
            } while remaining > 0
        }
        // The layout of the target is the starting one when the name is in the starting record.
        guard header.pointee.fixedLayout == targetLayout, let values = header.pointee.fixedValues else {
            return nil
        }
        return values + slot
    }

    func releaseReferences() {
        bindings = FastStringMap()
        imports = [:]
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

extension JSObject.Kind {
    /// How shapes treat the integer keys of the objects of this kind.
    var shapeClass: JSKindClass {
        switch self {
        case .function: .function
        case .array: .array
        case .string: .string
        case .arguments: .arguments
        case .typedArray: .typedArray
        case .ordinary, .error, .boolean, .number, .bigInt, .symbol, .date, .promise, .regExp, .arrayBuffer,
            .dataView:
            .ordinary
        }
    }
}

extension JSShapeKey {
    @inline(__always)
    init(_ key: JSPropertyKey) {
        switch key {
        case .string(let name): self = .string(name)
        case .symbol(let symbol): self = .symbol(symbol)
        }
    }
}

extension JSPropertyAttributes {
    init(_ property: JSProperty) {
        self.init(rawValue: 0)
        if property.enumerable { insert(.enumerable) }
        if property.configurable { insert(.configurable) }
        switch property.slot {
        case .data: break
        case .accessor:
            insert(.accessor)
            return
        case .host: insert(.host)
        }
        if property.writable { insert(.writable) }
    }
}

extension JSProperty {
    fileprivate init(slot: Slot, attributes: JSPropertyAttributes, sequence: Int) {
        self.init(
            slot: slot,
            writable: attributes.contains(.writable),
            enumerable: attributes.contains(.enumerable),
            configurable: attributes.contains(.configurable),
            sequence: sequence
        )
    }
}

/// The shape of an object, and the values of the properties that the shape describes.
///
/// Everything outside this file reads and writes stored properties through these methods. They keep
/// the slots and `shapeID` in step with the shape.
extension JSObject {
    /// Whether a cache may remember where objects with this shape have a property. Every property that
    /// this reads has an observer which refreshes `shapeID`.
    private var isCacheable: Bool {
        proxy == nil && !usesIntrinsicPrototype && realm != nil && hostProperties?.value == nil
    }

    private func refreshShapeID() { shapeID = isCacheable ? shape.id : 0 }

    /// The identity of the shape for a cache that is about to store it, or nil if it must not.
    ///
    /// - Parameter absence: The cache relies on a key that the object does not hold.
    func observedShapeID(absence: Bool) -> UInt32? {
        guard isCacheable, let id = shape.observedID(absence: absence) else { return nil }
        shapeID = id
        return id
    }

    /// Makes `realm` the realm of the object for good. An object that has stored nothing shares the
    /// shapes of the realm from then on.
    func enter(_ realm: JSRealm) {
        self.realm = realm
        if shape.flags.contains(.isDetachedRoot) { shape = realm.shapes.root(matching: shape) }
        refreshShapeID()
    }

    /// Gives the object a shape of its own, for objects that many keys come to or that change often.
    func useDictionaryProperties() {
        guard !shape.isDictionary else { return }
        shape = JSShapeTable.makeDictionary(from: shape)
        refreshShapeID()
    }

    var extensible: Bool { !shape.flags.contains(.nonExtensible) }

    /// Restricts the object and its stored properties, those with lazy values included.
    func restrictStored(_ integrity: JSIntegrity) {
        if let next = sharedShape(after: .integrity(integrity)) {
            shape = next
        } else {
            useDictionaryProperties()
            shape.apply(integrity)
        }
        refreshShapeID()
    }

    /// The shape after a transition, or nil if the object needs a dictionary for it.
    @inline(__always)
    private func sharedShape(after transition: JSTransition, origin: JSKeyOrigin = .fixed) -> JSShape? {
        guard !shape.isDictionary, let realm else { return nil }
        return realm.shapes.child(of: shape, transition, origin: origin)
    }

    // MARK: Slots

    /// The slots in use, which are valid until the object changes.
    var storedValues: UnsafeBufferPointer<JSValue> {
        UnsafeBufferPointer(start: slots, count: slots == nil ? 0 : Int(shape.slotCount))
    }

    @inline(__always)
    private func slot(_ index: UInt32) -> JSValue {
        assert(slots != nil && index < shape.slotCount, "the slot is not in use")
        return slots.unsafelyUnwrapped[Int(index)]
    }

    /// Replaces the value of a slot in use. The old value is released last.
    @inline(__always)
    private func storeSlot(_ index: UInt32, _ value: JSValue) {
        var value = value
        exchangeSlot(index, &value)
    }

    @inline(__always)
    private func exchangeSlot(_ index: UInt32, _ value: inout JSValue) {
        assert(slots != nil && index < shape.slotCount, "the slot is not in use")
        swap(&value, &slots.unsafelyUnwrapped[Int(index)])
    }

    private func growSlots(from count: Int, toHold needed: Int) {
        guard needed > JSSlotBuffer.capacity(of: slotClass) else { return }
        // Local copies keep every access to the two fields instantaneous, so none is checked at run time.
        var (buffer, sizeClass) = (slots, slotClass)
        JSSlotBuffer.grow(&buffer, &sizeClass, slotCount: count, toHold: needed)
        (slots, slotClass) = (buffer, sizeClass)
    }

    /// Makes room for the slots of `shape`, which had `count` before, and sets the new ones to
    /// undefined.
    private func fillSlots(from count: Int) {
        let needed = Int(shape.slotCount)
        growSlots(from: count, toHold: needed)
        if let slots, needed > count {
            (slots + count).initialize(repeating: .undefined, count: needed - count)
        }
    }

    /// Moves the values of a property out of its slots, which are undefined afterwards.
    private func takeSlots(of property: JSShapeProperty) -> (JSValue, JSValue) {
        var values = (JSValue.undefined, JSValue.undefined)
        guard let slots else { return values }
        swap(&values.0, &slots[Int(property.slot)])
        if property.attributes.contains(.accessor) { swap(&values.1, &slots[Int(property.slot) + 1]) }
        return values
    }

    /// The slots to expect in an object that this function constructs.
    var instanceSlots: Int { lazyUserFunctionNode.map { Int($0.instanceSlots) } ?? 0 }

    /// Makes room for `count` more values.
    func reserveSlots(_ count: Int) {
        let used = Int(shape.slotCount)
        growSlots(from: used, toHold: used + count)
    }

    /// Gives back reserved room if the object uses less than half of it.
    func trimSlots() {
        var (buffer, sizeClass) = (slots, slotClass)
        JSSlotBuffer.trim(&buffer, &sizeClass, slotCount: Int(shape.slotCount))
        if sizeClass != slotClass { (slots, slotClass) = (buffer, sizeClass) }
    }

    /// Gives an object that has stored nothing the shape `next`, which has one slot for each value.
    func initializeStored(_ next: JSShape, _ values: some Collection<JSValue>) {
        precondition(shape.isEmptyRoot && slots == nil && next.slotCount == values.count)
        assert(next.kindClass == shape.kindClass)
        slotClass = JSSlotBuffer.sizeClass(for: values.count)
        let buffer = JSSlotBuffer.allocate(slotClass)
        _ = UnsafeMutableBufferPointer(start: buffer, count: values.count).initialize(from: values)
        slots = buffer
        shape = next
        refreshShapeID()
    }

    /// Copies every property of `source` into an object that has none, by sharing its shape. Returns
    /// false, with nothing copied, if one of them could need more than its value or the shape belongs
    /// to one object only.
    func shareStored(of source: JSObject) -> Bool {
        let next = source.shape
        guard shape.isEmptyRoot, shape.kindClass == .ordinary, next.kindClass == .ordinary,
            next.flags.contains(.allPlain), next.flags.isDisjoint(with: [.dictionary, .nonExtensible]),
            source.shapeID != 0, source.hostProperties == nil, hostProperties == nil,
            let realm, source.realm === realm
        else { return false }
        let values = source.storedValues
        growSlots(from: 0, toHold: values.count)
        if let slots, let start = values.baseAddress { slots.initialize(from: start, count: values.count) }
        shape = next
        refreshShapeID()
        return true
    }

    // MARK: Reading

    /// The property at an index of the shape. Nil for a lazy one without a value.
    private func property(at index: Int) -> JSProperty? {
        let stored = shape.property(at: index)
        if stored.attributes.contains(.lazy) { return lazyFunctionProperty(at: index, stored) }
        return property(stored)
    }

    private func property(_ stored: JSShapeProperty) -> JSProperty {
        func object(_ value: JSValue) -> JSObject? {
            if case .object(let object) = value { return object }
            return nil
        }
        let value = slot(stored.slot)
        let content: JSProperty.Slot
        if stored.attributes.contains(.accessor) {
            content = .accessor(getter: object(value), setter: object(slot(stored.slot + 1)))
        } else if stored.attributes.contains(.host), case .number(let index) = value, let hostProperties {
            content = .host(hostProperties.accessor(at: Int(index)))
        } else {
            content = .data(value)
        }
        return JSProperty(slot: content, attributes: stored.attributes, sequence: Int(stored.sequence))
    }

    /// The property that is stored under a key. Nil for one whose value has not been created.
    func storedProperty(_ key: JSPropertyKey) -> JSProperty? {
        guard let index = shape.index(of: JSShapeKey(key)) else { return nil }
        let stored = shape.property(at: index)
        return stored.attributes.contains(.lazy) ? nil : property(stored)
    }

    /// The own property `name` of an object for which `storesName` holds.
    @inline(__always)
    func packedProperty(_ name: JSString, _ packed: PackedASCII) -> JSProperty? {
        if let index = shape.index(packed: packed) { return property(at: index) }
        guard hostProperties?.lazy != nil else { return nil }
        return materializeLazyProperty(name, packed: packed)
    }

    /// The own property `name` of an object for which `storesName` holds, after creating its value.
    /// It is lazy only if each lookup makes the value anew.
    func createdProperty(_ name: JSString, _ packed: PackedASCII?) -> JSShapeProperty? {
        if let index = storedIndex(name, packed) {
            // Creating the value changes the shape, but not the index.
            if shape.property(at: index).attributes.contains(.lazy) { _ = property(at: index) }
            return shape.property(at: index)
        }
        guard hostProperties?.lazy != nil, materializeLazyProperty(name, packed: packed) != nil,
            let index = storedIndex(name, packed)
        else { return nil }
        return shape.property(at: index)
    }

    /// The stored property under a key, if the object exposes that one.
    func exposedProperty(_ key: JSShapeKey) -> JSShapeProperty? {
        guard let index = shape.index(of: key) else { return nil }
        if case .string(let name) = key {
            guard exposesStored(name.packedASCII) else { return nil }
        } else if proxy != nil {
            return nil
        }
        return shape.property(at: index)
    }

    /// The value of a slot that was found on an object of the same shape. Debug builds check that it
    /// still belongs to `name`, when that is given.
    @inline(__always)
    func cachedValue(at slot: UInt32, of name: @autoclosure () -> JSString? = nil) -> JSValue {
        assert(holds(slot, name()), "the property has moved")
        return self.slot(slot)
    }

    /// The setter, or undefined, of an accessor whose slot was found on an object of the same shape.
    @inline(__always)
    func cachedSetter(at slot: UInt32, of name: JSString) -> JSValue {
        assert(holds(slot, name), "the property has moved")
        return self.slot(slot + 1)
    }

    private func holds(_ slot: UInt32, _ name: JSString?) -> Bool {
        guard let name else { return true }
        guard let index = shape.index(of: .string(name)) else { return false }
        return shape.property(at: index).slot == slot && exposesStored(name.packedASCII)
    }

    /// The value of a stored data property.
    @inline(__always)
    func storedData(packed: PackedASCII) -> JSValue? {
        guard let index = shape.index(packed: packed) else { return nil }
        return storedData(at: index)
    }

    @inline(__always)
    private func storedData(at index: Int) -> JSValue? {
        let property = shape.property(at: index)
        return property.attributes.isData ? slot(property.slot) : nil
    }

    /// The value of the own data property that `storedData` finds, if the object exposes that one.
    @inline(__always)
    func ownData(packed: PackedASCII) -> JSValue? {
        guard let index = shape.index(packed: packed), exposesStored(packed) else { return nil }
        return storedData(at: index)
    }

    @inline(__always)
    func fastOwnDataValue(_ identifier: JSIdentifier) -> JSValue? {
        guard let index = storedIndex(identifier), exposesStored(identifier.packed) else { return nil }
        return storedData(at: index)
    }

    @inline(__always)
    private func storedIndex(_ identifier: JSIdentifier) -> Int? {
        if let packed = identifier.packed { return shape.index(packed: packed) }
        return shape.index(of: .string(identifier.longKey ?? JSString(identifier.name)))
    }

    /// `packed` is the packed form of `name`, or nil when it has none.
    @inline(__always)
    private func storedIndex(_ name: JSString, _ packed: PackedASCII?) -> Int? {
        if let packed { return shape.index(packed: packed) }
        return shape.index(of: .string(name))
    }

    // MARK: Names

    /// Whether integer keys are stored under their decimal spelling. The other kinds have them, or
    /// their values, in other places.
    @inline(__always)
    var storesIntegerNames: Bool { shape.kindClass == .ordinary || shape.kindClass == .function }

    /// Whether a property that is stored under a name is the one that scripts see. A proxy asks its
    /// traps instead. Some kinds have their elements and length, or the present value of a parameter,
    /// in another place.
    ///
    /// `packed` is the packed form of the name, or nil when it has none.
    @inline(__always)
    private func exposesStored(_ packed: PackedASCII?) -> Bool {
        guard proxy == nil else { return false }
        if storesIntegerNames { return true }
        // A name without a packed form is no index and not `length`.
        guard let packed else { return shape.kindClass != .typedArray }
        switch shape.kindClass {
        case .ordinary, .function: return true
        case .array, .string:
            return !packed.startsWithDigit && !JSInterpreter.packedEqual(packed, .length)
        case .arguments: return !packed.startsWithDigit
        case .typedArray: return !packed.mayBeNumeric
        }
    }

    /// Whether the own property with a name, if there is one, is a stored one or a lazy one, which is
    /// stored on its first use. Otherwise a trap, the host or the kind of the object can supply it.
    @inline(__always)
    func storesName(_ packed: PackedASCII?) -> Bool {
        hostProperties?.value == nil && exposesStored(packed)
    }

    /// Whether a name that is not stored is not an own property either.
    @inline(__always)
    private func lacksUnstoredName(_ packed: PackedASCII?) -> Bool {
        hostProperties?.lazy == nil && storesName(packed)
    }

    /// Whether a string key that is not stored is not an own property either.
    var storesEveryNamedProperty: Bool {
        proxy == nil && storesIntegerNames && hostProperties?.value == nil && hostProperties?.lazy == nil
    }

    /// Whether the object has an own property. Nil when the ordinary property machinery must decide.
    @inline(__always)
    func fastContainsOwn(_ identifier: JSIdentifier) -> Bool? {
        if storedIndex(identifier) != nil { return true }
        return lacksUnstoredName(identifier.packed) ? false : nil
    }

    @inline(__always)
    func fastContainsOwn(_ key: JSPropertyKey) -> Bool? {
        guard case .string(let name) = key else { return nil }
        let packed = name.packedASCII
        if storedIndex(name, packed) != nil { return true }
        return lacksUnstoredName(packed) ? false : nil
    }

    /// Whether assigning `name` on an object that inherits from this one may shadow the property that
    /// this object has. True without one, and nil when the ordinary property machinery must decide.
    @inline(__always)
    func allowsShadowing(_ name: JSString, _ packed: PackedASCII?) -> (found: Bool, allowed: Bool)? {
        guard lacksUnstoredName(packed) else { return nil }
        guard let index = storedIndex(name, packed) else { return (false, true) }
        let attributes = shape.property(at: index).attributes
        return (true, attributes.isData && attributes.contains(.writable))
    }

    // MARK: Writing

    /// Changes the value of an own writable data property whose slot was found on an object of the same
    /// shape. The old value is released last.
    @inline(__always)
    func replaceCachedData(at slot: UInt32, of name: JSString, _ value: JSValue) {
        assert(holds(slot, name) && holdsWritableData(name), "the property has changed")
        storeSlot(slot, value)
    }

    private func holdsWritableData(_ name: JSString) -> Bool {
        guard let index = shape.index(of: .string(name)) else { return false }
        let attributes = shape.property(at: index).attributes
        return attributes.isData && attributes.contains(.writable)
    }

    /// Adds a plain property that turned an object of the same shape into one of the shape `next`.
    @inline(__always)
    func appendCachedData(_ name: JSString, _ value: JSValue, reaching next: JSShape) {
        assert(next.parent === shape && next.transition == .add(.string(name), .plain), "another property")
        let count = Int(shape.slotCount)
        growSlots(from: count, toHold: count + 1)
        (slots.unsafelyUnwrapped + count).initialize(to: value)
        shape = next
        // The shape had an identity, so the object is one that caches may use.
        shapeID = next.id
    }

    /// What an attempt to assign an own property without the ordinary property machinery came to.
    enum FastStore {
        case stored
        /// The object can gain the property, if no prototype objects.
        case absent
        /// Nothing has changed, and the ordinary property machinery must decide.
        case undecided
    }

    /// Changes the value of an own writable data property.
    @inline(__always)
    func replaceData(_ name: JSString, packed: PackedASCII?, _ value: JSValue) -> FastStore {
        guard storesName(packed) else { return .undecided }
        guard let index = storedIndex(name, packed) else {
            return hostProperties?.lazy == nil && extensible ? .absent : .undecided
        }
        return replaceData(at: index, value) ? .stored : .undecided
    }

    @inline(__always)
    private func replaceData(at index: Int, _ value: JSValue) -> Bool {
        let property = shape.property(at: index)
        guard property.attributes.isData, property.attributes.contains(.writable) else { return false }
        storeSlot(property.slot, value)
        return true
    }

    @inline(__always)
    func fastSetOwnData(_ identifier: JSIdentifier, _ value: JSValue) -> Bool {
        guard storesName(identifier.packed), let index = storedIndex(identifier) else { return false }
        return replaceData(at: index, value)
    }

    /// Whether the object is extensible and certain to lack a property.
    func canAppendData(_ name: JSString, _ packed: PackedASCII?) -> Bool {
        extensible && lacksUnstoredName(packed) && storedIndex(name, packed) == nil
    }

    /// Adds a plain property that the object lacks.
    func appendData(_ name: JSString, _ value: JSValue, origin: JSKeyOrigin = .fixed) {
        addStored(.string(name), .plain, origin: origin, value)
    }

    /// Adds a property that the object lacks. The second value is the setter of an accessor.
    private func addStored(
        _ key: JSShapeKey,
        _ attributes: JSPropertyAttributes,
        sequence: Int32? = nil,
        origin: JSKeyOrigin,
        _ value: JSValue,
        _ second: JSValue = .undefined
    ) {
        let count = Int(shape.slotCount)
        if sequence == nil, let next = sharedShape(after: .add(key, attributes), origin: origin) {
            growSlots(from: count, toHold: Int(next.slotCount))
            let added = slots.unsafelyUnwrapped + count
            added.initialize(to: value)
            if attributes.contains(.accessor) { (added + 1).initialize(to: second) }
            shape = next
        } else {
            useDictionaryProperties()
            let slot = shape.add(key, attributes, sequence: sequence).slot
            fillSlots(from: count)
            storeSlot(slot, value)
            if attributes.contains(.accessor) { storeSlot(slot + 1, second) }
        }
        refreshShapeID()
    }

    /// Gives a stored property other attributes and another value. The second value is the setter of an
    /// accessor.
    private func configureStored(
        _ index: Int,
        _ attributes: JSPropertyAttributes,
        _ value: JSValue,
        _ second: JSValue = .undefined
    ) {
        let previous = shape.property(at: index)
        let source = takeSource(of: previous, at: index)
        if previous.attributes != attributes {
            let count = Int(shape.slotCount)
            if let next = sharedShape(after: .configure(index: Int32(index), attributes)) {
                shape = next
            } else {
                useDictionaryProperties()
                shape.configure(index, attributes)
            }
            fillSlots(from: count)
            refreshShapeID()
        }
        let slot = shape.property(at: index).slot
        let moved = slot == previous.slot ? (.undefined, .undefined) : takeSlots(of: previous)
        var replaced = (value, second)
        exchangeSlot(slot, &replaced.0)
        if attributes.contains(.accessor) { exchangeSlot(slot + 1, &replaced.1) }
        // Released when the object is consistent again.
        withExtendedLifetime((source, moved, replaced)) {}
    }

    /// Takes what the object keeps for a property outside its slots.
    private func takeSource(of property: JSShapeProperty, at index: Int) -> JSAccessor? {
        if property.attributes.contains(.lazy) { forgetLazyValue(of: shape.key(at: index)) }
        guard property.attributes.contains(.host), case .number(let accessor) = slot(property.slot) else {
            return nil
        }
        return hostProperties?.removeAccessor(at: Int(accessor))
    }

    /// Adds or replaces a stored property. A property that exists keeps its place in creation order.
    /// A new one takes `sequence`, if that was reserved for it, and otherwise comes last.
    func setStored(
        _ key: JSPropertyKey,
        _ property: JSProperty,
        sequence: Int32? = nil,
        origin: JSKeyOrigin = .fixed
    ) {
        func values() -> (JSValue, JSValue) {
            switch property.slot {
            case .data(let value): (value, .undefined)
            case .accessor(let getter, let setter):
                (getter.map(JSValue.object) ?? .undefined, setter.map(JSValue.object) ?? .undefined)
            case .host(let accessor):
                (.number(Double(ensureHostProperties().add(accessor))), .undefined)
            }
        }
        let key = JSShapeKey(key)
        let attributes = JSPropertyAttributes(property)
        guard let index = shape.index(of: key) else {
            let (value, second) = values()
            addStored(key, attributes, sequence: sequence, origin: origin, value, second)
            return
        }
        let (value, second) = values()
        configureStored(index, attributes, value, second)
    }

    func removeStored(_ key: JSPropertyKey) {
        guard let index = shape.index(of: JSShapeKey(key)) else { return }
        let property = shape.property(at: index)
        // Released when the object is consistent again.
        let source = takeSource(of: property, at: index)
        let values = takeSlots(of: property)
        if let previous = shape.parent(removing: index) {
            if let slots {
                let kept = Int(previous.slotCount)
                (slots + kept).deinitialize(count: Int(shape.slotCount) - kept)
            }
            shape = previous
        } else {
            useDictionaryProperties()
            shape.remove(index)
        }
        refreshShapeID()
        withExtendedLifetime((source, values)) {}
    }

    // MARK: Enumeration

    /// Visits the stored properties in creation order, without those whose value has not been created.
    /// `body` must not change the stored properties of this object.
    func forEachStored(_ body: (JSPropertyKey, JSProperty) throws -> Void) rethrows {
        try shape.forEachProperty { key, stored in
            guard !stored.attributes.contains(.lazy) else { return }
            switch key {
            case .string(let name): try body(.string(name), property(stored))
            case .symbol(let symbol): try body(.symbol(symbol), property(stored))
            case .privateName: break
            }
        }
    }

    /// Whether the shape has a string key.
    @inline(__always)
    var hasStoredNames: Bool { shape.flags.contains(.hasNames) }

    @inline(__always)
    var hasStoredSymbols: Bool { shape.flags.contains(.hasSymbols) }

    /// Whether an array index may be the key of a stored property.
    var mayHoldIndexKeys: Bool { shape.flags.contains(.mayHoldIndexKeys) }

    /// Reports the references that stored properties hold.
    func visitStored(_ graph: inout JSReferenceGraph) {
        for value in storedValues { graph.visit(value) }
    }
}

extension JSObject {
    /// The slots taken from an object. Whoever has this value calls `destroy` once.
    struct StoredValues {
        private let slots: UnsafeMutablePointer<JSValue>?
        private let count: Int
        private let sizeClass: UInt8

        /// Leaves the object with a shape that has no values, so it either is being destroyed or gets
        /// another shape.
        init(taking object: JSObject) {
            slots = object.slots
            count = Int(object.shape.slotCount)
            sizeClass = object.slotClass
            object.slots = nil
            object.slotClass = 0
        }

        func destroy() {
            if let slots { JSSlotBuffer.destroy(slots, sizeClass, initialized: count) }
        }
    }

    /// The stored values and the callable of an object that holds no other references.
    struct PropertyRemains {
        private let storedValues: StoredValues
        private var callable: JSCallable?

        init(taking object: JSObject) {
            storedValues = StoredValues(taking: object)
            swap(&callable, &object.callable)
        }

        /// Releases the stored values, which nothing does when this value goes away.
        func destroy() { storedValues.destroy() }
    }

    /// The references an object holds to other script values, and to the records that hold more.
    /// A record moves whole: destroying it inside the drain loop releases its contents at the
    /// same constant depth.
    struct Remains {
        private var storedValues: StoredValues
        var privateElements = [JSPrivateName: JSProperty]()
        var elements = JSDenseElements()
        private var hostProperties: HostProperties?
        var prototype: JSObject?
        var homeObject: JSObject?
        var primitive: JSValue?
        var callable: JSCallable?
        var parameterScope: JSScope?
        var hostState: AnyObject?
        var captures: (any JSReferenceHolder)?
        var builtinSlots: BuiltinSlots?
        var typedArray: JSTypedArray?
        var proxy: JSProxy?

        /// Takes the references out of `object`. Returns nil for an object that holds none.
        init?(taking object: JSObject) {
            guard
                object.slots != nil || !object.privateElements.isEmpty || !object.elements.isEmpty
                    || object.prototype != nil || object.homeObject != nil || object.primitive != nil
                    || object.callable != nil || object.parameterScope != nil
                    || object.hostState != nil || object.captures != nil
                    || object.builtinSlots != nil || object.hostProperties != nil
                    || object.typedArray != nil || object.proxy != nil
            else { return nil }
            storedValues = StoredValues(taking: object)
            swap(&privateElements, &object.privateElements)
            swap(&elements, &object.elements)
            prototype = object.prototypeRef?.takeRetainedValue()
            object.prototypeRef = nil
            swap(&homeObject, &object.homeObject)
            swap(&primitive, &object.primitive)
            swap(&callable, &object.callable)
            swap(&parameterScope, &object.parameterScope)
            swap(&hostState, &object.hostState)
            swap(&captures, &object.captures)
            swap(&hostProperties, &object.hostProperties)
            swap(&builtinSlots, &object.builtinSlots)
            swap(&typedArray, &object.typedArray)
            swap(&proxy, &object.proxy)
        }

        /// Releases the stored values, which nothing does when this value goes away.
        func destroy() { storedValues.destroy() }
    }
}

extension JSScope {
    /// The references a scope holds to other script values.
    struct Remains {
        var parent: JSScope?
        var bindings = FastStringMap<JSString, Binding>()
        var imports: [JSString: ImportTarget] = [:]
        var resources: [JSDisposableResource] = []
        var object: JSObject?
        var thisValue: JSValue?
        var importMeta: JSObject?
        var function: JSObject?
        var newTarget: JSObject?

        /// Takes the references out of `scope`. Returns nil for a scope that holds none.
        init?(taking scope: JSScope) {
            guard
                scope.parentStorage != nil || !scope.bindings.isEmpty || !scope.resources.isEmpty
                    || scope.objectStorage != nil || scope.thisValue != nil || scope.importMeta != nil
                    || scope.function != nil || scope.newTarget != nil
            else { return nil }
            swap(&parent, &scope.parentStorage)
            scope.header.pointee.parentRaw = nil
            scope.header.pointee.parentHeader = nil
            swap(&bindings, &scope.bindings)
            swap(&imports, &scope.imports)
            swap(&resources, &scope.resources)
            swap(&object, &scope.objectStorage)
            scope.objectRaw = nil
            swap(&thisValue, &scope.thisValue)
            swap(&importMeta, &scope.importMeta)
            swap(&function, &scope.function)
            swap(&newTarget, &scope.newTarget)
        }
    }
}
