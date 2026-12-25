import Foundation
import Synchronization

struct JSAccessor {
    let getter: () -> JSValue
    let setter: ((JSValue) -> Void)?
}

struct JSProperty: FastMapStoredValue {
    static var fastMapEmpty: JSProperty { JSProperty(slot: .data(.undefined)) }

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

    /// Stored without an observer, so every access is instantaneous and needs no
    /// exclusivity check at run time.
    private var storedKind: Kind
    var kind: Kind {
        @inline(__always) get { storedKind }
        set {
            guard newValue != storedKind else { return }
            storedKind = newValue
            updateSupportsPackedLookup()
            baseShapeID &+= 1
        }
    }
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
    var realm: JSRealm?
    var prototype: JSObject? {
        didSet {
            if prototype !== oldValue { baseShapeID &+= 1 }
        }
    }
    private var hostProperties: HostProperties? {
        didSet {
            updateSupportsPackedLookup()
            baseShapeID &+= 1
        }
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

        init(
            keys: (() -> [String])? = nil,
            value: ((String) -> JSValue?)? = nil,
            writable: Bool = false,
            operations: HostOperations? = nil,
            lazy: LazyPropertyTable? = nil
        ) {
            self.keys = keys
            self.value = value
            self.writable = writable
            self.operations = operations
            self.lazy = lazy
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
    private var storage = FastStringMap<JSString, JSProperty>()
    /// Properties keyed by symbols. They share the creation sequence of `storage`.
    private var symbolStorage = [JSSymbol: JSProperty]()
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
        didSet {
            updateSupportsPackedLookup()
            baseShapeID &+= 1
        }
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
    private var nextSequence = 0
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
    /// Own `length`, `name` and `prototype` properties of a function that have
    /// not yet been stored. Bits: 1 length, 2 name, 4 prototype.
    private var lazyFunctionBits: UInt8 = 0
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
    /// Packed into the padding before `lazyFunctionSequenceBase` so `JSObject` size does not grow.
    private var lazyBuiltinLength: UInt16 = 0
    private var lazyFunctionSequenceBase: Int32 = 0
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

    /// Registers a user function's not-yet-visible intrinsic own properties. Their
    /// creation sequence is reserved now so enumeration keeps the specification order.
    func configureLazyFunctionProperties(prototypeBase: JSObject?) {
        var bits: UInt8 = 1 | 2
        if prototypeBase != nil { bits |= 4 }
        lazyFunctionBits = bits
        lazyFunctionSequenceBase = Int32(nextSequence)
        nextSequence += bits.nonzeroBitCount
        lazyPrototypeBase = prototypeBase
    }

    /// Registers a built-in function's not-yet-materialized `length` and `name`
    /// properties while reserving their specification enumeration order.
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
        lazyFunctionBits = 1 | 2
        lazyFunctionSequenceBase = Int32(nextSequence)
        nextSequence += 2
    }

    @inline(__always) private func lazySequence(for bit: UInt8) -> Int32 {
        lazyFunctionSequenceBase + Int32(bit.trailingZeroBitCount)
    }

    @inline(__always) private func hasLazyFunctionProperty(_ key: JSString) -> Bool {
        guard kind == .function, lazyFunctionBits != 0 else { return false }
        if key == Self.lazyLengthKey { return lazyFunctionBits & 1 != 0 }
        if key == Self.lazyNameKey { return lazyFunctionBits & 2 != 0 }
        if key == Self.lazyPrototypeKey { return lazyFunctionBits & 4 != 0 }
        return false
    }

    @inline(__always) func overrideLazyFunctionName(_ name: JSString) -> Bool {
        guard kind == .function, lazyFunctionBits & 2 != 0 else { return false }
        lazyFunctionNameValue = name
        return true
    }

    /// Moves all remaining intrinsic function properties into storage. Used before
    /// integrity levels rewrite stored property attributes.
    func materializeLazyFunctionProperties() {
        guard kind == .function, lazyFunctionBits != 0 else { return }
        let bits = lazyFunctionBits
        if bits & 4 != 0 {
            _ = ownProperty(Self.lazyPrototypeKey)
        }
        if bits & 1 != 0, let value = lazyLengthValue() {
            lazyFunctionBits &= ~1
            setStored(
                .string(Self.lazyLengthKey),
                JSProperty(slot: .data(value), writable: false, enumerable: false),
                sequence: lazySequence(for: 1)
            )
        }
        if bits & 2 != 0, let name = lazyNameValue() {
            lazyFunctionNameValue = nil
            lazyFunctionBits &= ~2
            setStored(
                .string(Self.lazyNameKey),
                JSProperty(slot: .data(.string(name)), writable: false, enumerable: false),
                sequence: lazySequence(for: 2)
            )
        }
    }

    /// Registers a table of lazy own-property descriptors backed by a shared schema.
    /// Properties are stored on first descriptor/value access while
    /// preserving the creation order reserved at registration time.
    func defineLazyProperties(
        schema: JSLazyPropertySchema,
        materialize: @escaping (Int) -> JSProperty?
    ) {
        guard !schema.keys.isEmpty else { return }
        let table = LazyPropertyTable(
            schema: schema,
            sequenceBase: Int32(nextSequence),
            materialize: materialize
        )
        nextSequence += schema.keys.count
        for case .string(let existingKey) in storedKeys {
            if let index = schema.indexByKey[existingKey] { table.markResolved(index) }
        }
        if let hostProperties {
            if var tail = hostProperties.lazy {
                while let next = tail.next { tail = next }
                tail.next = table
            } else {
                hostProperties.lazy = table
            }
        } else {
            hostProperties = HostProperties(lazy: table)
        }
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
        if hostProperties.keys == nil && hostProperties.value == nil {
            self.hostProperties = nil
        }
    }
    /// The script values a builtin function works with. Its closure reaches them through this
    /// record, which the cycle pass can enumerate, and holds no strong reference of its own.
    var captures: (any JSReferenceHolder)?
    /// The `[[HomeObject]]` of a method, where its `super` references start their lookup.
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
        didSet {
            updateSupportsPackedLookup()
            baseShapeID &+= 1
        }
    }

    /// Named host properties and exotic own properties need ordinary Get.
    /// Static host descriptors can use the same packed key as their holder.
    private(set) var supportsPackedLookup = true

    /// Monotonic shape counter bumped when properties are added, deleted,
    /// reconfigured, rehashed, or structural slots (`kind`, `prototype`, `proxy`,
    /// `typedArray`, `hostProperties`) change. Not bumped by in-place data writes.
    private var baseShapeID: UInt64 = 0

    @inline(__always)
    var shapeID: UInt64 { baseShapeID &+ storage.structureVersion }

    @inline(__always)
    private func updateSupportsPackedLookup() {
        supportsPackedLookup =
            kind == .ordinary && proxy == nil && typedArray == nil && hostProperties?.value == nil
    }

    @inline(__always)
    func packedProperty(_ key: JSString, _ packed: PackedASCII) -> JSProperty? {
        if let stored = storage.lookupPacked(packed) { return stored }
        guard hostProperties?.lazy != nil else { return nil }
        return materializeLazyProperty(key, packed: packed)
    }

    /// Reads an own `.data` property value directly from `storage` without
    /// copying the containing `JSProperty`.
    @inline(__always)
    func packedDataValue(_ packed: PackedASCII) -> JSValue? {
        guard supportsPackedLookup else { return nil }
        return storage.packedDataValue(packed)
    }

    /// Updates an own writable `.data` property value directly inside `storage`
    /// without copying the containing `JSProperty`.
    @inline(__always)
    func setPackedDataValue(_ packed: PackedASCII, _ value: JSValue) -> Bool {
        guard supportsPackedLookup else { return false }
        return storage.setPackedDataValue(packed, value)
    }

    /// Resolves the current short-table slot index for `packed`.
    /// Callers caching this slot must validate `shapeID` before reusing it.
    @inline(__always)
    func slotIndex(for packed: PackedASCII) -> Int? {
        guard supportsPackedLookup else { return nil }
        return storage.slotIndex(for: packed)
    }

    /// Reads an own `.data` property value at a cached slot index.
    @inline(__always)
    func readPlainData(atSlot slot: Int) -> JSValue? {
        guard supportsPackedLookup else { return nil }
        return storage.readDataValue(atSlot: slot)
    }

    /// Writes an own writable `.data` property value at a cached slot index.
    @inline(__always)
    func writePlainData(atSlot slot: Int, _ value: JSValue) -> Bool {
        guard supportsPackedLookup else { return false }
        return storage.writeDataValue(atSlot: slot, value)
    }

    @inline(__always) func fastOwnDataValue(named name: String) -> JSValue? {
        guard supportsPackedLookup else { return nil }
        return storage.withValueRead(name) { property -> JSValue? in
            if case .data(let value) = property.pointee.slot { return value }
            return nil
        } ?? nil
    }

    @inline(__always) func fastOwnDataValue(_ identifier: JSIdentifier) -> JSValue? {
        guard supportsPackedLookup else { return nil }
        if let packed = identifier.packed {
            return storage.packedDataValue(packed)
        }
        return storage.withValueRead(identifier.name) { property -> JSValue? in
            if case .data(let value) = property.pointee.slot { return value }
            return nil
        } ?? nil
    }

    @inline(__always) func fastContainsOwn(_ identifier: JSIdentifier) -> Bool? {
        guard supportsPackedLookup else { return nil }
        if let packed = identifier.packed {
            if storage.containsPacked(packed) { return true }
        } else if storage.containsKey(JSString(identifier.name)) {
            return true
        }
        return hostProperties == nil ? false : nil
    }

    @inline(__always) func fastSetOwnData(_ identifier: JSIdentifier, _ value: JSValue) -> Bool {
        guard supportsPackedLookup else { return false }
        if let packed = identifier.packed {
            return storage.setPackedDataValue(packed, value)
        }
        var changed = false
        _ = storage.withValueResult(identifier.name) { property in
            if case .data = property.slot, property.writable {
                property.slot = .data(value)
                changed = true
            }
        }
        return changed
    }

    @inline(__always) func fastContainsOwnPacked(_ packed: PackedASCII) -> Bool {
        storage.containsPacked(packed)
    }

    /// Definitive own-property existence for an ordinary object with no
    /// exotic storage. Nil when the ordinary property machinery must decide.
    @inline(__always) func fastContainsOwn(_ key: JSPropertyKey) -> Bool? {
        guard supportsPackedLookup, case .string(let name) = key else { return nil }
        if storage.containsKey(name) { return true }
        return hostProperties == nil ? false : nil
    }

    /// `packed` is the packed form of `name`, or nil when it has none.
    @inline(__always)
    func fastSetOwnData(_ name: JSString, packed: PackedASCII?, _ value: JSValue) -> Bool {
        guard supportsPackedLookup else { return false }
        if let packed {
            return storage.setPackedDataValue(packed, value)
        }
        var changed = false
        _ = storage.withValue(name) { property in
            if case .data = property.slot, property.writable {
                property.slot = .data(value)
                changed = true
            }
        }
        return changed
    }

    /// Whether a string key missing from `storage` is definitely not an own property.
    @inline(__always) var storesEveryNamedProperty: Bool { supportsPackedLookup && hostProperties == nil }

    /// A method that an array without own named properties inherits. Nil when the
    /// ordinary property machinery must decide, as for `length` and an index.
    @inline(__always)
    func inheritedArrayMethod(_ packed: PackedASCII, from arrayPrototype: JSObject) -> JSValue? {
        guard kind == .array, proxy == nil, hostProperties == nil, !hasStoredNames,
            prototype === arrayPrototype, arrayPrototype.hostProperties == nil,
            !packed.startsWithDigit
        else { return nil }
        return arrayPrototype.storedData(packed: packed)
    }

    /// A data property that a primitive value inherits from this object, the prototype of its
    /// type. Nil when the ordinary property machinery must decide, as for an accessor.
    @inline(__always)
    func inheritedPrimitiveMember(_ packed: PackedASCII) -> JSValue? {
        guard hostProperties == nil else { return nil }
        return storedData(packed: packed)
    }

    /// An array whose elements all are plain data in `elements` and whose length can change.
    var isPlainArray: Bool {
        kind == .array && proxy == nil && !hasStoredNames && lengthWritable && elements.count == arrayLength
    }

    /// Whether assigning `name` on an object that inherits from this one may
    /// shadow the property. Nil when `storage` has no such property.
    @inline(__always) func storedPropertyAllowsShadowing(_ name: JSString, packed: PackedASCII?) -> Bool? {
        func isWritableData(_ property: UnsafePointer<JSProperty>) -> Bool {
            guard case .data = property.pointee.slot else { return false }
            return property.pointee.writable
        }
        if let packed { return storage.withValueRead(packed: packed, isWritableData) }
        return storage.withValueRead(name, isWritableData)
    }

    /// Adds an enumerable, writable and configurable property after the caller
    /// has established that `storage` holds every own property and lacks `name`.
    @inline(__always)
    func appendData(
        _ name: JSString,
        packed: PackedASCII?,
        _ value: JSValue,
        origin: JSKeyOrigin = .fixed
    ) {
        let property = JSProperty(slot: .data(value), sequence: nextSequence)
        nextSequence += 1
        if let packed { storage.insertAbsent(packed, property) } else { storage[name] = property }
    }

    deinit {
        // Most objects only hold script references in their properties
        // and callable. Move just those fields through the constant-depth
        // release queue. Primitive data needs no queue entry at all.
        func holdsObject(_ value: JSValue) -> Bool {
            if case .object = value { return true }
            return false
        }
        if symbolStorage.isEmpty, privateElements.isEmpty, mappedParameters.isEmpty,
            homeObject == nil, parameterScope == nil, hostState == nil, captures == nil,
            builtinSlots == nil, hostProperties == nil, typedArray == nil, proxy == nil,
            prototype == nil || prototype!.isIntrinsicPrototype,
            lazyPrototypeBase == nil || lazyPrototypeBase!.isIntrinsicPrototype,
            primitive.map(holdsObject) != true, !elements.contains(where: holdsObject)
        {
            if callable != nil || !storage.hasOnlyPrimitiveData() {
                JSRelease.discardProperties(of: self)
            }
            return
        }
        // Releasing a long chain of objects must not recurse once per link. See `JSRelease`.
        if let remains = Remains(taking: self) { JSRelease.discard(consume remains) }
    }

    /// Creates a plain JavaScript object for values exposed by the host.
    public init() {
        storedKind = .ordinary
        self.supportsPackedLookup = true
        self.usesIntrinsicPrototype = true
    }

    package convenience init(prototype: JSObject?) {
        self.init(prototype: prototype, kind: .ordinary)
    }

    init(prototype: JSObject?, kind: Kind) {
        storedKind = kind
        self.supportsPackedLookup = kind == .ordinary
        self.prototype = prototype
    }

    /// A function defined through the public host API. It receives no `this` value.
    init(hostFunction name: String, length: Int, body: @escaping ([JSValue]) throws -> JSValue) {
        storedKind = .function
        self.supportsPackedLookup = false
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
            lazy: hostProperties?.lazy
        )
    }

    /// Test for an inherited ordinary property without invoking getters,
    /// host callbacks or proxy traps. Stored prototype links are acyclic up
    /// to the first proxy.
    package func inheritsStoredProperty(_ name: String) -> Bool {
        let key = JSString(name)
        var current = prototype
        while let holder = current, holder.proxy == nil {
            if holder.storedProperty(.string(key)) != nil || holder.hasUnresolvedLazyProperty(key)
                || holder.hasLazyFunctionProperty(key)
            {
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
            lazy: hostProperties?.lazy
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

    func ownProperty(_ key: String) -> JSProperty? {
        ownProperty(JSString(key))
    }

    private func ownProperty(_ key: JSString) -> JSProperty? {
        if kind == .function, lazyFunctionBits != 0 {
            if key == Self.lazyLengthKey, lazyFunctionBits & 1 != 0, let value = lazyLengthValue() {
                return JSProperty(
                    slot: .data(value),
                    writable: false,
                    enumerable: false,
                    configurable: true,
                    sequence: Int(lazySequence(for: 1))
                )
            }
            if key == Self.lazyNameKey, lazyFunctionBits & 2 != 0, let name = lazyNameValue() {
                return JSProperty(
                    slot: .data(.string(name)),
                    writable: false,
                    enumerable: false,
                    configurable: true,
                    sequence: Int(lazySequence(for: 2))
                )
            }
            if key == Self.lazyPrototypeKey, lazyFunctionBits & 4 != 0, let node = lazyUserFunctionNode {
                let sequence = lazySequence(for: 4)
                let prototype = JSObject(prototype: lazyPrototypeBase, kind: .ordinary)
                realm?.register(prototype)
                if !node.isGenerator {
                    prototype.defineOwn("constructor", .hidden(.object(self)))
                }
                lazyFunctionBits &= ~4
                lazyPrototypeBase = nil
                let property = JSProperty(
                    slot: .data(.object(prototype)),
                    writable: true,
                    enumerable: false,
                    configurable: false,
                    sequence: Int(sequence)
                )
                setStored(.string(key), property, sequence: sequence)
                return property
            }
        }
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
        if let stored = storedProperty(.string(key)) { return stored }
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
        symbolStorage.sorted { $0.value.sequence < $1.value.sequence }.map(\.key)
    }

    /// Every own key in specification order: indexes, names, then symbols.
    func allOwnKeys() -> [JSPropertyKey] {
        ownStringKeys().map(JSPropertyKey.string) + ownSymbols().map(JSPropertyKey.symbol)
    }

    /// Install a fresh object's initial own properties in enumeration order.
    /// The template contains only consecutively numbered data properties.
    func initializeProperties(_ properties: FastStringMap<JSString, JSProperty>) {
        precondition(nextSequence == 0 && storage.isEmpty)
        let previous = shapeID
        storage = properties
        baseShapeID = previous &+ 1
        nextSequence = properties.count
    }

    /// Creates or replaces an own property without applying any validation.
    func defineOwn(_ key: String, _ property: JSProperty) {
        defineOwn(JSString(key), property)
    }

    private func defineOwn(_ key: JSString, _ property: JSProperty, origin: JSKeyOrigin = .fixed) {
        if kind == .function, lazyFunctionBits != 0 {
            var bit: UInt8 = 0
            if key == Self.lazyLengthKey {
                bit = 1
            } else if key == Self.lazyNameKey {
                bit = 2
            } else if key == Self.lazyPrototypeKey {
                bit = 4
            }
            if bit != 0, lazyFunctionBits & bit != 0 {
                let sequence = lazySequence(for: bit)
                lazyFunctionBits &= ~bit
                if bit == 2 { lazyFunctionNameValue = nil }
                if bit == 4 { lazyPrototypeBase = nil }
                setStored(.string(key), property, sequence: sequence, origin: origin)
                return
            }
        }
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
        if kind == .function, lazyFunctionBits != 0 {
            if key == Self.lazyLengthKey, lazyFunctionBits & 1 != 0 {
                lazyFunctionBits &= ~1
                return
            }
            if key == Self.lazyNameKey, lazyFunctionBits & 2 != 0 {
                lazyFunctionBits &= ~2
                lazyFunctionNameValue = nil
                return
            }
            if key == Self.lazyPrototypeKey, lazyFunctionBits & 4 != 0 {
                lazyFunctionBits &= ~4
                lazyPrototypeBase = nil
                return
            }
        }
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
            let name = JSString(String(position))
            appendData(name, packed: name.packedASCII, elements[position])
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
        for case .string(let name) in storedKeys {
            guard let index = JSObject.arrayIndex(name), index >= length,
                let property = storedProperty(.string(name))
            else { continue }
            if property.configurable { removeStored(.string(name)) } else { blocked = max(blocked, index) }
        }
        arrayLength = max(length, blocked + 1)
        return blocked < 0
    }

    /// Own property keys in specification order: indexes ascending, then names in creation order.
    func ownKeys() -> [String] { ownStringKeys().map(\.text) }

    func ownStringKeys() -> [JSString] {
        var indexes: [Int] = []
        var names: [(Int, JSString)] = []
        storage.forEachEntry { key, property in
            if let index = JSObject.arrayIndex(key) {
                indexes.append(index)
            } else {
                names.append((property.sequence, key))
            }
        }
        if kind == .function, lazyFunctionBits != 0 {
            let bits = lazyFunctionBits
            let base = Int(lazyFunctionSequenceBase)
            if bits & 1 != 0 { names.append((base, Self.lazyLengthKey)) }
            if bits & 2 != 0 { names.append((base + 1, Self.lazyNameKey)) }
            if bits & 4 != 0 { names.append((base + 2, Self.lazyPrototypeKey)) }
        }
        var table = hostProperties?.lazy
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
        names.sort { $0.0 < $1.0 }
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
        let previous = shapeID
        hostProperties = nil
        hostState = nil
        storage = FastStringMap()
        baseShapeID = previous &+ 1
        symbolStorage = [:]
        privateElements = [:]
        elements = JSDenseElements()
        prototype = nil
        callable = nil
        userNodeRaw = nil
        userClosureRaw = nil
        lazyFunctionBits = 0
        lazyBuiltinLength = 0
        lazyPrototypeBase = nil
        lazyFunctionNameValue = nil
        captures = nil
        homeObject = nil
        primitive = nil
        parameterScope = nil
        typedArray = nil
        collection?.removeAll()
        weakCollection?.removeAll()
        weakRef?.clear()
        finalizationRegistry?.releaseReferences()
        dateTimeFormat?.releaseReferences()
        promise?.releaseReferences()
        builtinSlots = nil
        proxy = nil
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
    /// The function this scope was created to call. Arrow functions and blocks leave it unset.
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
    /// Resolves an imported binding target, if `name` is one. Rare module path.
    func importedBinding(named name: String) -> (scope: JSScope, name: String)? {
        guard let binding = bindings[name], let imported = binding.imported else { return nil }
        return (imported.scope, imported.name)
    }
    func importedBinding(named identifier: JSIdentifier) -> (scope: JSScope, name: String)? {
        importedBinding(named: identifier.name)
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

/// The access to stored properties: those that are neither elements, nor computed on demand, nor lazy.
///
/// `packed` is the packed form of a name, or nil when it has none or when the caller has not
/// computed it. `origin` says where a key that may be new to the object came from.
extension JSObject {
    @inline(__always)
    func storedProperty(_ key: JSPropertyKey) -> JSProperty? {
        switch key {
        case .string(let name): storage[name]
        case .symbol(let symbol): symbolStorage[symbol]
        }
    }

    /// The value of a stored data property.
    @inline(__always)
    func storedData(packed: PackedASCII) -> JSValue? { storage.packedDataValue(packed) }

    /// Where a name is stored, for `storedData(at:expecting:)`.
    func storedIndex(packed: PackedASCII) -> Int? { storage.slotIndex(for: packed) }

    /// The value of the data property at an index from `storedIndex(packed:)`. Nil when another key,
    /// or none, is stored there now.
    @inline(__always)
    func storedData(at index: Int, expecting packed: PackedASCII) -> JSValue? {
        storage.dataValue(slot: index, expecting: packed)
    }

    /// Changes the value of a writable data property, or adds a plain property after the others.
    /// Returns false without side effects for an accessor and for a read-only property.
    func storeData(
        _ key: JSPropertyKey,
        packed: PackedASCII? = nil,
        _ value: JSValue,
        origin: JSKeyOrigin = .fixed
    ) -> Bool {
        if case .string(let name) = key, let packed = packed ?? name.packedASCII {
            if storage.setPackedDataValue(packed, value) { return true }
            guard !storage.containsPacked(packed) else { return false }
            appendData(name, packed: packed, value, origin: origin)
            return true
        }
        var property = JSProperty(slot: .data(value))
        if let existing = storedProperty(key) {
            guard case .data = existing.slot, existing.writable else { return false }
            property.enumerable = existing.enumerable
            property.configurable = existing.configurable
        }
        setStored(key, property, origin: origin)
        return true
    }

    /// Adds or replaces a stored property. `sequence` is its creation order when that was reserved
    /// earlier. Otherwise a property that exists keeps its own, and a new one comes last.
    func setStored(
        _ key: JSPropertyKey,
        _ property: JSProperty,
        sequence: Int32? = nil,
        origin: JSKeyOrigin = .fixed
    ) {
        var stored = property
        switch key {
        case .string(let name):
            if let sequence {
                stored.sequence = Int(sequence)
            } else if !storage.isEmpty, let existing = storage[name] {
                if case .data(let value) = property.slot,
                    case .data = existing.slot,
                    existing.writable == property.writable,
                    existing.enumerable == property.enumerable,
                    existing.configurable == property.configurable
                {
                    _ = storage.withValueResult(name) { $0.slot = .data(value) }
                    return
                }
                stored.sequence = existing.sequence
            } else {
                stored.sequence = takeSequence()
            }
            storage[name] = stored
        case .symbol(let symbol):
            stored.sequence = sequence.map(Int.init) ?? symbolStorage[symbol]?.sequence ?? takeSequence()
            symbolStorage[symbol] = stored
            baseShapeID &+= 1
        }
    }

    private func takeSequence() -> Int {
        defer { nextSequence += 1 }
        return nextSequence
    }

    /// Makes a stored property non-configurable and, if `frozen`, a data property read-only.
    func restrictStored(_ key: JSPropertyKey, frozen: Bool) {
        func restrict(_ property: inout JSProperty) {
            property.configurable = false
            if frozen, case .data = property.slot { property.writable = false }
        }
        switch key {
        case .string(let name):
            guard storage.withValue(name, restrict) else { return }
        case .symbol(let symbol):
            guard let index = symbolStorage.index(forKey: symbol) else { return }
            restrict(&symbolStorage.values[index])
        }
        baseShapeID &+= 1
    }

    func removeStored(_ key: JSPropertyKey) {
        switch key {
        case .string(let name): storage[name] = nil
        case .symbol(let symbol):
            if symbolStorage.removeValue(forKey: symbol) != nil { baseShapeID &+= 1 }
        }
    }

    /// Visits the names, then the symbols, each in no particular order. `body` must not change the
    /// stored properties of this object.
    func forEachStored(_ body: (JSPropertyKey, JSProperty) throws -> Void) rethrows {
        try storage.forEachEntry { try body(.string($0), $1) }
        for (symbol, property) in symbolStorage { try body(.symbol(symbol), property) }
    }

    /// The names, then the symbols, each in no particular order.
    var storedKeys: [JSPropertyKey] {
        var keys = storage.keys.map(JSPropertyKey.string)
        if hasStoredSymbols { keys.append(contentsOf: symbolStorage.keys.map(JSPropertyKey.symbol)) }
        return keys
    }

    /// Whether a string is the key of a stored property.
    @inline(__always)
    var hasStoredNames: Bool { !storage.isEmpty }

    /// The number of stored properties whose key is a string.
    var storedNameCount: Int { storage.count }

    @inline(__always)
    var hasStoredSymbols: Bool { !symbolStorage.isEmpty }

    /// Whether an array index may be the key of a stored property.
    var mayHoldIndexKeys: Bool { storage.keys.contains { JSObject.arrayIndex($0) != nil } }

    /// Makes room for `count` properties whose keys are strings.
    func reserveSlots(_ count: Int) { storage.reserveCapacity(count) }

    /// Reports the references that stored properties hold.
    func visitStored(_ graph: inout JSReferenceGraph) {
        if !storage.isEmpty {
            storage.claimStorage()
            storage.forEachValue { graph.visit($0) }
        }
        if !symbolStorage.isEmpty {
            symbolStorage.claimStorage()
            for property in symbolStorage.values { graph.visit(property) }
        }
    }
}

extension JSObject {
    /// The named properties and the callable of an object that holds no other references.
    struct PropertyRemains {
        private var storage = FastStringMap<JSString, JSProperty>()
        private var callable: JSCallable?

        init(taking object: JSObject) {
            swap(&storage, &object.storage)
            swap(&callable, &object.callable)
        }
    }

    /// The references an object holds to other script values, and to the records that hold more.
    /// A record moves whole: destroying it inside the drain loop releases its contents at the
    /// same constant depth.
    struct Remains {
        var storage = FastStringMap<JSString, JSProperty>()
        var symbolStorage = [JSSymbol: JSProperty]()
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
                !object.storage.isEmpty || !object.symbolStorage.isEmpty
                    || !object.privateElements.isEmpty || !object.elements.isEmpty
                    || object.prototype != nil || object.homeObject != nil || object.primitive != nil
                    || object.callable != nil || object.parameterScope != nil
                    || object.hostState != nil || object.captures != nil
                    || object.builtinSlots != nil || object.hostProperties != nil
                    || object.typedArray != nil || object.proxy != nil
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
            swap(&hostProperties, &object.hostProperties)
            swap(&builtinSlots, &object.builtinSlots)
            swap(&typedArray, &object.typedArray)
            swap(&proxy, &object.proxy)
        }
    }
}

extension JSScope {
    /// The references a scope holds to other script values.
    struct Remains {
        var parent: JSScope?
        var bindings = FastStringMap<JSString, Binding>()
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
