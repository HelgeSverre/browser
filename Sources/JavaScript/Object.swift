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
    /// Whether weak collections can have entries for the symbol, which end with it.
    let isWeakKey = Atomic(false)

    deinit {
        guard isWeakKey.load(ordering: .relaxed) else { return }
        let values = JSWeakKeys.end(Unmanaged.passUnretained(self).toOpaque())
        JSThreadHeap.release(values, ofWeakCollection: true)
    }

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
///
/// It is a symbol that no script can get hold of, so that an environment record can hold it as a value.
struct JSPrivateName: Hashable, Sendable {
    let symbol: JSSymbol

    init(_ name: String) { symbol = JSSymbol(name) }
    /// The name that a record of a class holds as `symbol`.
    init(of symbol: JSSymbol) { self.symbol = symbol }

    var name: String { symbol.label ?? "" }

    static func == (left: JSPrivateName, right: JSPrivateName) -> Bool { left.symbol === right.symbol }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(symbol)) }
}

/// The elements a class constructor installs on each instance.
final class JSClassElements {
    var privateMethods: [PrivateMethod] = []
    var fields: [Field] = []

    enum FieldKey {
        case property(JSPropertyKey)
        case `private`(JSPrivateName)
    }

    /// A private method or accessor.
    final class PrivateMethod {
        let name: JSPrivateName
        fileprivate(set) var slot: JSProperty.Slot
        fileprivate var addition = JSRememberedAddition()

        init(_ name: JSPrivateName, _ slot: JSProperty.Slot) {
            self.name = name
            self.slot = slot
        }

        /// Adds the other half of an accessor, or returns false if `other` is no such half.
        func merge(_ other: JSProperty.Slot) -> Bool {
            guard case .accessor(let getter, let setter) = slot,
                case .accessor(let newGetter, let newSetter) = other
            else { return false }
            slot = .accessor(getter: newGetter ?? getter, setter: newSetter ?? setter)
            return true
        }
    }

    struct Field {
        let key: FieldKey
        /// Nil if the field starts with `constant`.
        var initializer: JSObject?
        let constant: JSValue
        /// The initializer is an anonymous function, which takes the name of a computed key.
        let namesFunction: Bool
        fileprivate(set) var addition = JSRememberedAddition()

        init(
            key: FieldKey,
            initializer: JSObject?,
            constant: JSValue,
            namesFunction: Bool = false,
            addition: JSRememberedAddition = JSRememberedAddition()
        ) {
            self.key = key
            self.initializer = initializer
            self.constant = constant
            self.namesFunction = namesFunction
            self.addition = addition
        }
    }

    /// Clears references while retaining array capacities for pooling inside `JSRealm`.
    @inline(__always)
    func resetForPool() {
        if !privateMethods.isEmpty { privateMethods.removeAll(keepingCapacity: true) }
        if !fields.isEmpty {
            if fields.count == 1 {
                fields.removeLast()
            } else {
                fields.removeAll(keepingCapacity: true)
            }
        }
    }
}

/// What the last object that got an element of a class had for a shape before and after.
struct JSRememberedAddition {
    var before: UInt32 = .max
    /// The shape afterwards is alive while this is still the generation of the shape table.
    var generation: UInt32 = 0
    var after: Unmanaged<JSShape>?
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

typealias JSBuiltinBody = (JSInterpreter, JSValue, UnsafeBufferPointer<JSValue>, JSObject?) throws -> JSValue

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

/// A JavaScript object. Functions are instances of the subclass `JSFunction`, which adds what a call
/// needs. Every member here is `final`, so using an object involves no dynamic dispatch.
public class JSObject: CustomStringConvertible {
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

    struct Flags: OptionSet {
        let rawValue: UInt16
        static let lengthWritable = Flags(rawValue: 1)
        /// ECMAScript B.3.6, the [[IsHTMLDDA]] slot: the object acts like `undefined` in conditions,
        /// `typeof` and loose comparisons.
        static let htmlDDA = Flags(rawValue: 2)
        static let usesIntrinsicPrototype = Flags(rawValue: 4)
        static let refusesPrivateElements = Flags(rawValue: 8)
        /// A weak collection has had an entry for the object.
        static let weakKey = Flags(rawValue: 16)
        /// The interpreter retains the object, so releasing a reference to it cannot trigger nested
        /// object destruction.
        static let permanent = Flags(rawValue: 32)
        /// The object can be called: a function, or a proxy whose target was callable.
        static let callable = Flags(rawValue: 64)
        /// A callable proxy whose target was a constructor.
        static let constructsProxy = Flags(rawValue: 128)
        /// The registry of the realm has the object, or the interpreter keeps it.
        static let registered = Flags(rawValue: 256)
        /// A slot or an element holds an object, or did so before. Set before the first one is stored.
        static let holdsObjects = Flags(rawValue: 512)
        /// Pooled ordinary object retaining an uninitialized `slots` buffer of `slotClass` for reuse.
        static let pooledSlots = Flags(rawValue: 1024)
        /// Everything that says how the object is called.
        static let anyCall = Flags(rawValue: 64 | 128)
        // Bits 11...15 (`BuiltinSlotTag.mask = 0xF800`) store the active `BuiltinSlots` tag for `builtinSlotRef`.

        // Every object reads and sets flags. Without the optimizer, the versions of the standard library
        // go through many generic calls.
        @inline(__always)
        func contains(_ flag: Flags) -> Bool { rawValue & flag.rawValue == flag.rawValue }

        @inline(__always)
        mutating func set(_ flag: Flags, _ isSet: Bool = true) {
            self = Flags(rawValue: isSet ? rawValue | flag.rawValue : rawValue & ~flag.rawValue)
        }
    }

    // Every script value that is an object pays for these fields. Their order leaves no gaps, and
    // together with the header they take 80 bytes.

    final let kind: Kind
    private(set) final var slotClass: UInt8 = 0
    private final var flags: Flags = .lengthWritable
    /// The identity of `shape`, or 0 while a cache must not remember where this object has a property.
    private(set) final var shapeID: UInt32
    /// The keys, attributes and slots of the stored properties. It also says which realm the object
    /// belongs to.
    private(set) final var shape: JSShape
    /// Holds one reference, which a walk along the prototype chain need not count again.
    private(set) final var prototypeRef: Unmanaged<JSObject>?
    /// The values. If there is a buffer, the first `shape.slotCount` slots of it are initialized.
    /// Without one, every slot belongs to a lazy property.
    private final var slots: UnsafeMutablePointer<JSValue>?
    /// The length of an array and its dense prefix. Indexes past the prefix are stored properties.
    private(set) final var elements = JSDenseElements()

    /// Runtime-probed byte offsets of hot `JSObject` stored fields for JIT code generation.
    static func jitFieldOffsets() -> (
        kind: Int,
        kindArray: UInt8,
        kindFunction: UInt8,
        shapeID: Int,
        slots: Int,
        elements: Int,
        flags: Int,
        prototypeRef: Int
    ) {
        let shape = JSShapeTable.detachedRoot(.ordinary)
        let probe = JSObject(prototype: nil, kind: .ordinary, shape: shape)
        let arrayProbe = JSObject(prototype: nil, kind: .array, shape: shape)
        let fnProbe = JSNativeFunction(.released, length: 0, prototype: nil)
        let base = UnsafeRawPointer(Unmanaged.passUnretained(probe).toOpaque())
        let arrayBase = UnsafeRawPointer(Unmanaged.passUnretained(arrayProbe).toOpaque())
        let fnBase = UnsafeRawPointer(Unmanaged.passUnretained(fnProbe).toOpaque())
        let instanceSize = class_getInstanceSize(JSObject.self)
        var kindOffsets: [Int] = []
        for offset in 16..<instanceSize {
            if base.load(fromByteOffset: offset, as: UInt8.self)
                != arrayBase.load(fromByteOffset: offset, as: UInt8.self)
            {
                kindOffsets.append(offset)
            }
        }
        precondition(kindOffsets.count == 1, "expected unique JSObject.kind offset, found \(kindOffsets)")
        let kind = kindOffsets[0]
        let kindArray = arrayBase.load(fromByteOffset: kind, as: UInt8.self)
        let kindFunction = fnBase.load(fromByteOffset: kind, as: UInt8.self)
        let shapeID = withUnsafeMutablePointer(to: &probe.shapeID) { UnsafeRawPointer($0) - base }
        let slots = withUnsafeMutablePointer(to: &probe.slots) { UnsafeRawPointer($0) - base }
        let elements = withUnsafeMutablePointer(to: &probe.elements) { UnsafeRawPointer($0) - base }
        let flags = withUnsafeMutablePointer(to: &probe.flags) { UnsafeRawPointer($0) - base }
        let prototypeRef = withUnsafeMutablePointer(to: &probe.prototypeRef) { UnsafeRawPointer($0) - base }
        return (
            kind: kind,
            kindArray: kindArray,
            kindFunction: kindFunction,
            shapeID: shapeID,
            slots: slots,
            elements: elements,
            flags: flags,
            prototypeRef: prototypeRef
        )
    }
    private enum BuiltinSlotTag: UInt16 {
        static let mask: UInt16 = 0xF800

        case none = 0x0000
        case numberFormat = 0x0800
        case dateTimeFormat = 0x1000
        case intl = 0x1800
        case disposableStack = 0x2000
        case regExpIteration = 0x2800
        case arrayBuffer = 0x3000
        case dataView = 0x3800
        case classElements = 0x4000
        case iteration = 0x4800
        case generator = 0x5000
        case coroutine = 0x5800
        case collection = 0x6000
        case weakCollection = 0x6800
        case weakRef = 0x7000
        case finalizationRegistry = 0x7800
        case promise = 0x8000
        case iteratorHelper = 0x8800
        case wrappedIterator = 0x9000
        case synchronousIterator = 0x9800
        case enumeration = 0xA000
        case regExp = 0xA800
        case typedArray = 0xB000
        case proxy = 0xB800
        case temporal = 0xC000
    }

    /// The position that a cycle pass gave this object. It says nothing about any other pass.
    final var graphPosition: Int32 = 0
    /// Owns the single retained built-in record when `builtinSlotTagBits != 0`. Packing the tag in
    /// `flags` keeps `JSObject` at 80 bytes and lets hot proxy/collection checks read this pointer
    /// without constructing `BuiltinSlots`.
    private final var builtinSlotRef: Unmanaged<AnyObject>? = nil
    /// The values that few objects have.
    final var extra: JSObjectExtra?

    @inline(__always)
    private final var builtinSlotTagBits: UInt16 {
        flags.rawValue & BuiltinSlotTag.mask
    }

    @inline(__always)
    private final func hasBuiltinSlot(_ tag: BuiltinSlotTag) -> Bool {
        builtinSlotTagBits == tag.rawValue
    }

    @inline(__always)
    private final func setBuiltinSlot(_ record: AnyObject, tag: BuiltinSlotTag) {
        builtinSlotRef = .passRetained(record)
        flags = Flags(rawValue: (flags.rawValue & ~BuiltinSlotTag.mask) | tag.rawValue)
    }

    @inline(__always)
    private final func takeBuiltinSlotRef() -> Unmanaged<AnyObject>? {
        let previous = builtinSlotRef
        builtinSlotRef = nil
        flags = Flags(rawValue: flags.rawValue & ~BuiltinSlotTag.mask)
        return previous
    }

    /// The active built-in internal slot record, if any. Backed by `builtinSlotRef` and the 5-bit
    /// tag in `flags`.
    private(set) final var builtinSlots: BuiltinSlots? {
        @inline(__always)
        get {
            let tag = builtinSlotTagBits
            guard tag != 0, let ref = builtinSlotRef else { return nil }
            let ptr = ref.toOpaque()
            switch tag {
            case BuiltinSlotTag.numberFormat.rawValue:
                return .numberFormat(Unmanaged<JSNumberFormatState>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.dateTimeFormat.rawValue:
                return .dateTimeFormat(
                    Unmanaged<JSDateTimeFormatState>.fromOpaque(ptr).takeUnretainedValue()
                )
            case BuiltinSlotTag.intl.rawValue:
                return .intl(Unmanaged<JSIntlRecord>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.disposableStack.rawValue:
                return .disposableStack(Unmanaged<JSDisposableStack>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.regExpIteration.rawValue:
                return .regExpIteration(Unmanaged<JSRegExpIteration>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.arrayBuffer.rawValue:
                return .arrayBuffer(Unmanaged<JSArrayBuffer>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.dataView.rawValue:
                return .dataView(Unmanaged<JSDataView>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.classElements.rawValue:
                return .classElements(Unmanaged<JSClassElements>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.iteration.rawValue:
                return .iteration(Unmanaged<JSIterationState>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.generator.rawValue:
                return .generator(Unmanaged<JSGeneratorExecution>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.coroutine.rawValue:
                return .coroutine(Unmanaged<JSCoroutine>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.collection.rawValue:
                return .collection(Unmanaged<JSCollection>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.weakCollection.rawValue:
                return .weakCollection(Unmanaged<JSWeakCollection>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.weakRef.rawValue:
                return .weakRef(Unmanaged<JSWeakRef>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.finalizationRegistry.rawValue:
                return .finalizationRegistry(
                    Unmanaged<JSFinalizationRegistry>.fromOpaque(ptr).takeUnretainedValue()
                )
            case BuiltinSlotTag.promise.rawValue:
                return .promise(Unmanaged<JSPromise>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.iteratorHelper.rawValue:
                return .iteratorHelper(Unmanaged<JSIteratorHelper>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.wrappedIterator.rawValue:
                return .wrappedIterator(Unmanaged<JSIteratorRecord>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.synchronousIterator.rawValue:
                return .synchronousIterator(
                    Unmanaged<JSIteratorRecord>.fromOpaque(ptr).takeUnretainedValue()
                )
            case BuiltinSlotTag.enumeration.rawValue:
                return .enumeration(Unmanaged<JSPropertyEnumeration>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.regExp.rawValue:
                return .regExp(Unmanaged<JSRegExpState>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.typedArray.rawValue:
                return .typedArray(Unmanaged<JSTypedArray>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.proxy.rawValue:
                return .proxy(Unmanaged<JSProxy>.fromOpaque(ptr).takeUnretainedValue())
            case BuiltinSlotTag.temporal.rawValue:
                return .temporal(Unmanaged<JSTemporalRecord>.fromOpaque(ptr).takeUnretainedValue())
            default:
                preconditionFailure("invalid built-in slot tag: \(tag)")
            }
        }
        set {
            // `RegExp.prototype.compile` gives an object another pattern.
            assert(
                builtinSlotTagBits == 0 || newValue == nil || hasBuiltinSlot(.regExp),
                "a built-in record is already installed"
            )
            let previous = takeBuiltinSlotRef()
            if let newValue {
                switch newValue {
                case .numberFormat(let record): setBuiltinSlot(record, tag: .numberFormat)
                case .dateTimeFormat(let record): setBuiltinSlot(record, tag: .dateTimeFormat)
                case .intl(let record): setBuiltinSlot(record, tag: .intl)
                case .temporal(let record): setBuiltinSlot(record, tag: .temporal)
                case .disposableStack(let record): setBuiltinSlot(record, tag: .disposableStack)
                case .regExpIteration(let record): setBuiltinSlot(record, tag: .regExpIteration)
                case .arrayBuffer(let record): setBuiltinSlot(record, tag: .arrayBuffer)
                case .dataView(let record): setBuiltinSlot(record, tag: .dataView)
                case .classElements(let record): setBuiltinSlot(record, tag: .classElements)
                case .iteration(let record): setBuiltinSlot(record, tag: .iteration)
                case .generator(let record): setBuiltinSlot(record, tag: .generator)
                case .coroutine(let record): setBuiltinSlot(record, tag: .coroutine)
                case .collection(let collection):
                    setBuiltinSlot(collection, tag: .collection)
                    collection.owner = .passUnretained(self)
                case .weakCollection(let collection):
                    setBuiltinSlot(collection, tag: .weakCollection)
                    collection.holder = .passUnretained(self)
                case .weakRef(let record): setBuiltinSlot(record, tag: .weakRef)
                case .finalizationRegistry(let record): setBuiltinSlot(record, tag: .finalizationRegistry)
                case .promise(let record): setBuiltinSlot(record, tag: .promise)
                case .iteratorHelper(let record): setBuiltinSlot(record, tag: .iteratorHelper)
                case .wrappedIterator(let record): setBuiltinSlot(record, tag: .wrappedIterator)
                case .synchronousIterator(let record): setBuiltinSlot(record, tag: .synchronousIterator)
                case .enumeration(let record): setBuiltinSlot(record, tag: .enumeration)
                case .regExp(let record): setBuiltinSlot(record, tag: .regExp)
                case .typedArray(let record): setBuiltinSlot(record, tag: .typedArray)
                case .proxy(let record): setBuiltinSlot(record, tag: .proxy)
                }
                if holdsRecord { registerInRealm() }
            }
            previous?.release()
        }
    }
    /// Unretained view of `.proxy(record)` in `builtinSlotRef` so proxy checks and trap lookups avoid
    /// copying/retaining `BuiltinSlots?`.
    final var proxyRef: Unmanaged<JSProxy>? {
        @inline(__always) get {
            guard hasBuiltinSlot(.proxy), let ref = builtinSlotRef else { return nil }
            return Unmanaged<JSProxy>.fromOpaque(ref.toOpaque())
        }
    }
    /// Unretained view of `.collection(record)` in `builtinSlotRef` so keyed collection direct calls
    /// avoid copying/retaining `BuiltinSlots?`.
    final var collectionRef: Unmanaged<JSCollection>? {
        @inline(__always) get {
            guard hasBuiltinSlot(.collection), let ref = builtinSlotRef else { return nil }
            return Unmanaged<JSCollection>.fromOpaque(ref.toOpaque())
        }
    }
    /// Unretained view of `.weakCollection(record)` in `builtinSlotRef` so weak collection direct calls
    /// avoid copying/retaining `BuiltinSlots?`.
    final var weakCollectionRef: Unmanaged<JSWeakCollection>? {
        @inline(__always) get {
            guard hasBuiltinSlot(.weakCollection), let ref = builtinSlotRef else { return nil }
            return Unmanaged<JSWeakCollection>.fromOpaque(ref.toOpaque())
        }
    }

    /// The realm that the object belongs to for good. Nil until a host object is first given to one.
    final var realm: JSRealm? { @inline(__always) get { shape.realm } }
    final var isRegistered: Bool { flags.contains(.registered) }
    /// Whether the object may hold script values other than its prototype and the closure of a function
    /// that a script defines. Only such an object can close a reference cycle, or has anything to empty
    /// when its realm ends, so the realm has to find no other one again.
    @inline(__always)
    final var needsRegistration: Bool {
        holdsObjects || extra != nil || holdsRecord || asFunction?.isNative == true
    }
    /// Whether there are built-in slots that may hold a script value. Collections without an object do not.
    @inline(__always)
    final var holdsRecord: Bool {
        switch builtinSlotTagBits {
        case 0: false
        case BuiltinSlotTag.collection.rawValue:
            Unmanaged<JSCollection>.fromOpaque(builtinSlotRef.unsafelyUnwrapped.toOpaque())
                ._withUnsafeGuaranteedRef { $0.holdsObjects }
        case BuiltinSlotTag.weakCollection.rawValue:
            Unmanaged<JSWeakCollection>.fromOpaque(builtinSlotRef.unsafelyUnwrapped.toOpaque())
                ._withUnsafeGuaranteedRef { $0.holdsObjects }
        case BuiltinSlotTag.promise.rawValue:
            Unmanaged<JSPromise>.fromOpaque(builtinSlotRef.unsafelyUnwrapped.toOpaque())
                ._withUnsafeGuaranteedRef { $0.holdsObjects }
        default: true
        }
    }
    /// Lets a collection that others may keep for longer forget this object.
    @inline(__always)
    final func leaveCollection() {
        switch builtinSlotTagBits {
        case BuiltinSlotTag.collection.rawValue:
            Unmanaged<JSCollection>.fromOpaque(builtinSlotRef.unsafelyUnwrapped.toOpaque())
                ._withUnsafeGuaranteedRef { $0.owner = nil }
        case BuiltinSlotTag.weakCollection.rawValue:
            Unmanaged<JSWeakCollection>.fromOpaque(builtinSlotRef.unsafelyUnwrapped.toOpaque())
                ._withUnsafeGuaranteedRef { $0.holder = nil }
        default: break
        }
    }
    /// Whether a slot or an element may hold an object. Without one, nothing has to look through them.
    @inline(__always)
    final var holdsObjects: Bool { flags.contains(.holdsObjects) }
    final var prototype: JSObject? {
        @inline(__always) get { prototypeRef?.takeUnretainedValue() }
        set {
            let previous = prototypeRef
            prototypeRef = newValue.map(Unmanaged.passRetained)
            previous?.release()
        }
    }
    /// HostEnsureCanAddPrivateElement allows an exotic host object to reject private brands.
    package final var allowsPrivateElements: Bool {
        get { !flags.contains(.refusesPrivateElements) }
        set { flags.set(.refusesPrivateElements, !newValue) }
    }
    final var isIntrinsicPrototype: Bool {
        get { flags.contains(.permanent) }
        set { flags.set(.permanent, newValue) }
    }
    final var isHTMLDDA: Bool {
        get { flags.contains(.htmlDDA) }
        set { flags.set(.htmlDDA, newValue) }
    }

    final class LazyPropertyTable {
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

    final class HostProperties {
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

    final var hostOperations: HostOperations? { hostProperties?.operations }

    /// Objects created by the host inherit from the intrinsic prototype of the context that reads them.
    final var usesIntrinsicPrototype: Bool {
        get { flags.contains(.usesIntrinsicPrototype) }
        set {
            flags.set(.usesIntrinsicPrototype, newValue)
            refreshShapeID()
        }
    }
    /// A built-in constructor creates one of these records. Sharing a discriminated
    /// slot avoids reserving a pointer per built-in on every plain object and closure.
    enum BuiltinSlots {
        case numberFormat(JSNumberFormatState)
        case dateTimeFormat(JSDateTimeFormatState)
        case intl(JSIntlRecord)
        case temporal(JSTemporalRecord)
        case disposableStack(JSDisposableStack)
        case regExpIteration(JSRegExpIteration)
        case arrayBuffer(JSArrayBuffer)
        case dataView(JSDataView)
        case classElements(JSClassElements)
        case iteration(JSIterationState)
        case generator(JSGeneratorExecution)
        case coroutine(JSCoroutine)
        case collection(JSCollection)
        case weakCollection(JSWeakCollection)
        case weakRef(JSWeakRef)
        case finalizationRegistry(JSFinalizationRegistry)
        case promise(JSPromise)
        case iteratorHelper(JSIteratorHelper)
        case wrappedIterator(JSIteratorRecord)
        case synchronousIterator(JSIteratorRecord)
        case enumeration(JSPropertyEnumeration)
        case regExp(JSRegExpState)
        case typedArray(JSTypedArray)
        case proxy(JSProxy)
    }

    /// The internal slots of Intl formatters.
    final var numberFormat: JSNumberFormatState? {
        get {
            if case .numberFormat(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.numberFormat) }
    }
    final var dateTimeFormat: JSDateTimeFormatState? {
        get {
            if case .dateTimeFormat(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.dateTimeFormat) }
    }
    final var intl: JSIntlRecord? {
        get {
            if case .intl(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.intl) }
    }
    final var temporal: JSTemporalRecord? {
        get {
            if case .temporal(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.temporal) }
    }
    final var disposableStack: JSDisposableStack? {
        get {
            if case .disposableStack(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.disposableStack) }
    }
    final var regExp: JSRegExpState? {
        get {
            if case .regExp(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.regExp) }
    }
    final var regExpIteration: JSRegExpIteration? {
        get {
            if case .regExpIteration(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.regExpIteration) }
    }
    final var iteratorHelper: JSIteratorHelper? {
        get {
            if case .iteratorHelper(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.iteratorHelper) }
    }
    /// The iterator behind an object that `Iterator.from` created.
    final var wrappedIterator: JSIteratorRecord? {
        get {
            if case .wrappedIterator(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.wrappedIterator) }
    }
    /// The iterator behind an object that lets a loop wait for the values of a synchronous source. No
    /// script gets the object.
    final var synchronousIterator: JSIteratorRecord? {
        get {
            if case .synchronousIterator(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.synchronousIterator) }
    }
    /// Owned bytes and detachment state for an ArrayBuffer object.
    final var arrayBuffer: JSArrayBuffer? {
        get {
            if case .arrayBuffer(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.arrayBuffer) }
    }
    /// The backing range for an integer-indexed typed array.
    final var typedArray: JSTypedArray? {
        get {
            if case .typedArray(let record) = builtinSlots { return record }
            return nil
        }
        set {
            builtinSlots = newValue.map(BuiltinSlots.typedArray)
            refreshShapeID()
        }
    }
    /// The backing range for a DataView.
    final var dataView: JSDataView? {
        get {
            if case .dataView(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.dataView) }
    }
    /// Set on a class constructor that has fields or private methods.
    final var classElements: JSClassElements? {
        get {
            if case .classElements(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.classElements) }
    }
    final var arrayLength: Int {
        @inline(__always) get { elements.length }
        set { elements.length = newValue }
    }
    final var lengthWritable: Bool {
        get { flags.contains(.lengthWritable) }
        set { flags.set(.lengthWritable, newValue) }
    }
    /// The `[[Call]]` internal method exists.
    @inline(__always)
    final var isCallable: Bool { flags.contains(.callable) }
    /// Whether this is a proxy with a `[[Construct]]` internal method.
    final var constructsProxy: Bool { flags.contains(.constructsProxy) }

    /// Gives a proxy the internal methods that its target has.
    final func becomeCallableProxy(constructs: Bool) {
        assert(isProxy)
        flags.set(.callable)
        if constructs { flags.set(.constructsProxy) }
    }

    private static let lazyLengthKey: JSString = "length"
    private static let lazyNameKey: JSString = "name"
    private static let lazyPrototypeKey: JSString = "prototype"

    private final func lazyLengthValue(of function: JSFunction) -> JSValue? {
        if let node = function.node {
            return .number(Double(node.length))
        }
        return function.native == nil ? nil : .number(Double(function.builtinLength))
    }

    private final func lazyNameValue(of function: JSFunction) -> JSString? {
        if let override = extra?.functionName { return override }
        if let node = function.node { return node.nameString }
        return function.native?.initialNameString
    }

    private static let lazyStackKey: JSString = "stack"

    /// Defines the `stack` property of a new error. Its text is made when something reads it.
    final func defineStack(_ stack: JSErrorStack) {
        let key = JSShapeKey.string(Self.lazyStackKey)
        guard shape.index(of: key) == nil else {
            return defineOwn("stack", .hidden(.string(stack.text)))
        }
        ensureExtra().errorStack = stack
        addStored(key, [.writable, .configurable, .lazy], origin: .fixed, .undefined)
    }

    private final func lazyProperty(at index: Int, _ stored: JSShapeProperty) -> JSProperty? {
        guard kind == .error, shape.key(at: index) == .string(Self.lazyStackKey) else {
            return lazyFunctionProperty(at: index, stored)
        }
        guard let stack = extra?.errorStack else { return nil }
        let attributes = stored.attributes.subtracting(.lazy)
        configureStored(index, attributes, .string(stack.text))
        return property(shape.property(at: index))
    }

    /// The value of a lazy property of a function. A new `prototype` object is stored, so that each
    /// lookup finds the same one.
    private final func lazyFunctionProperty(at index: Int, _ stored: JSShapeProperty) -> JSProperty? {
        guard let function = asFunction else { return nil }
        let key = shape.key(at: index)
        let value: JSValue
        if key == .string(Self.lazyLengthKey), let length = lazyLengthValue(of: function) {
            value = length
        } else if key == .string(Self.lazyNameKey), let name = lazyNameValue(of: function) {
            value = .string(name)
        } else if key == .string(Self.lazyPrototypeKey), let node = function.node, let realm,
            let base = realm.prototypeBase(of: node)
        {
            let prototype = JSObject(prototype: base, kind: .ordinary, shapes: realm.shapes)
            realm.add(prototype)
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
    private final func forgetLazyValue(of key: JSShapeKey) {
        if key == .string(Self.lazyNameKey) { extra?.functionName = nil }
        if key == .string(Self.lazyStackKey) { extra?.errorStack = nil }
    }

    final func overrideLazyFunctionName(_ name: JSString) -> Bool {
        guard shape.flags.contains(.hasLazy), let index = shape.index(of: .string(Self.lazyNameKey)),
            shape.property(at: index).attributes.contains(.lazy)
        else { return false }
        ensureExtra().functionName = name
        return true
    }

    /// Registers a table of lazy own-property descriptors backed by a shared schema.
    /// Properties are stored on first descriptor/value access while
    /// preserving the creation order reserved at registration time.
    final func defineLazyProperties(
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

    private final func ensureHostProperties() -> HostProperties {
        if let hostProperties { return hostProperties }
        let properties = HostProperties()
        hostProperties = properties
        return properties
    }

    private final func hasUnresolvedLazyProperty(_ key: JSString) -> Bool {
        var current = hostProperties?.lazy
        while let table = current {
            if let index = table.schema.indexByKey[key] {
                return !table.isResolved(index)
            }
            current = table.next
        }
        return false
    }

    final func materializeLazyProperty(_ key: JSString, packed: PackedASCII? = nil) -> JSProperty? {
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

    private final func consumeLazyPropertySequence(for key: JSString) -> Int32? {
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
    final func materializeLazyProperties() {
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
    /// The property names that a `for…in` loop of bytecode still has to visit. No script sees the object.
    final var enumeration: JSPropertyEnumeration? {
        get {
            if case .enumeration(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.enumeration) }
    }
    /// The internal slots of an Array Iterator or String Iterator.
    final var iteration: JSIterationState? {
        get {
            if case .iteration(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.iteration) }
    }
    /// The internal slots of a synchronous generator iterator.
    /// The body of a generator that runs as bytecode.
    final var coroutine: JSCoroutine? {
        get {
            if case .coroutine(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.coroutine) }
    }
    /// The body of a generator that the evaluator runs.
    final var generator: JSGeneratorExecution? {
        get {
            if case .generator(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.generator) }
    }
    /// The `[[MapData]]` or `[[SetData]]` of a Map or Set.
    final var collection: JSCollection? {
        get {
            if case .collection(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.collection) }
    }
    final var weakCollection: JSWeakCollection? {
        get {
            if case .weakCollection(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.weakCollection) }
    }
    /// Whether weak collections can have entries for the object, which end with it.
    final var isWeakKey: Bool {
        @inline(__always) get { flags.contains(.weakKey) }
        set { flags.set(.weakKey, newValue) }
    }
    /// The `[[WeakRefTarget]]` slot of a WeakRef.
    final var weakRef: JSWeakRef? {
        get {
            if case .weakRef(let record) = builtinSlots { return record }
            return nil
        }
        set {
            builtinSlots = newValue.map(BuiltinSlots.weakRef)
            if newValue != nil { realm?.hasWeakRefs = true }
        }
    }
    /// The `[[CleanupCallback]]` and `[[Cells]]` slots of a FinalizationRegistry.
    final var finalizationRegistry: JSFinalizationRegistry? {
        get {
            if case .finalizationRegistry(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.finalizationRegistry) }
    }
    /// The internal slots of an ECMAScript Promise.
    final var promise: JSPromise? {
        get {
            if case .promise(let record) = builtinSlots { return record }
            return nil
        }
        set { builtinSlots = newValue.map(BuiltinSlots.promise) }
    }
    /// Set for a proxy exotic object, which stores no properties of its own.
    final var proxy: JSProxy? {
        get {
            if case .proxy(let record) = builtinSlots { return record }
            return nil
        }
        set {
            builtinSlots = newValue.map(BuiltinSlots.proxy)
            refreshShapeID()
        }
    }

    @inline(__always)
    final var isProxy: Bool { hasBuiltinSlot(.proxy) }

    /// An array whose elements all are plain data in `elements` and whose length can change.
    final var isPlainArray: Bool {
        kind == .array && !isProxy && !hasStoredNames && lengthWritable && elements.isComplete
    }

    deinit { destroyContents() }

    /// Creates a plain JavaScript object for values exposed by the host.
    public init() {
        kind = .ordinary
        shape = JSShapeTable.detachedRoot(.ordinary)
        shapeID = 0
        flags.set(.usesIntrinsicPrototype)
    }

    package convenience init(prototype: JSObject?) {
        self.init(prototype: prototype, kind: .ordinary)
    }

    /// `shapes` are those of the realm that the caller registers the object with.
    convenience init(prototype: JSObject?, kind: Kind, shapes: JSShapeTable? = nil) {
        assert(kind != .function && kind != .date, "functions and dates have classes of their own")
        let shape = shapes?.root(kind.shapeClass) ?? JSShapeTable.detachedRoot(kind.shapeClass)
        self.init(prototype: prototype, kind: kind, shape: shape)
    }

    /// An object whose shape has no properties, or only lazy ones.
    init(prototype: JSObject?, kind: Kind, shape: JSShape, flags: Flags = Flags(rawValue: 0)) {
        self.kind = kind
        self.shape = shape
        shapeID = shape.id
        prototypeRef = prototype.map(Unmanaged.passRetained)
        self.flags.set(flags)
    }

    /// An object with a buffer that has a value for each slot of `shape`. The caller registers it with the
    /// realm of the shape.
    init(
        prototype: JSObject,
        kind: Kind = .ordinary,
        shape: JSShape,
        _ slots: UnsafeMutablePointer<JSValue>,
        _ slotClass: UInt8
    ) {
        assert(shape.kindClass == kind.shapeClass && !shape.flags.contains(.hasLazy))
        self.kind = kind
        self.shape = shape
        shapeID = shape.id
        self.slots = slots
        self.slotClass = slotClass
        prototypeRef = .passRetained(prototype)
        noteStored(storedValues)
    }

    /// Gets or sets an own property. Array indexes and `length` are supported for arrays.
    public final subscript(property: String) -> JSValue? {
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
    package final func defineLiveProperties(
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
    package final func inheritsStoredProperty(_ name: String) -> Bool {
        let key = JSString(name)
        var current = prototype
        while let holder = current, !holder.isProxy {
            if holder.shape.index(of: .string(key)) != nil || holder.hasUnresolvedLazyProperty(key) {
                return true
            }
            current = holder.prototype
        }
        return false
    }

    /// String keys are managed by the host, including assignments to new names.
    /// Symbols retain ordinary property semantics.
    package final func defineNamedProperties(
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
    public final func defineAccessor(
        _ property: String,
        getter: @escaping () -> JSValue,
        setter: ((JSValue) -> Void)? = nil
    ) {
        defineOwn(property, JSProperty(slot: .host(JSAccessor(getter: getter, setter: setter))))
    }

    package final func defineConstant(_ name: String, value: JSValue) {
        defineOwn(name, JSProperty(slot: .data(value), writable: false, configurable: false))
    }

    /// Use callable accessors so lookup and descriptor reflection agree.
    package final func defineThrowingAccessor(
        _ property: String,
        getter: @escaping () throws -> JSValue,
        setter: ((JSValue) throws -> Void)? = nil
    ) {
        defineOwn(property, throwingAccessor(property, getter: getter, setter: setter))
    }

    /// Reserve the same own properties as individual accessor definitions,
    /// creating the callable pair only when the descriptor is first needed.
    package final func defineLazyThrowingAccessors(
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

    private final func throwingAccessor(
        _ name: String,
        getter: @escaping () throws -> JSValue,
        setter: ((JSValue) throws -> Void)?
    ) -> JSProperty {
        let get = JSNativeFunction(hostFunction: "get \(name)", length: 0) { _ in try getter() }
        realm?.add(get)
        let set = setter.map { setter in
            let function = JSNativeFunction(hostFunction: "set \(name)", length: 1) { arguments in
                try setter(arguments.first ?? .undefined)
                return .undefined
            }
            realm?.add(function)
            return function
        }
        return JSProperty(slot: .accessor(getter: get, setter: set))
    }

    /// Defines a callable host function on this object.
    public final func defineHostFunction(
        _ property: String,
        length: Int = 0,
        body: @escaping ([JSValue]) throws -> JSValue
    ) {
        let function = JSNativeFunction(hostFunction: property, length: length, body: body)
        realm?.add(function)
        defineOwn(property, JSProperty(slot: .data(.object(function))))
    }

    public final var description: String {
        if kind == .array {
            return "[" + elements.buffer.map(JSObject.safeElementDescription).joined(separator: ",") + "]"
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

    final func ownProperty(_ key: String) -> JSProperty? {
        ownProperty(JSString(key))
    }

    private final func ownProperty(_ key: JSString) -> JSProperty? {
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
                let binding = parameterScope?.bindings[name],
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

    final func ownProperty(_ key: JSPropertyKey) -> JSProperty? {
        switch key {
        case .string(let name): ownProperty(name)
        case .symbol: storedProperty(key)
        }
    }

    final func defineOwn(_ key: JSPropertyKey, _ property: JSProperty, origin: JSKeyOrigin = .fixed) {
        switch key {
        case .string(let name): defineOwn(name, property, origin: origin)
        case .symbol: setStored(key, property, origin: origin)
        }
    }

    final func removeOwn(_ key: JSPropertyKey) {
        switch key {
        case .string(let name): removeOwn(name)
        case .symbol: removeStored(key)
        }
    }

    /// Fast deletion of an own property when the key is already packed ASCII.
    @inline(__always)
    final func deleteOwnPacked(_ packed: PackedASCII) -> Bool? {
        guard !isProxy, hostProperties == nil,
            shape.kindClass == .ordinary || shape.kindClass == .function
        else { return nil }
        guard let index = shape.index(packed: packed) else { return true }
        let stored = shape.property(at: index)
        if stored.attributes.contains(.lazy) { return nil }
        guard stored.attributes.contains(.configurable) else { return false }
        removeStored(at: index, property: stored, packed: packed)
        return true
    }

    /// Fast deletion of an own property on ordinary objects and functions without host properties or
    /// proxies. Returns `true` if deleted or absent, `false` if non-configurable, or `nil` when the
    /// general path must decide.
    @inline(__always)
    final func deleteOwn(_ key: JSPropertyKey) -> Bool? {
        guard !isProxy, hostProperties == nil,
            shape.kindClass == .ordinary || shape.kindClass == .function
        else { return nil }
        let shapeKey = JSShapeKey(key)
        let packed: PackedASCII?
        let index: Int?
        if case .string(let name) = key, let p = name.packedASCII {
            packed = p
            index = shape.index(packed: p)
        } else {
            packed = nil
            index = shape.index(of: shapeKey)
        }
        guard let index else { return true }
        let stored = shape.property(at: index)
        if stored.attributes.contains(.lazy) { return nil }
        guard stored.attributes.contains(.configurable) else { return false }
        removeStored(at: index, property: stored, packed: packed)
        return true
    }

    /// Own symbol keys in creation order.
    final func ownSymbols() -> [JSSymbol] {
        guard hasStoredSymbols else { return [] }
        var symbols: [JSSymbol] = []
        shape.forEachProperty { key, _ in
            if case .symbol(let symbol) = key { symbols.append(symbol) }
        }
        return symbols
    }

    /// Every own key in specification order: indexes, names, then symbols.
    final func allOwnKeys() -> [JSPropertyKey] {
        ownStringKeys().map(JSPropertyKey.string) + ownSymbols().map(JSPropertyKey.symbol)
    }

    /// Creates or replaces an own property without applying any validation.
    final func defineOwn(_ key: String, _ property: JSProperty) {
        defineOwn(JSString(key), property)
    }

    private final func defineOwn(_ key: JSString, _ property: JSProperty, origin: JSKeyOrigin = .fixed) {
        if hostProperties?.lazy != nil, let sequence = consumeLazyPropertySequence(for: key) {
            setStored(.string(key), property, sequence: sequence, origin: origin)
            return
        }
        if kind == .array, let index = JSObject.arrayIndex(key) {
            if index < elements.count {
                if property.isPlainData, case .data(let value) = property.slot {
                    _ = replaceElement(at: index, with: value)
                    return
                }
                sparsify(from: index)
            } else if index == elements.count, property.isPlainData, case .data(let value) = property.slot,
                !hasStoredNames || storedProperty(.string(key)) == nil
            {
                appendElement(value)
                return
            }
            arrayLength = max(arrayLength, index + 1)
        }
        setStored(.string(key), property, origin: origin)
        if extra != nil, mappedParameters.count > 0, let index = JSObject.arrayIndex(key),
            let name = mappedParameters[index]
        {
            if case .data(let value) = property.slot {
                _ = parameterScope?.withBinding(named: name) { $0.value = value }
            }
            if property.isAccessor || !property.writable { mappedParameters.remove(at: index) }
        }
    }

    final func removeOwn(_ key: String) {
        removeOwn(JSString(key))
    }

    private final func removeOwn(_ key: JSString) {
        if hostProperties?.lazy != nil {
            _ = consumeLazyPropertySequence(for: key)
        }
        if kind == .array, let index = JSObject.arrayIndex(key), index < elements.count {
            sparsify(from: index + 1)
            let previous = elements[index]
            elements.removeElements(from: index)
            withExtendedLifetime(previous) {}
            return
        }
        removeStored(.string(key))
        if extra != nil, mappedParameters.count > 0, let index = JSObject.arrayIndex(key) {
            mappedParameters.remove(at: index)
        }
    }

    /// Moves dense elements from `index` onwards into stored properties.
    final func sparsify(from index: Int) {
        guard index < elements.count else { return }
        for position in index..<elements.count {
            appendData(JSString(String(position)), elements[position], origin: .data)
        }
        elements.removeElements(from: index)
    }

    /// Sets the length of an array. Returns false when a non-configurable element stops the truncation.
    final func setArrayLength(_ length: Int) -> Bool {
        guard length < arrayLength else {
            arrayLength = length
            return true
        }
        elements.truncate(to: length)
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
    final func ownKeys() -> [String] { ownStringKeys().map(\.text) }

    final func ownStringKeys() -> [JSString] {
        if hasFastOrdinaryShape {
            return fastOrdinaryStringKeys()
        }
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

    /// Single-pass own string key list for ordinary, ordered shapes without index keys, lazy
    /// properties, host properties, or proxies.
    private final func fastOrdinaryStringKeys() -> [JSString] {
        let total = shape.propertyCount
        guard total > 0 else { return [] }
        let visible = Int(shape.count)
        let keys = shape.table.keys
        var result: [JSString] = []
        result.reserveCapacity(total)
        if isAllPlainStringShape {
            for index in 0..<visible {
                if case .string(let name) = keys[index] { result.append(name) }
            }
            return result
        }
        let properties = shape.table.properties
        for index in 0..<visible where !properties[index].attributes.contains(.removed) {
            if case .string(let name) = keys[index] { result.append(name) }
        }
        return result
    }

    /// Drops every reference this object holds so that reference cycles in its graph can be freed.
    /// Like a date and an error, an array and a regular expression stay what they are: the length and
    /// the pattern refer to no script value.
    package final func releaseReferences() {
        let currentRealm = realm
        let isNonNativeFunction = kind == .function && !unsafeDowncast(self, to: JSFunction.self).isNative
        let canStage: Bool
        if let currentRealm, currentRealm.isRecyclingOnCollect,
            extra == nil,
            (flags.rawValue
                & (Flags.weakKey.rawValue | Flags.permanent.rawValue
                    | Flags.usesIntrinsicPrototype.rawValue | Flags.htmlDDA.rawValue
                    | Flags.refusesPrivateElements.rawValue))
                == 0,
            kind == .ordinary || kind == .array || isNonNativeFunction
        {
            let tag = builtinSlotTagBits
            canStage = tag == 0 || tag == BuiltinSlotTag.classElements.rawValue
        } else {
            canStage = false
        }

        let (storedSlots, storedCount, storedClass) = (slots, Int(shape.slotCount), slotClass)
        let hadPooledSlots = flags.contains(.pooledSlots)
        slots = nil
        slotClass = 0
        flags.set(.pooledSlots, false)
        var previousExtra: JSObjectExtra?
        if let existingExtra = extra {
            previousExtra = existingExtra
            extra = existingExtra.withoutReferences
        }
        // The object stays one of its realm, so that no other realm can take it for its own.
        shape = currentRealm?.shapes.root(kind.shapeClass) ?? JSShapeTable.detachedRoot(kind.shapeClass)
        flags.set(.anyCall, false)
        var scriptNode: Unmanaged<JSFunctionNode>?
        var scriptClosure: Unmanaged<JSScope>?
        var nativeTarget: JSFunction.Target?
        if kind == .function {
            let fn = unsafeDowncast(self, to: JSFunction.self)
            if fn.isNative {
                nativeTarget = fn.takeTarget()
            } else {
                let refs = fn.takeScriptTarget()
                scriptNode = refs.node
                scriptClosure = refs.closure
            }
        }
        refreshShapeID()
        if let storedSlots {
            if hadPooledSlots {
                JSSlotBuffer.free(storedSlots, storedClass)
            } else {
                JSSlotBuffer.destroy(storedSlots, storedClass, initialized: storedCount)
            }
        }
        let storedElements: JSDenseElements? =
            (!elements.isEmpty || elements.length != 0) ? elements.take() : nil
        if let prototype = takePrototype() { prototype.release() }
        if let currentSlots = builtinSlots {
            switch currentSlots {
            case .collection(let collection):
                collection.removeAll()
                collection.owner = nil
                builtinSlots = nil
            case .weakCollection(let weakCollection):
                weakCollection.removeAll()
                weakCollection.holder = nil
                builtinSlots = nil
            case .weakRef(let weakRef):
                weakRef.clear()
                builtinSlots = nil
            case .finalizationRegistry(let registry):
                registry.releaseReferences()
                builtinSlots = nil
            case .dateTimeFormat(let format):
                format.releaseReferences()
                builtinSlots = nil
            case .promise(let promise):
                promise.releaseReferences()
                builtinSlots = nil
            case .classElements(let classElements):
                builtinSlots = nil
                if let currentRealm, currentRealm.isRecyclingOnCollect {
                    classElements.resetForPool()
                    currentRealm.stageClassElementsForPool(classElements)
                }
            case .regExp:
                break
            default:
                builtinSlots = nil
            }
        }
        if canStage, let currentRealm { currentRealm.stageObjectForPool(self) }
        scriptNode?.release()
        scriptClosure?.release()
        withExtendedLifetime((previousExtra, nativeTarget)) {}
        withExtendedLifetime(storedElements) {}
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
        !flags.contains(.usesIntrinsicPrototype) && !isProxy && hostProperties?.value == nil
    }

    /// A shape without a realm has no identity.
    func refreshShapeID() { shapeID = isCacheable ? shape.id : 0 }

    /// The identity of the shape for a cache that is about to store it, or nil if it must not.
    ///
    /// - Parameter absence: The cache relies on a key that the object does not hold.
    func observedShapeID(absence: Bool) -> UInt32? {
        guard isCacheable, realm != nil, let id = shape.observedID(absence: absence) else { return nil }
        shapeID = id
        return id
    }

    /// Makes `realm` the realm of the object for good. An object that has stored nothing shares the
    /// shapes of the realm from then on.
    @inline(__always)
    func enter(_ realm: JSRealm) {
        guard shape.realm == nil else {
            assert(self.realm === realm, "the object belongs to another realm")
            return
        }
        if shape.isDictionary { shape.enter(realm) } else { shape = realm.shapes.root(matching: shape) }
        refreshShapeID()
    }

    /// Notes that the realm can find the object without another entry in its registry.
    func markRegistered() { flags.set(.registered) }

    /// Puts the object in the registry of its realm. An object without a realm waits until it has one.
    ///
    /// This releases nothing, so whoever changes the object can keep what it knows about it.
    func registerInRealm() {
        guard !isRegistered, let realm else { return }
        realm.register(self)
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

    // MARK: Values

    /// Every value goes through this before a slot or an element holds it.
    @inline(__always)
    private func noteStored(_ value: JSValue) {
        if case .object = value, !holdsObjects { beginHoldingObjects() }
    }

    @inline(never)
    private func beginHoldingObjects() {
        flags.set(.holdsObjects)
        registerInRealm()
    }

    @inline(__always)
    func noteStored(_ values: UnsafeBufferPointer<JSValue>) {
        if !holdsObjects, values.containObject { beginHoldingObjects() }
    }

    /// Visits every slot in use and every element, which no other value shares afterwards. `body` must
    /// not use the object.
    func forEachStoredValue(_ body: (inout JSValue) -> Void) {
        if let slots, !flags.contains(.pooledSlots) {
            for index in 0..<Int(shape.slotCount) { body(&slots[index]) }
        }
        for element in elements.mutableBuffer.indices { body(&elements.mutableBuffer[element]) }
    }

    @inline(__always)
    func passOnAndDestroyStoredValues(
        _ heap: JSThreadHeap,
        recycleInto realm: JSRealm? = nil,
        keepSlotsBuffer: Bool = false
    ) {
        if let slots {
            if !keepSlotsBuffer { self.slots = nil }
            let count = Int(shape.slotCount)
            for index in 0..<count {
                let slot = slots + index
                if slot.words.pointee.isReferenceFree { continue }
                if slot.isObject {
                    let taken = slot.knownObject
                    if !keepSlotsBuffer { slot.setUndefined() }
                    let action: UInt8 = taken._withUnsafeGuaranteedRef { obj in
                        if obj.isRegistered { return 1 }
                        if !obj.isShallow { return 2 }
                        if let realm, obj.isPoolable && obj.realm === realm { return 3 }
                        return 0
                    }
                    switch action {
                    case 1:
                        taken.release()
                        continue
                    case 2:
                        if taken.isOnlyReference {
                            heap.discard(taken)
                        } else {
                            taken.release()
                        }
                        continue
                    case 3:
                        if taken.isOnlyReference {
                            if let realm { realm.recycleShallow(taken, in: heap) }
                            continue
                        }
                        taken.release()
                        continue
                    default:
                        taken.release()
                        continue
                    }
                }
                slot.deinitialize(count: 1)
            }
            if !keepSlotsBuffer { JSSlotBuffer.free(slots, slotClass, in: heap) }
        }
        if !elements.isEmpty {
            passOnAndDestroyElements(heap, recycleInto: realm)
        }
    }

    /// Non-capturing classification for `passOnAndDestroyElements` so the hot loop stays inline.
    /// 0 = deep (not shallow), 1 = poolable script function, 2 = poolable ordinary/array,
    /// 3 = weak key, 4 = other shallow.
    @inline(__always)
    private final var elementDestroyAction: UInt8 {
        if !isShallow { return 0 }
        if isPoolable { return kind == .function ? 1 : 2 }
        if isWeakKey { return 3 }
        return 4
    }

    @inline(never)
    private func passOnAndDestroyElements(_ heap: JSThreadHeap, recycleInto realm: JSRealm?) {
        let buffer = elements.mutableBuffer
        if let base = buffer.baseAddress {
            let count = buffer.count
            var weakKeys: ContiguousArray<Unmanaged<JSObject>> = []
            var borrowedBatch = false
            @inline(__always)
            func flushWeakKeys(_ realm: JSRealm) {
                weakKeys.withUnsafeBufferPointer { JSWeakKeys.end($0) }
                let canPool = realm.allowsObjectPooling
                for index in 0..<weakKeys.count {
                    let taken = weakKeys[index]
                    if canPool,
                        taken._withUnsafeGuaranteedRef({ $0.isPoolable && $0.realm === realm }),
                        taken.isOnlyReference
                    {
                        realm.recycleShallow(taken, in: heap)
                    } else {
                        taken.release()
                    }
                }
                weakKeys.removeAll(keepingCapacity: true)
            }
            if let realm {
                let realmOpaque = Unmanaged.passUnretained(realm).toOpaque()
                var recycledCount = 0
                for index in 0..<count {
                    let slot = base + index
                    if slot.holdsPlainData { continue }
                    if slot.isObject {
                        let taken = slot.knownObject
                        let action = taken._withUnsafeGuaranteedRef { $0.elementDestroyAction }
                        if action == 1 {
                            if taken.isOnlyReference,
                                taken._withUnsafeGuaranteedRef({
                                    $0.realm.map { Unmanaged.passUnretained($0).toOpaque() } == realmOpaque
                                })
                            {
                                slot.setUndefined()
                                realm.recycleShallowFunction(
                                    Unmanaged<JSFunction>.fromOpaque(taken.toOpaque()),
                                    in: heap
                                )
                                recycledCount &+= 1
                            }
                            continue
                        }
                        if action == 0 {
                            slot.setUndefined()
                            heap.discard(taken)
                            continue
                        }
                        if action == 2 {
                            if taken.isOnlyReference,
                                taken._withUnsafeGuaranteedRef({
                                    $0.realm.map { Unmanaged.passUnretained($0).toOpaque() } == realmOpaque
                                })
                            {
                                slot.setUndefined()
                                realm.recycleShallow(taken, in: heap)
                                recycledCount &+= 1
                            }
                            continue
                        }
                        if action == 3, taken.isOnlyReference,
                            taken._withUnsafeGuaranteedRef({
                                $0.realm.map { Unmanaged.passUnretained($0).toOpaque() } == realmOpaque
                            })
                        {
                            slot.setUndefined()
                            if !borrowedBatch {
                                weakKeys = heap.takeWeakKeyBatch()
                                borrowedBatch = true
                            }
                            weakKeys.append(taken)
                            if weakKeys.count == 512 { flushWeakKeys(realm) }
                            continue
                        }
                    }
                }
                if recycledCount > 0 { realm.creditRecycled(recycledCount) }
            } else {
                for index in 0..<count {
                    let slot = base + index
                    if slot.holdsPlainData { continue }
                    if slot.isObject {
                        let taken = slot.knownObject
                        if taken._withUnsafeGuaranteedRef({ !$0.isShallow }) {
                            slot.setUndefined()
                            heap.discard(taken)
                        }
                    }
                }
            }
            if borrowedBatch {
                if let realm, !weakKeys.isEmpty { flushWeakKeys(realm) }
                heap.returnWeakKeyBatch(weakKeys)
            }
        }
        elements.destroy()
    }

    /// Releases the values of the slots and the elements, for the destruction of the object.
    @inline(__always)
    func destroyStoredValues() {
        if let slots {
            self.slots = nil
            if flags.contains(.pooledSlots) {
                JSSlotBuffer.free(slots, slotClass)
            } else {
                JSSlotBuffer.destroy(slots, slotClass, initialized: Int(shape.slotCount))
            }
        }
        elements.destroy()
    }

    @inline(__always)
    private func destroyStoredValues(in heap: JSThreadHeap, keepSlotsBuffer: Bool = false) {
        if let slots {
            slots.deinitializeRegisters(count: Int(shape.slotCount))
            if !keepSlotsBuffer {
                self.slots = nil
                JSSlotBuffer.free(slots, slotClass, in: heap)
            }
        }
        if !elements.isEmpty { elements.destroy() }
    }

    /// Slot class retained on this ordinary object while pooled (0 if no retained buffer).
    @inline(__always)
    final var pooledTargetSlotClass: UInt8 {
        if kind == .ordinary, slots != nil, slotClass > 0, slotClass <= JSSlotBuffer.largestKeptClass {
            return slotClass
        }
        return 0
    }

    /// Marks `.holdsObjects` and registers this freshly allocated object in `realm`.
    @inline(__always)
    final func markHoldsObjectsAndRegister(in realm: JSRealm) {
        flags.set(.holdsObjects)
        if !isRegistered { realm.register(self) }
    }

    /// Marks both `.holdsObjects` and `.registered` in one flag store for a freshly allocated
    /// object being appended directly to its realm's registry.
    @inline(__always)
    final func markHoldsObjectsAndRegistered() {
        flags = Flags(
            rawValue: flags.rawValue | Flags.holdsObjects.rawValue | Flags.registered.rawValue
        )
    }

    /// Fast pool reset for a plain script closure with no stored slots, elements, or built-in slots.
    /// Returns true if reset in place (keeping `shape` and intrinsic `prototypeRef`).
    @inline(__always)
    final func tryResetSimpleClosureForPool() -> Bool {
        guard
            !holdsObjects && slots == nil && elements.isEmpty && elements.length == 0
                && builtinSlotTagBits == 0
        else { return false }
        if let prototype = prototypeRef,
            !prototype._withUnsafeGuaranteedRef({ $0.isIntrinsicPrototype })
        {
            return false
        }
        flags = .lengthWritable
        graphPosition = 0
        return true
    }

    /// Specialized pool reset for a uniquely owned, poolable `.ordinary` object returning to `realm`
    /// during a batch registry sweep (caller drains `heap` once after the sweep).
    @inline(__always)
    final func resetOrdinaryForPool(_ heap: JSThreadHeap, recycleInto realm: JSRealm) {
        let keepSlots = slots != nil && slotClass > 0 && slotClass <= JSSlotBuffer.largestKeptClass
        if holdsObjects {
            if let slots {
                if !keepSlots { self.slots = nil }
                let count = Int(shape.slotCount)
                for index in 0..<count {
                    let slot = slots + index
                    if slot.words.pointee.isReferenceFree { continue }
                    if slot.isObject {
                        let taken = slot.knownObject
                        if !keepSlots { slot.setUndefined() }
                        if taken._withUnsafeGuaranteedRef({ $0.isRegistered }) {
                            taken.release()
                            continue
                        }
                        let action: UInt8 = taken._withUnsafeGuaranteedRef { obj in
                            if !obj.isShallow { return 1 }
                            if obj.isPoolable && obj.realm === realm { return 2 }
                            return 0
                        }
                        switch action {
                        case 1:
                            if taken.isOnlyReference {
                                heap.discard(taken)
                            } else {
                                taken.release()
                            }
                        case 2:
                            if taken.isOnlyReference {
                                realm.recycleShallow(taken, in: heap)
                            } else {
                                taken.release()
                            }
                        default:
                            taken.release()
                        }
                        continue
                    }
                    slot.deinitialize(count: 1)
                }
                if !keepSlots { JSSlotBuffer.free(slots, slotClass, in: heap) }
            }
            if !elements.isEmpty { passOnAndDestroyElements(heap, recycleInto: realm) }
        } else if let slots {
            slots.deinitializeRegisters(count: Int(shape.slotCount))
            if !keepSlots {
                self.slots = nil
                JSSlotBuffer.free(slots, slotClass, in: heap)
            }
            if !elements.isEmpty { elements.destroy() }
        } else if !elements.isEmpty {
            elements.destroy()
        }
        if builtinSlotTagBits != 0, hasBuiltinSlot(.collection), let ref = takeCollectionForPool() {
            if realm.allowsObjectPooling, ref.isOnlyReference {
                realm.recycleCollectionUnmanaged(ref, in: heap)
            } else {
                ref.release()
            }
        }
        if elements.length != 0 || !elements.isEmpty {
            elements = JSDenseElements(holes: 0)
        }
        if keepSlots {
            flags = Flags(rawValue: Flags.lengthWritable.rawValue | Flags.pooledSlots.rawValue)
        } else {
            slots = nil
            slotClass = 0
            flags = .lengthWritable
        }
        graphPosition = 0
        if let prototype = prototypeRef,
            !prototype._withUnsafeGuaranteedRef({ $0.isIntrinsicPrototype })
        {
            prototypeRef = nil
            if !prototype.isOnlyReference {
                prototype.release()
            } else {
                heap.discard(prototype)
            }
        }
    }

    @inline(__always)
    final var hasNoStoredValues: Bool { slots == nil && elements.isEmpty && elements.length == 0 }

    /// Whether this object holds only ordinary, array, or non-native script function state and can be
    /// safely reset and recycled inside its realm's object pool when uniquely referenced.
    @inline(__always)
    final var isPoolable: Bool {
        guard extra == nil,
            (flags.rawValue
                & (Flags.weakKey.rawValue | Flags.permanent.rawValue
                    | Flags.usesIntrinsicPrototype.rawValue | Flags.htmlDDA.rawValue
                    | Flags.refusesPrivateElements.rawValue))
                == 0
        else { return false }
        let tag = builtinSlotTagBits
        if tag != 0 {
            return kind == .ordinary && tag == BuiltinSlotTag.collection.rawValue
        }
        if kind == .ordinary || kind == .array { return true }
        return kind == .function && !unsafeDowncast(self, to: JSFunction.self).isNative
    }

    /// Extracts a `.collection` record and transfers its retained reference to the caller without
    /// adding an extra retain or keeping a local binding alive at the uniqueness check.
    @inline(never)
    final func takeCollectionForPool() -> Unmanaged<JSCollection>? {
        guard hasBuiltinSlot(.collection), let ref = takeBuiltinSlotRef() else { return nil }
        let collection = Unmanaged<JSCollection>.fromOpaque(ref.toOpaque())
        collection._withUnsafeGuaranteedRef { $0.owner = nil }
        return collection
    }

    /// Resets every `JSObject` field without draining `heap`, so callers can also recycle a
    /// `JSFunction` subclass or nested shallow children before draining once.
    @inline(__always)
    final func resetObjectFieldsForPool(_ heap: JSThreadHeap, recycleInto realm: JSRealm? = nil) {
        let keepSlots =
            realm != nil && kind == .ordinary && slots != nil && slotClass > 0
            && slotClass <= JSSlotBuffer.largestKeptClass
        if holdsObjects {
            passOnAndDestroyStoredValues(heap, recycleInto: realm, keepSlotsBuffer: keepSlots)
        } else {
            assertHoldsNoObject()
            destroyStoredValues(in: heap, keepSlotsBuffer: keepSlots)
        }
        if hasBuiltinSlot(.collection), let ref = takeCollectionForPool() {
            if let realm, realm.allowsObjectPooling, ref.isOnlyReference {
                realm.recycleCollectionUnmanaged(ref, in: heap)
            } else {
                ref.release()
            }
        }
        assert(builtinSlotRef == nil && builtinSlotTagBits == 0)
        if !elements.isEmpty || elements.length != 0 {
            elements = JSDenseElements(holes: 0)
        }
        if keepSlots {
            flags = Flags(rawValue: Flags.lengthWritable.rawValue | Flags.pooledSlots.rawValue)
        } else {
            slots = nil
            slotClass = 0
            flags = .lengthWritable
        }
        graphPosition = 0
        // Realm pools are cleared on `finishRegistration` and before `shapes.prune()`, so keeping
        // the shape and an intrinsic prototype avoids atomic retain/release traffic on reuse.
        if realm == nil {
            shape = JSShapeTable.detachedRoot(kind.shapeClass)
            shapeID = 0
            if let prototype = takePrototype() {
                if prototype._withUnsafeGuaranteedRef({ $0.isIntrinsicPrototype })
                    || !prototype.isOnlyReference
                {
                    prototype.release()
                } else {
                    heap.discard(prototype)
                }
            }
        } else if let prototype = prototypeRef,
            !prototype._withUnsafeGuaranteedRef({ $0.isIntrinsicPrototype })
        {
            prototypeRef = nil
            if !prototype.isOnlyReference {
                prototype.release()
            } else {
                heap.discard(prototype)
            }
        }
    }

    /// Fast reset for an object whose slots and elements are already empty and holds no objects.
    /// Returns true if a non-intrinsic prototype was queued on `heap` (requiring `drainIfNeeded`).
    @inline(__always)
    final func resetEmptyObjectFieldsForPool(_ heap: JSThreadHeap) -> Bool {
        assert(!holdsObjects && slots == nil && elements.isEmpty && elements.length == 0)
        assert(builtinSlotRef == nil && builtinSlotTagBits == 0)
        slotClass = 0
        shape = JSShapeTable.detachedRoot(kind.shapeClass)
        shapeID = 0
        flags = .lengthWritable
        graphPosition = 0
        if let prototype = takePrototype() {
            if prototype._withUnsafeGuaranteedRef({ $0.isIntrinsicPrototype }) || !prototype.isOnlyReference {
                prototype.release()
                return false
            }
            heap.discard(prototype)
            return true
        }
        return false
    }

    /// Resets every field so a uniquely owned object can enter its realm's pool without retaining
    /// the realm, prototype, slots, or elements.
    @inline(__always)
    final func resetForPool(_ heap: JSThreadHeap, recycleInto realm: JSRealm? = nil) {
        if !holdsObjects && hasNoStoredValues && prototypeRef == nil && builtinSlotTagBits == 0 {
            _ = resetEmptyObjectFieldsForPool(heap)
            return
        }
        resetObjectFieldsForPool(heap, recycleInto: realm)
        heap.drainIfNeeded()
    }

    /// Whether `self` is a registered, poolable class constructor holding `prototype` in slot 2.
    @inline(__always)
    final func isClassConstructorPairCandidate(linking prototype: JSObject) -> Bool {
        guard isRegistered, extra == nil, kind == .function,
            !unsafeDowncast(self, to: JSFunction.self).isNative,
            (flags.rawValue
                & (Flags.weakKey.rawValue | Flags.permanent.rawValue
                    | Flags.usesIntrinsicPrototype.rawValue | Flags.htmlDDA.rawValue
                    | Flags.refusesPrivateElements.rawValue))
                == 0,
            let slots, shape.slotCount >= 3,
            (slots + 2).isObject,
            (slots + 2).knownObject.toOpaque() == Unmanaged.passUnretained(prototype).toOpaque()
        else { return false }
        let tag = builtinSlotTagBits
        return tag == 0 || tag == BuiltinSlotTag.classElements.rawValue
    }

    /// Whether `self` is a registered, poolable class prototype holding `constructor` in slot 0.
    @inline(__always)
    final func isClassPrototypePairCandidate(linking constructor: JSObject) -> Bool {
        guard isRegistered, extra == nil, builtinSlotTagBits == 0, kind == .ordinary,
            (flags.rawValue
                & (Flags.weakKey.rawValue | Flags.permanent.rawValue
                    | Flags.usesIntrinsicPrototype.rawValue | Flags.htmlDDA.rawValue
                    | Flags.refusesPrivateElements.rawValue))
                == 0,
            let slots, shape.slotCount >= 1,
            slots.isObject,
            slots.knownObject.toOpaque() == Unmanaged.passUnretained(constructor).toOpaque()
        else { return false }
        return true
    }

    /// Empties a proven-unreachable class constructor or prototype before `JSRegistry.dropRecent()`
    /// recycles it, immediately recycling uniquely owned shallow children (methods, field initializers,
    /// and `JSClassElements`) into `realm`'s pools.
    @inline(__always)
    final func breakDeadClassObject(_ heap: JSThreadHeap, recycleInto realm: JSRealm) {
        let (storedSlots, storedCount, storedClass) = (slots, Int(shape.slotCount), slotClass)
        slots = nil
        slotClass = 0
        let rootShape = realm.shapes.root(kind.shapeClass)
        shape = rootShape
        shapeID = rootShape.id
        flags.set(.anyCall, false)
        flags.set(.holdsObjects, false)
        var scriptNode: Unmanaged<JSFunctionNode>?
        var scriptClosure: Unmanaged<JSScope>?
        if kind == .function {
            let refs = unsafeDowncast(self, to: JSFunction.self).takeScriptTarget()
            scriptNode = refs.node
            scriptClosure = refs.closure
        }
        var recycledElements: Unmanaged<JSClassElements>?
        if hasBuiltinSlot(.classElements), let ref = takeBuiltinSlotRef() {
            recycledElements = Unmanaged<JSClassElements>.fromOpaque(ref.toOpaque())
        }
        let storedElements: JSDenseElements? =
            (!elements.isEmpty || elements.length != 0) ? elements.take() : nil
        let previousPrototype = takePrototype()
        // Object is now fully consistent; release or recycle taken children.
        if let storedSlots {
            for index in 0..<storedCount {
                let slot = storedSlots + index
                if slot.holdsPlainData { continue }
                if slot.isObject {
                    let taken = slot.knownObject
                    if taken.isOnlyReference,
                        taken._withUnsafeGuaranteedRef({
                            $0.isShallow && $0.hasNoStoredValues && $0.isPoolable && $0.realm === realm
                        })
                    {
                        slot.setUndefined()
                        realm.recycleShallow(taken, in: heap)
                        continue
                    }
                    if taken._withUnsafeGuaranteedRef({ !$0.isShallow }) {
                        slot.setUndefined()
                        heap.discard(taken)
                        continue
                    }
                }
                slot.deinitialize(count: 1)
            }
            JSSlotBuffer.free(storedSlots, storedClass, in: heap)
        }
        if let elementsRef = recycledElements {
            elementsRef._withUnsafeGuaranteedRef { elements in
                if !elements.fields.isEmpty {
                    for index in 0..<elements.fields.count {
                        var initFn: JSObject? = nil
                        swap(&initFn, &elements.fields[index].initializer)
                        if initFn != nil {
                            let ref = Unmanaged.passRetained(initFn.unsafelyUnwrapped)
                            initFn = nil
                            if ref.isOnlyReference,
                                ref._withUnsafeGuaranteedRef({
                                    $0.isShallow && $0.hasNoStoredValues && $0.isPoolable
                                        && $0.realm === realm
                                })
                            {
                                realm.recycleShallow(ref, in: heap)
                            } else {
                                ref.release()
                            }
                        }
                    }
                }
                elements.resetForPool()
            }
            if elementsRef.isOnlyReference {
                realm.recycleClassElementsUnmanaged(elementsRef)
            } else {
                elementsRef.release()
            }
        }
        if let previousPrototype {
            if previousPrototype._withUnsafeGuaranteedRef({ $0.isIntrinsicPrototype })
                || !previousPrototype.isOnlyReference
            {
                previousPrototype.release()
            } else {
                heap.discard(previousPrototype)
            }
        }
        scriptNode?.release()
        if let scriptClosure {
            if scriptClosure.isOnlyReference {
                heap.discard(scriptClosure)
            } else {
                scriptClosure.release()
            }
        }
        withExtendedLifetime(storedElements) {}
    }

    /// Detaches a uniquely owned, already-emptied object from its realm so it can enter the realm's pool
    /// after `collectCycles` finishes releasing the graph's references.
    @inline(__always)
    final func detachForPoolAfterCollection() {
        assert(slots == nil && slotClass == 0 && prototypeRef == nil)
        assert(extra == nil && builtinSlotRef == nil && builtinSlotTagBits == 0 && elements.isEmpty)
        elements = JSDenseElements(holes: 0)
        shape = JSShapeTable.detachedRoot(kind.shapeClass)
        shapeID = 0
        flags = .lengthWritable
        graphPosition = 0
        if kind == .function {
            let fn = unsafeDowncast(self, to: JSFunction.self)
            assert(!fn.isNative && fn.nodeRef == nil && fn.closureRef == nil && fn.code == nil)
            fn.forwarding = .none
        }
    }

    /// Installs a cached 1-step class `prototype` or `constructor` shape holding a single object slot,
    /// bypassing `defineOwn` hashing and shape-table lookups for fresh class objects.
    @inline(__always)
    final func installClassLinkShape(
        _ shape: JSShape,
        slotClass: UInt8,
        slotIndex: Int,
        _ target: JSObject
    ) {
        assert(slots == nil && self.slotClass == 0)
        let count = Int(shape.slotCount)
        let buffer = JSSlotBuffer.allocate(slotClass)
        if count > 1 {
            buffer.initialize(repeating: .undefined, count: count)
            (buffer + slotIndex).pointee = .object(target)
        } else {
            buffer.initialize(to: .object(target))
        }
        slots = buffer
        self.slotClass = slotClass
        self.shape = shape
        shapeID = shape.id
        if !holdsObjects { beginHoldingObjects() }
    }

    /// Initializes an uninitialized slot past `shape.slotCount` before installing a pre-validated class
    /// prototype shape with `installFastPrototypeShape(_:)`.
    @inline(__always)
    final func initializeFastClassSlot(_ index: Int, _ value: JSValue) {
        assert(slots != nil && index >= Int(shape.slotCount) && index < JSSlotBuffer.capacity(of: slotClass))
        (slots.unsafelyUnwrapped + index).initialize(to: value)
    }

    /// Transitions a class prototype whose slots up to `next.slotCount` have been initialized via
    /// `initializeFastClassSlot` directly to `next`.
    @inline(__always)
    final func installFastPrototypeShape(_ next: JSShape) {
        assert(holdsObjects && slots != nil && Int(next.slotCount) <= JSSlotBuffer.capacity(of: slotClass))
        shape = next
        shapeID = next.id
    }

    /// Reinitializes a pooled object for immediate reuse within its realm.
    @inline(__always)
    final func reinitFromPool(
        prototype: JSObject?,
        shape: JSShape,
        flags: Flags = Flags(rawValue: 0),
        slots: UnsafeMutablePointer<JSValue>? = nil,
        slotClass: UInt8 = 0
    ) {
        if self.flags.contains(.pooledSlots), let retained = self.slots {
            JSSlotBuffer.free(retained, self.slotClass)
            self.slots = nil
            self.slotClass = 0
        }
        assert(self.slots == nil && self.slotClass == 0)
        assert(
            self.extra == nil && self.builtinSlotRef == nil && self.builtinSlotTagBits == 0
                && self.elements.isEmpty && self.elements.length == 0
        )
        if self.shape !== shape {
            self.shape = shape
            self.shapeID = shape.id
        }
        let incomingPrototype = prototype.map { Unmanaged.passUnretained($0).toOpaque() }
        if self.prototypeRef?.toOpaque() != incomingPrototype {
            let previous = self.prototypeRef
            self.prototypeRef = prototype.map(Unmanaged.passRetained)
            previous?.release()
        }
        self.flags = Flags(rawValue: Flags.lengthWritable.rawValue | flags.rawValue)
        if let slots {
            self.slots = slots
            self.slotClass = slotClass
            if storedValues.containObject { self.flags.set(.holdsObjects) }
        }
    }

    /// Reinitializes a pooled ordinary object and returns an uninitialized slot buffer of `slotClass`,
    /// reusing the object's retained pooled buffer directly when its size class matches.
    @inline(__always)
    final func reinitFromPoolWithSlots(
        prototype: JSObject?,
        shape: JSShape,
        slotClass: UInt8
    ) -> UnsafeMutablePointer<JSValue> {
        assert(
            self.extra == nil && self.builtinSlotRef == nil && self.builtinSlotTagBits == 0
                && self.elements.isEmpty && self.elements.length == 0
        )
        if self.shape !== shape {
            self.shape = shape
            self.shapeID = shape.id
        }
        let incomingPrototype = prototype.map { Unmanaged.passUnretained($0).toOpaque() }
        if self.prototypeRef?.toOpaque() != incomingPrototype {
            let previous = self.prototypeRef
            self.prototypeRef = prototype.map(Unmanaged.passRetained)
            previous?.release()
        }
        self.flags = .lengthWritable
        if let existing = self.slots {
            if self.slotClass == slotClass {
                return existing
            }
            JSSlotBuffer.free(existing, self.slotClass)
        }
        let allocated = JSSlotBuffer.allocate(slotClass)
        self.slots = allocated
        self.slotClass = slotClass
        return allocated
    }

    /// Takes the prototype, for the destruction of the object. The caller owns its reference.
    @inline(__always)
    func takePrototype() -> Unmanaged<JSObject>? {
        defer { prototypeRef = nil }
        return prototypeRef
    }

    func clearBuiltinSlots() {
        takeBuiltinSlotRef()?.release()
    }

    /// Replaces an element that the array has. Returns false when `index` is out of range.
    @inline(__always)
    func replaceElement(at index: Int, with value: JSValue) -> Bool {
        noteStored(value)
        return elements.replace(at: index, with: value)
    }

    /// Adds an element behind the last one. The array gets longer if it had no hole there.
    @inline(__always)
    func appendElement(_ value: JSValue) {
        noteStored(value)
        elements.append(value)
    }

    func appendElements(_ values: [JSValue]) {
        values.withUnsafeBufferPointer { appendElements($0) }
    }

    func appendElements(_ values: UnsafeBufferPointer<JSValue>) {
        guard let first = values.baseAddress, !values.isEmpty else { return }
        noteStored(values)
        elements.extend(by: values.count).initializeCopies(of: first, count: values.count)
    }

    /// Adds `count` elements behind the last one. `value` must not run any code that can use the object.
    @inline(__always)
    func addElements(_ count: Int, _ value: (Int) -> JSValue) {
        guard count > 0 else { return }
        let added = elements.extend(by: count)
        for index in 0..<count { (added + index).initialize(to: value(index)) }
        noteStored(UnsafeBufferPointer(start: added, count: count))
    }

    /// Adds elements behind the last one and takes them away from `values`.
    @inline(__always)
    func moveElements(from values: UnsafeMutablePointer<JSValue>, count: Int) {
        guard count > 0 else { return }
        noteStored(UnsafeBufferPointer(start: values, count: count))
        elements.extend(by: count).moveInitialize(from: values, count: count)
    }

    /// The same for all values of a list, which is empty afterwards.
    func moveElements(from values: inout [JSValue]) {
        values.withUnsafeMutableBufferPointer { values in
            guard let first = values.baseAddress else { return }
            moveElements(from: first, count: values.count)
            // Plain values need no release.
            first.initialize(repeating: .undefined, count: values.count)
        }
        values = []
    }

    /// Exchanges the first elements with the values of a list.
    func exchangeElements(_ values: inout [JSValue]) {
        values.withUnsafeMutableBufferPointer { values in
            noteStored(UnsafeBufferPointer(values))
            let elements = elements.mutableBuffer
            for index in values.indices { swap(&elements[index], &values[index]) }
        }
    }

    /// Adds copies of `count` elements of `source`, which can be this object, behind the last one.
    @inline(__always)
    func appendElements(of source: JSObject, from start: Int, count: Int) {
        guard count > 0 else { return }
        assert(start + count <= source.elements.count)
        let added = elements.extend(by: count)
        added.initializeCopies(of: source.elements.storage(at: start), count: count)
        if source.holdsObjects { noteStored(UnsafeBufferPointer(start: added, count: count)) }
    }

    /// Replaces elements, moving those behind them. The length changes with the number of elements, which
    /// takes an array that is complete.
    func replaceElements(_ range: Range<Int>, with values: UnsafeBufferPointer<JSValue>) {
        noteStored(values)
        // Releasing an element can run code that uses the array.
        withUnsafeTemporaryAllocation(of: JSValue.self, capacity: range.count) { removed in
            let added = elements.replace(range, movingTo: removed.baseAddress, adding: values.count)
            if let first = values.baseAddress { added.initializeCopies(of: first, count: values.count) }
            removed.baseAddress?.deinitializeRegisters(count: range.count)
        }
    }

    /// The same, with the elements that are replaced moving to `removed`, an array without any.
    func replaceElements(
        _ range: Range<Int>,
        with values: UnsafeBufferPointer<JSValue>,
        movingTo removed: JSObject
    ) {
        noteStored(values)
        let count = range.count
        let place = count > 0 ? removed.elements.extend(by: count) : nil
        let added = elements.replace(range, movingTo: place, adding: values.count)
        if let first = values.baseAddress { added.initializeCopies(of: first, count: values.count) }
        if holdsObjects, let place { removed.noteStored(UnsafeBufferPointer(start: place, count: count)) }
    }

    /// Copies elements over others of the same array.
    func copyElements(from start: Int, to target: Int, count: Int) {
        guard count > 0, start != target else { return }
        withUnsafeTemporaryAllocation(of: JSValue.self, capacity: count) { values in
            let first = values.baseAddress.unsafelyUnwrapped
            first.initializeCopies(of: elements.storage(at: start), count: count)
            for index in 0..<count {
                swap(&first[index], &elements.mutableBuffer[target + index])
            }
            first.deinitializeRegisters(count: count)
        }
    }

    func reserveElements(_ capacity: Int) { elements.reserveCapacity(capacity) }

    /// Removes the last element of an array that is complete.
    func popElement() -> JSValue? { elements.popLast() }

    /// Removes the first element of an array that is complete and not empty.
    func removeFirstElement() -> JSValue { elements.removeFirst() }

    func reverseElements() { elements.reverse() }

    /// Adds two elements to an array that has none, without allocating an intermediate list.
    @inline(__always)
    func initializePair(_ first: JSValue, _ second: JSValue) {
        let added = elements.extend(by: 2)
        added.initialize(to: first)
        (added + 1).initialize(to: second)
        if case .object = first { noteStored(first) }
        if case .object = second { noteStored(second) }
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
        noteStored(value)
        assert(slots != nil && index < shape.slotCount, "the slot is not in use")
        swap(&value, &slots.unsafelyUnwrapped[Int(index)])
    }

    @inline(__always)
    private func growSlots(from count: Int, toHold needed: Int) {
        if needed <= JSSlotBuffer.capacity(of: slotClass) { return }
        growSlotsSlow(from: count, toHold: needed)
    }

    @inline(never)
    private func growSlotsSlow(from count: Int, toHold needed: Int) {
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
    var instanceSlots: Int {
        scriptFunction.map { Int($0.node._withUnsafeGuaranteedRef { $0.instanceSlots }) } ?? 0
    }

    /// Makes room for `count` more values.
    @inline(__always)
    func reserveSlots(_ count: Int) {
        guard count > 0 else { return }
        let used = Int(shape.slotCount)
        growSlots(from: used, toHold: used + count)
    }

    /// Whether this object already matches the slot count and buffer sizing learned for `node`.
    @inline(__always)
    func matchesInstanceLayout(of node: JSFunctionNode) -> Bool {
        let count = shape.slotCount
        return count == node.instanceSlots
            && JSSlotBuffer.capacity(of: slotClass) <= max(2 * Int(count), 4)
    }

    /// Gives back reserved room if the object uses less than half of it.
    @inline(__always)
    func trimSlots() {
        guard JSSlotBuffer.capacity(of: slotClass) > max(2 * Int(shape.slotCount), 4) else { return }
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
        noteStored(UnsafeBufferPointer(start: buffer, count: values.count))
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
            source.shapeID != 0, source.hostProperties == nil, hostProperties == nil, !isProxy,
            let realm, source.realm === realm
        else { return false }
        let values = source.storedValues
        if source.holdsObjects { noteStored(values) }
        growSlots(from: 0, toHold: values.count)
        if let slots, let start = values.baseAddress {
            slots.initializeCopies(of: start, count: values.count)
        }
        shape = next
        refreshShapeID()
        return true
    }

    /// Copies every property of `source` except those in `excluded` into an empty ordinary object.
    /// Returns the number of source properties on success (for step charging), or nil with nothing
    /// copied if `source` or `self` requires the general path.
    func copyStored(
        of source: JSObject,
        excluding excluded: UnsafeBufferPointer<JSPropertyKey>
    ) -> Int? {
        let sourceShape = source.shape
        guard shape.isEmptyRoot, shape.kindClass == .ordinary, !isProxy, hostProperties == nil,
            sourceShape.kindClass == .ordinary, sourceShape.flags.contains(.allPlain),
            sourceShape.flags.isDisjoint(with: [.dictionary, .mayHoldIndexKeys, .hasSymbols]),
            source.shapeID != 0, source.hostProperties == nil,
            let realm, source.realm === realm
        else { return nil }
        let sourceCount = Int(sourceShape.count)
        guard sourceCount > 0, sourceCount <= 64 else {
            return sourceCount == 0 ? 0 : nil
        }
        if excluded.isEmpty, !sourceShape.flags.contains(.nonExtensible), shareStored(of: source) {
            return sourceCount
        }
        guard let sourceSlots = source.slots else { return nil }
        let properties = sourceShape.table.properties
        // Fast cached shape-transition path for single packed-ASCII string key exclusion (e.g. `{ a, ...rest }`).
        if excluded.count == 1, case .string(let excludedStr) = excluded[0],
            let packed = excludedStr.packedASCII,
            let cached = realm.lookupCopyStoredPlan(sourceShapeID: source.shapeID, excluded: packed)
        {
            let keptCount = Int(cached.keptCount)
            if keptCount == 0 { return sourceCount }
            let skippedMask = cached.skippedMask
            if source.holdsObjects {
                for index in 0..<sourceCount where (skippedMask & (1 << UInt64(index))) == 0 {
                    if (sourceSlots + Int(properties[index].slot)).isObject {
                        beginHoldingObjects()
                        break
                    }
                }
            }
            growSlots(from: 0, toHold: keptCount)
            let destSlots = slots.unsafelyUnwrapped
            var written = 0
            for index in 0..<sourceCount where (skippedMask & (1 << UInt64(index))) == 0 {
                (destSlots + written).initializeCopy(of: sourceSlots + Int(properties[index].slot))
                written += 1
            }
            assert(written == keptCount)
            shape = cached.targetShape
            shapeID = cached.targetShape.id
            return sourceCount
        }
        var skippedMask: UInt64 = 0
        var skippedCount = 0
        var nextShape = realm.shapes.root(.ordinary)
        let keys = sourceShape.table.keys
        for index in 0..<sourceCount {
            let key = keys[index]
            if Self.isExcluded(key, by: excluded) {
                skippedMask |= 1 << UInt64(index)
                skippedCount += 1
            } else {
                guard let child = realm.shapes.child(of: nextShape, .add(key, .plain), origin: .data) else {
                    return nil
                }
                nextShape = child
            }
        }
        let keptCount = sourceCount - skippedCount
        if excluded.count == 1, case .string(let excludedStr) = excluded[0],
            let packed = excludedStr.packedASCII, nextShape.id != 0
        {
            realm.storeCopyStoredPlan(
                sourceShapeID: source.shapeID,
                excluded: packed,
                targetShape: nextShape,
                skippedMask: skippedMask,
                keptCount: UInt8(keptCount)
            )
        }
        if keptCount == 0 { return sourceCount }
        if source.holdsObjects {
            for index in 0..<sourceCount where (skippedMask & (1 << UInt64(index))) == 0 {
                if (sourceSlots + Int(properties[index].slot)).isObject {
                    beginHoldingObjects()
                    break
                }
            }
        }
        growSlots(from: 0, toHold: keptCount)
        let destSlots = slots.unsafelyUnwrapped
        var written = 0
        for index in 0..<sourceCount where (skippedMask & (1 << UInt64(index))) == 0 {
            (destSlots + written).initializeCopy(of: sourceSlots + Int(properties[index].slot))
            written += 1
        }
        assert(written == keptCount)
        shape = nextShape
        refreshShapeID()
        return sourceCount
    }

    /// Copies all plain data properties of `source` into `self` with `Object.assign` semantics.
    /// Calls `charge(count)` before mutating `self`. Returns false with nothing mutated if either
    /// object or the prototype chain requires the general path.
    func assignPlainData(from source: JSObject, charge: (Int) throws -> Void) rethrows -> Bool {
        let sourceShape = source.shape
        guard sourceShape.kindClass == .ordinary, !sourceShape.isDictionary,
            sourceShape.flags.contains(.allPlain),
            sourceShape.flags.isDisjoint(with: [.mayHoldIndexKeys, .hasSymbols]),
            source.shapeID != 0, source.hostProperties == nil
        else { return false }
        let sourceCount = Int(sourceShape.count)
        guard sourceCount > 0 else { return true }
        if source === self {
            try charge(sourceCount)
            return true
        }
        guard shape.kindClass == .ordinary, !isProxy, hostProperties == nil,
            !flags.contains(.usesIntrinsicPrototype)
        else { return false }
        if shape === sourceShape {
            // All of these slots are already writable own properties on both objects.
            try charge(sourceCount)
            guard let sourceSlots = source.slots, let destSlots = slots else { return true }
            if source.holdsObjects && !holdsObjects { beginHoldingObjects() }
            let properties = sourceShape.table.properties
            for index in 0..<sourceCount {
                let slotOffset = Int(properties[index].slot)
                let src = sourceSlots + slotOffset
                let dst = destSlots + slotOffset
                if dst.words.pointee.isReferenceFree && src.words.pointee.isReferenceFree {
                    dst.words.pointee = src.words.pointee
                } else {
                    dst.store(src.pointee)
                }
            }
            return true
        }
        // Each key stops at its first descriptor. The chain cannot change during
        // validation, so later keys can reuse checks on the shared prefix.
        let start = prototypeRef
        var unchecked = start?.toOpaque()
        let hasOwnKeys = shape.count != 0
        let keys = sourceShape.table.keys
        var absentCount = 0
        for index in 0..<sourceCount {
            let key = keys[index]
            if hasOwnKeys, let existing = shape.index(of: key) {
                let attributes = shape.property(at: existing).attributes
                guard attributes.isData, attributes.contains(.writable) else { return false }
            } else {
                guard extensible else { return false }
                var walk = start
                while let ref = walk {
                    let candidate = ref.takeUnretainedValue()
                    if ref.toOpaque() == unchecked {
                        guard !candidate.isProxy, candidate.hostProperties == nil,
                            !candidate.flags.contains(.usesIntrinsicPrototype),
                            candidate.shape.kindClass == .ordinary || candidate.shape.kindClass == .function
                        else { return false }
                        unchecked = candidate.prototypeRef?.toOpaque()
                    }
                    if let protoIndex = candidate.shape.index(of: key) {
                        let attributes = candidate.shape.property(at: protoIndex).attributes
                        guard attributes.isData, attributes.contains(.writable) else { return false }
                        break
                    }
                    walk = candidate.prototypeRef
                }
                absentCount += 1
            }
        }
        try charge(sourceCount)
        if shape.isEmptyRoot, absentCount == sourceCount, shareStored(of: source) {
            return true
        }
        guard let sourceSlots = source.slots else { return true }
        let sourceProperties = sourceShape.table.properties
        if absentCount > 1 { reserveSlots(absentCount) }
        if absentCount == sourceCount {
            for index in 0..<sourceCount {
                guard case .string(let name) = keys[index] else { continue }
                appendData(name, sourceSlots[Int(sourceProperties[index].slot)], origin: .data)
            }
        } else if absentCount == 0 {
            guard let destSlots = slots else { return true }
            if source.holdsObjects && !holdsObjects { beginHoldingObjects() }
            for index in 0..<sourceCount {
                guard let existing = shape.index(of: keys[index]) else { continue }
                let src = sourceSlots + Int(sourceProperties[index].slot)
                let dst = destSlots + Int(shape.property(at: existing).slot)
                if dst.words.pointee.isReferenceFree && src.words.pointee.isReferenceFree {
                    dst.words.pointee = src.words.pointee
                } else {
                    dst.store(src.pointee)
                }
            }
        } else {
            for index in 0..<sourceCount {
                guard case .string(let name) = keys[index] else { continue }
                let src = sourceSlots + Int(sourceProperties[index].slot)
                if let existing = shape.index(of: keys[index]) {
                    let dst = slots.unsafelyUnwrapped + Int(shape.property(at: existing).slot)
                    if dst.words.pointee.isReferenceFree && src.words.pointee.isReferenceFree {
                        dst.words.pointee = src.words.pointee
                    } else {
                        storeSlot(shape.property(at: existing).slot, src.pointee)
                    }
                } else {
                    appendData(name, src.pointee, origin: .data)
                }
            }
        }
        return true
    }

    @inline(__always)
    private static func isExcluded(
        _ key: JSShapeKey,
        by excluded: UnsafeBufferPointer<JSPropertyKey>
    ) -> Bool {
        for index in 0..<excluded.count {
            switch (key, excluded[index]) {
            case (.string(let left), .string(let right)):
                if left == right { return true }
            case (.symbol(let left), .symbol(let right)):
                if left === right { return true }
            default: break
            }
        }
        return false
    }

    // MARK: Reading

    /// The property at an index of the shape. Nil for a lazy one without a value.
    private func property(at index: Int) -> JSProperty? {
        let stored = shape.property(at: index)
        if stored.attributes.contains(.lazy) { return lazyProperty(at: index, stored) }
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
            let stored = shape.property(at: index)
            if stored.attributes.contains(.lazy) {
                let key = shape.key(at: index)
                if (kind == .error && key == .string(Self.lazyStackKey))
                    || (kind == .function && key == .string(Self.lazyPrototypeKey))
                {
                    // Creating the value changes the shape, but not the index.
                    _ = property(at: index)
                    return shape.property(at: index)
                }
            }
            return stored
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
        } else if isProxy {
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

    /// The storage of such a slot, for a use of the value that ends before any other code runs.
    @_transparent
    func cachedStorage(at slot: UInt32) -> UnsafeMutablePointer<JSValue> {
        slots.unsafelyUnwrapped + Int(slot)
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

    /// The slot index of an exposed own data property, without copying the stored `JSValue`.
    @inline(__always)
    func ownDataSlot(packed: PackedASCII) -> UInt32? {
        guard let index = shape.index(packed: packed), exposesStored(packed) else { return nil }
        let property = shape.property(at: index)
        return property.attributes.isData ? property.slot : nil
    }

    /// The slot index of an exposed own data property for a non-inline string key.
    @inline(__always)
    func ownDataSlot(name: JSString) -> UInt32? {
        guard let index = shape.index(of: .string(name)), exposesStored(nil) else { return nil }
        let property = shape.property(at: index)
        return property.attributes.isData ? property.slot : nil
    }

    /// Reads an exposed own data property into `dst` (which must hold plain/uninitialized storage),
    /// avoiding ARC when the stored value is reference-free.
    @inline(__always)
    func directOwnData(packed: PackedASCII, into dst: UnsafeMutablePointer<JSValue>) -> Bool {
        guard hostProperties?.value == nil, let slot = ownDataSlot(packed: packed) else { return false }
        let source = cachedStorage(at: slot)
        if source.words.pointee.isReferenceFree {
            dst.words.pointee = source.words.pointee
        } else {
            dst.initialize(to: source.pointee)
        }
        return true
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
        guard !isProxy else { return false }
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
        !isProxy && storesIntegerNames && hostProperties?.value == nil && hostProperties?.lazy == nil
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

    /// Same as `allowsShadowing(_:_:)` when the key is already packed ASCII.
    @inline(__always)
    func allowsShadowing(packed: PackedASCII) -> (found: Bool, allowed: Bool)? {
        guard lacksUnstoredName(packed) else { return nil }
        guard let index = shape.index(packed: packed) else { return (false, true) }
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
        assert(next.transition == .add(.string(name), .plain), "another property")
        appendCached(value, reaching: next)
    }

    /// Adds the value of a property that turned an object of the same shape into one of the shape `next`.
    @inline(__always)
    func appendCached(_ value: JSValue, reaching next: JSShape) {
        assert(next.parent === shape && next.slotCount == shape.slotCount + 1, "another shape")
        noteStored(value)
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

    /// Replaces an existing own writable data property directly from a register pointer, avoiding ARC
    /// when both the existing slot and new value hold no heap references.
    @inline(__always)
    func replaceOwnWritableData(packed: PackedASCII, from value: UnsafePointer<JSValue>) -> Bool {
        guard storesName(packed), let index = shape.index(packed: packed) else { return false }
        let property = shape.property(at: index)
        guard property.attributes.isData, property.attributes.contains(.writable) else { return false }
        let target = cachedStorage(at: property.slot)
        if target.words.pointee.isReferenceFree, value.words.pointee.isReferenceFree {
            target.words.pointee = value.words.pointee
            return true
        }
        storeSlot(property.slot, value.pointee)
        return true
    }

    /// Replaces an existing own writable data property for a non-inline string key.
    @inline(__always)
    func replaceOwnWritableData(name: JSString, from value: UnsafePointer<JSValue>) -> Bool {
        guard storesName(nil), let index = shape.index(of: .string(name)) else { return false }
        let property = shape.property(at: index)
        guard property.attributes.isData, property.attributes.contains(.writable) else { return false }
        let target = cachedStorage(at: property.slot)
        if target.words.pointee.isReferenceFree, value.words.pointee.isReferenceFree {
            target.words.pointee = value.words.pointee
            return true
        }
        storeSlot(property.slot, value.pointee)
        return true
    }

    /// Inserts an absent plain data property using an already-packed key, skipping redundant shape
    /// lookup and `.undefined` pre-initialization when appending to a dictionary slot.
    @inline(__always)
    func appendPlainData(packed: PackedASCII, _ value: UnsafePointer<JSValue>, origin: JSKeyOrigin) {
        if shape.isDictionary {
            if value.isObject, !holdsObjects { beginHoldingObjects() }
            let count = Int(shape.slotCount)
            let name = JSString.unpackPackedASCII(packed)
            let slot = shape.addPlainString(name, packed: packed).slot
            let needed = Int(shape.slotCount)
            if needed > count {
                growSlots(from: count, toHold: needed)
                if slot == UInt32(count), needed == count + 1 {
                    (slots.unsafelyUnwrapped + count).initializeCopy(of: value)
                } else {
                    if let slots {
                        (slots + count).initialize(repeating: .undefined, count: needed - count)
                    }
                    storeSlot(slot, value.pointee)
                }
            } else {
                let target = slots.unsafelyUnwrapped + Int(slot)
                if target.holdsPlainData {
                    target.initializeCopy(of: value)
                } else {
                    storeSlot(slot, value.pointee)
                }
            }
            if shapeID != 0 || shape.id != 0 { refreshShapeID() }
            return
        }
        appendData(JSString.unpackPackedASCII(packed), value.pointee, origin: origin)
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
        noteStored(value)
        noteStored(second)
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
            let needed = Int(shape.slotCount)
            if needed == count + 1, slot == UInt32(count), !attributes.contains(.accessor) {
                growSlots(from: count, toHold: needed)
                (slots.unsafelyUnwrapped + count).initialize(to: value)
            } else {
                fillSlots(from: count)
                storeSlot(slot, value)
                if attributes.contains(.accessor) { storeSlot(slot + 1, second) }
            }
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
        let packed: PackedASCII?
        let index: Int?
        if case .string(let name) = key, let p = name.packedASCII {
            packed = p
            index = shape.index(packed: p)
        } else {
            packed = nil
            index = shape.index(of: JSShapeKey(key))
        }
        guard let index else { return }
        removeStored(at: index, property: shape.property(at: index), packed: packed)
    }

    @inline(__always)
    private func removeStored(at index: Int, property: JSShapeProperty, packed: PackedASCII?) {
        let attributes = property.attributes
        if attributes.isData, attributes.isDisjoint(with: [.lazy, .host]),
            let slots, (slots + Int(property.slot)).holdsPlainData
        {
            if let previous = shape.parent(removing: index) {
                shape = previous
                refreshShapeID()
            } else {
                useDictionaryProperties()
                shape.remove(index, packed: packed)
                if shapeID != 0 || shape.id != 0 { refreshShapeID() }
            }
            return
        }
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
            shape.remove(index, packed: packed)
        }
        refreshShapeID()
        withExtendedLifetime((source, values)) {}
    }

    // MARK: Class elements

    /// Gives the object a constant-initialized field of its class without an extra value copy on the
    /// fast remembered-shape path.
    @inline(__always)
    func addConstantField(_ field: inout JSClassElements.Field, _ realm: JSRealm) -> Bool {
        if shapeID == field.addition.before, field.addition.generation == realm.shapes.generation.pointee,
            let next = field.addition.after
        {
            next._withUnsafeGuaranteedRef { nextShape in
                assert(
                    nextShape.parent === shape && nextShape.slotCount == shape.slotCount + 1,
                    "another shape"
                )
                noteStored(field.constant)
                let count = Int(shape.slotCount)
                growSlots(from: count, toHold: count + 1)
                (slots.unsafelyUnwrapped + count).initialize(to: field.constant)
                shape = nextShape
                shapeID = nextShape.id
            }
            return true
        }
        return addField(&field, field.constant, realm)
    }

    /// Gives the object a field of its class, or returns false if that takes a definition that can fail.
    @inline(__always)
    func addField(_ field: inout JSClassElements.Field, _ value: JSValue, _ realm: JSRealm) -> Bool {
        if shapeID == field.addition.before, field.addition.generation == realm.shapes.generation.pointee,
            let next = field.addition.after
        {
            next._withUnsafeGuaranteedRef { appendCached(value, reaching: $0) }
            return true
        }
        let key = field.key
        return add(value, &field.addition, realm) {
            switch key {
            case .property(.string(let name)):
                let packed = name.packedASCII
                guard canAppendData(name, packed) else { return false }
                appendData(name, value)
            case .property(.symbol): return false
            case .private(let name):
                guard privateElement(name) == nil else { return false }
                addPrivateElement(name, .data(value), isWritable: true)
            }
            return true
        }
    }

    /// Adds a fixed-name static data field using a per-class remembered shape transition when valid.
    @inline(__always)
    func addCachedStaticField(
        _ name: JSString,
        _ value: JSValue,
        _ addition: inout JSRememberedAddition,
        _ realm: JSRealm
    ) -> Bool {
        if shapeID == addition.before, addition.generation == realm.shapes.generation.pointee,
            let next = addition.after
        {
            next._withUnsafeGuaranteedRef { appendCached(value, reaching: $0) }
            return true
        }
        return add(value, &addition, realm) {
            guard canAppendData(name, name.packedASCII) else { return false }
            appendData(name, value)
            return true
        }
    }

    /// Gives the object a private method of its class, or returns false if it has it already.
    func addPrivateMethod(_ method: JSClassElements.PrivateMethod, _ realm: JSRealm) -> Bool {
        func add() -> Bool {
            guard privateElement(method.name) == nil else { return false }
            addPrivateElement(method.name, method.slot, isWritable: false)
            return true
        }
        guard case .data(let value) = method.slot else { return add() }
        return self.add(value, &method.addition, realm, add)
    }

    /// Adds a value as the last object with this shape got it, or with `body`.
    @inline(__always)
    private func add(
        _ value: JSValue,
        _ addition: inout JSRememberedAddition,
        _ realm: JSRealm,
        _ body: () -> Bool
    ) -> Bool {
        if shapeID == addition.before, addition.generation == realm.shapes.generation.pointee,
            let next = addition.after
        {
            next._withUnsafeGuaranteedRef { appendCached(value, reaching: $0) }
            return true
        }
        // Another realm can free the shapes of its objects while the generation of this one stays.
        guard self.realm === realm, !shape.isDictionary, let before = observedShapeID(absence: true) else {
            return body()
        }
        guard body() else { return false }
        // Adding can free shapes, so the number is read afterwards. An element of an array adds nothing
        // to its shape.
        let generation = realm.shapes.generation.pointee
        if generation != 0, !shape.isDictionary, shapeID != before {
            addition = JSRememberedAddition(
                before: before,
                generation: generation,
                after: .passUnretained(shape)
            )
        }
        return true
    }

    // MARK: Private elements

    // Private fields, methods and accessors have slots like properties, under keys that only the code of
    // their class finds. Methods are data that is not writable. None of them is enumerable, so an object
    // that has one is not taken for one whose properties are all plain.

    /// Where the object has a private element.
    func privateElement(_ name: JSPrivateName) -> JSShapeProperty? {
        shape.index(of: .privateName(name)).map(shape.property)
    }

    /// Adds a private element that the object lacks. Every kind of object can gain one, also one that is
    /// not extensible.
    func addPrivateElement(_ name: JSPrivateName, _ slot: JSProperty.Slot, isWritable: Bool) {
        switch slot {
        case .data(let value):
            addStored(.privateName(name), isWritable ? .writable : [], origin: .fixed, value)
        case .accessor(let getter, let setter):
            addStored(
                .privateName(name),
                .accessor,
                origin: .fixed,
                getter.map(JSValue.object) ?? .undefined,
                setter.map(JSValue.object) ?? .undefined
            )
        case .host: preconditionFailure("a class has no elements of the embedding application")
        }
    }

    /// Changes the value of a private field whose slot `privateElement` has returned.
    func replacePrivateField(at slot: UInt32, _ value: JSValue) { storeSlot(slot, value) }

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

    /// Whether the shape is ordinary, ordered, and has no proxies, host properties, index keys, or lazy
    /// properties, so string keys and data slots can be read directly in spec order.
    @inline(__always)
    var hasFastOrdinaryShape: Bool {
        !isProxy && hostProperties == nil && shape.kindClass == .ordinary
            && !shape.flags.contains(.mayHoldIndexKeys) && !shape.flags.contains(.hasLazy)
            && shape.table.isOrdered
    }

    @inline(__always)
    private var isAllPlainStringShape: Bool {
        !shape.isDictionary && shape.slotCount == shape.count && shape.flags.contains(.allPlain)
            && shape.flags.isDisjoint(with: [.hasSymbols, .hasPrivateNames])
    }

    /// Number of own string keys (optionally enumerable only) if `self` can be read directly from its
    /// shape table, otherwise nil.
    func countOrdinaryStringKeys(enumerableOnly: Bool) -> Int? {
        guard hasFastOrdinaryShape else { return nil }
        if isAllPlainStringShape { return Int(shape.count) }
        let visible = Int(shape.count)
        let keys = shape.table.keys
        let properties = shape.table.properties
        var count = 0
        for index in 0..<visible {
            let attributes = properties[index].attributes
            if attributes.contains(.removed) { continue }
            if enumerableOnly && !attributes.contains(.enumerable) { continue }
            if case .string = keys[index] { count += 1 }
        }
        return count
    }

    /// Counts own string keys and enumerable own string data keys if every enumerable string key is a
    /// materialized data property on a fast ordinary shape. Returns nil if any getter/host/lazy exists.
    func countEnumerableDataStringKeys() -> (strings: Int, enumerable: Int)? {
        guard hasFastOrdinaryShape else { return nil }
        if isAllPlainStringShape {
            let count = Int(shape.count)
            return (count, count)
        }
        let visible = Int(shape.count)
        let keys = shape.table.keys
        let properties = shape.table.properties
        var strings = 0
        var enumerable = 0
        for index in 0..<visible {
            let attributes = properties[index].attributes
            if attributes.contains(.removed) { continue }
            guard case .string = keys[index] else { continue }
            strings += 1
            if attributes.contains(.enumerable) {
                guard attributes.isData else { return nil }
                enumerable += 1
            }
        }
        return (strings, enumerable)
    }

    /// Appends `count` own string keys of `source` directly into `self`'s dense element buffer.
    func fillStringKeys(of source: JSObject, count: Int, enumerableOnly: Bool) {
        guard count > 0 else { return }
        let added = elements.extend(by: count)
        let keys = source.shape.table.keys
        if source.isAllPlainStringShape {
            for index in 0..<count {
                guard case .string(let name) = keys[index] else {
                    preconditionFailure("allPlain string shape contains non-string key")
                }
                (added + index).initialize(to: .string(name))
            }
            return
        }
        let properties = source.shape.table.properties
        let visible = Int(source.shape.count)
        var written = 0
        for index in 0..<visible {
            let attributes = properties[index].attributes
            if attributes.contains(.removed) { continue }
            if enumerableOnly && !attributes.contains(.enumerable) { continue }
            if case .string(let name) = keys[index] {
                (added + written).initialize(to: .string(name))
                written += 1
            }
        }
        assert(written == count)
    }

    /// Appends `count` enumerable own string data values of `source` directly into `self`'s dense
    /// element buffer.
    func fillValues(of source: JSObject, count: Int) {
        guard count > 0 else { return }
        guard let sourceSlots = source.slots else { return }
        let added = elements.extend(by: count)
        if source.isAllPlainStringShape {
            added.initializeCopies(of: sourceSlots, count: count)
        } else {
            let keys = source.shape.table.keys
            let properties = source.shape.table.properties
            let visible = Int(source.shape.count)
            var written = 0
            for index in 0..<visible {
                let property = properties[index]
                if property.attributes.contains(.removed) || !property.attributes.contains(.enumerable) {
                    continue
                }
                if case .string = keys[index] {
                    (added + written).initializeCopy(of: sourceSlots + Int(property.slot))
                    written += 1
                }
            }
            assert(written == count)
        }
        if source.holdsObjects { noteStored(UnsafeBufferPointer(start: added, count: count)) }
    }

    /// Visits enumerable own string data `(key, value)` pairs in creation order. The caller must have
    /// validated `countEnumerableDataStringKeys()`.
    func forEachEnumerableDataEntry(_ body: (JSString, JSValue) -> Void) {
        guard let sourceSlots = slots else { return }
        let keys = shape.table.keys
        let visible = Int(shape.count)
        if isAllPlainStringShape {
            for index in 0..<visible {
                guard case .string(let name) = keys[index] else {
                    preconditionFailure("allPlain string shape contains non-string key")
                }
                body(name, sourceSlots[index])
            }
            return
        }
        let properties = shape.table.properties
        for index in 0..<visible {
            let property = properties[index]
            if property.attributes.contains(.removed) || !property.attributes.contains(.enumerable) {
                continue
            }
            if case .string(let name) = keys[index] {
                body(name, sourceSlots[Int(property.slot)])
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
}
