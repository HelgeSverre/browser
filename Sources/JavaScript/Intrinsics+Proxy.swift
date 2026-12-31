/// The `[[ProxyTarget]]` and `[[ProxyHandler]]` of a proxy. Both are nil once the proxy is revoked.
final class JSProxy {
    var target: JSObject? {
        didSet { targetRef = target.map(Unmanaged.passUnretained) }
    }
    var handler: JSObject? {
        didSet { handlerRef = handler.map(Unmanaged.passUnretained) }
    }
    private(set) var targetRef: Unmanaged<JSObject>?
    private(set) var handlerRef: Unmanaged<JSObject>?
    /// The host shows an object of another realm. That object keeps the invariants itself, and the
    /// target is a placeholder.
    let isView: Bool
    /// What a view holds in another realm.
    var foreign: JSForeignReference?
    /// The embedder checks that the viewed realm is still accessible.
    var realmView: JSRealmView?
    /// Cached own-data trap slots on `handler`, keyed by `handler.shapeID` (0 = uncached).
    var getTrapShape: UInt32 = 0
    var getTrapSlot: UInt32 = 0
    var setTrapShape: UInt32 = 0
    var setTrapSlot: UInt32 = 0
    var hasTrapShape: UInt32 = 0
    var hasTrapSlot: UInt32 = 0
    var ownKeysTrapShape: UInt32 = 0
    var ownKeysTrapSlot: UInt32 = 0
    /// The object of another realm behind a view. Built-ins find its internal slots here.
    var viewed: JSObject? { foreign?.object }

    init(target: JSObject, handler: JSObject, isView: Bool = false) {
        self.target = target
        self.handler = handler
        self.targetRef = .passUnretained(target)
        self.handlerRef = .passUnretained(handler)
        self.isView = isView
    }

    static let getTrapPacked = "get".packedASCII.unsafelyUnwrapped
    static let setTrapPacked = "set".packedASCII.unsafelyUnwrapped
    static let hasTrapPacked = "has".packedASCII.unsafelyUnwrapped
    static let ownKeysTrapPacked = "ownKeys".packedASCII.unsafelyUnwrapped

    /// Resolves a plain, enterable own-data trap function on a non-proxy, non-host handler without
    /// allocating or retaining intermediate values. Returns nil when the general path must run.
    @inline(__always)
    func resolvePlainTrap(
        packed: PackedASCII,
        cachedShape: inout UInt32,
        cachedSlot: inout UInt32
    ) -> (
        target: Unmanaged<JSObject>,
        handler: Unmanaged<JSObject>,
        trap: Unmanaged<JSObject>,
        code: Unmanaged<JSBytecode>
    )? {
        guard let targetRef, let handlerRef else { return nil }
        let storage: UnsafeMutablePointer<JSValue>? = handlerRef._withUnsafeGuaranteedRef { handler in
            guard handler.hostProperties == nil, !handler.isProxy else { return nil }
            let shapeID = handler.shapeID
            if shapeID != 0, shapeID == cachedShape {
                return handler.cachedStorage(at: cachedSlot)
            }
            guard let index = handler.shape.index(packed: packed),
                case let property = handler.shape.property(at: index),
                property.attributes.isData,
                property.attributes.isDisjoint(with: [.host, .lazy])
            else { return nil }
            if shapeID != 0 {
                cachedShape = shapeID
                cachedSlot = property.slot
            }
            return handler.cachedStorage(at: property.slot)
        }
        guard let storage, storage.isObject else { return nil }
        let trap = storage.knownObject
        guard let code = trap._withUnsafeGuaranteedRef({ $0.codeToEnter }),
            code._withUnsafeGuaranteedRef({ $0.isPlainGetter })
        else { return nil }
        return (targetRef, handlerRef, trap, code)
    }
}

extension JSObject {
    typealias ResolvedPlainProxyTrap = (
        target: Unmanaged<JSObject>,
        handler: Unmanaged<JSObject>,
        trap: Unmanaged<JSObject>,
        code: Unmanaged<JSBytecode>
    )

    @inline(__always)
    func resolvePlainProxyGetTrap() -> ResolvedPlainProxyTrap? {
        guard let proxyRef else { return nil }
        return proxyRef._withUnsafeGuaranteedRef {
            $0.resolvePlainTrap(
                packed: JSProxy.getTrapPacked,
                cachedShape: &$0.getTrapShape,
                cachedSlot: &$0.getTrapSlot
            )
        }
    }

    @inline(__always)
    func resolvePlainProxySetTrap() -> ResolvedPlainProxyTrap? {
        guard let proxyRef else { return nil }
        return proxyRef._withUnsafeGuaranteedRef {
            $0.resolvePlainTrap(
                packed: JSProxy.setTrapPacked,
                cachedShape: &$0.setTrapShape,
                cachedSlot: &$0.setTrapSlot
            )
        }
    }

    @inline(__always)
    func resolvePlainProxyHasTrap() -> ResolvedPlainProxyTrap? {
        guard let proxyRef else { return nil }
        return proxyRef._withUnsafeGuaranteedRef {
            $0.resolvePlainTrap(
                packed: JSProxy.hasTrapPacked,
                cachedShape: &$0.hasTrapShape,
                cachedSlot: &$0.hasTrapSlot
            )
        }
    }
}

/// The essential internal methods of an object. Each one runs the trap of a proxy and checks the
/// invariants the trap must keep, or falls back to the ordinary behaviour.
extension JSInterpreter {
    /// A live proxy with one of its traps, or nil for the trap when the handler does not define it.
    private struct ProxyTrap {
        let target: JSObject
        let handler: JSObject
        let function: JSValue?

        @inline(__always)
        func call(_ interpreter: JSInterpreter) throws -> JSValue {
            try interpreter.callBack(function ?? .undefined, this: .object(handler), count: 1) { _ in
                .object(target)
            }
        }

        @inline(__always)
        func call(_ interpreter: JSInterpreter, _ first: JSValue) throws -> JSValue {
            try interpreter.callBack(function ?? .undefined, this: .object(handler), count: 2) {
                $0 == 0 ? .object(target) : first
            }
        }

        @inline(__always)
        func call(_ interpreter: JSInterpreter, _ first: JSValue, _ second: JSValue) throws -> JSValue {
            try interpreter.callBack(function ?? .undefined, this: .object(handler), count: 3) {
                switch $0 {
                case 0: .object(target)
                case 1: first
                default: second
                }
            }
        }

        @inline(__always)
        func call(
            _ interpreter: JSInterpreter,
            _ first: JSValue,
            _ second: JSValue,
            _ third: JSValue
        ) throws -> JSValue {
            try interpreter.callBack(function ?? .undefined, this: .object(handler), count: 4) {
                switch $0 {
                case 0: .object(target)
                case 1: first
                case 2: second
                default: third
                }
            }
        }
    }

    private static let getTrapPacked = "get".packedASCII.unsafelyUnwrapped
    private static let setTrapPacked = "set".packedASCII.unsafelyUnwrapped
    private static let hasTrapPacked = "has".packedASCII.unsafelyUnwrapped
    private static let ownKeysTrapPacked = "ownKeys".packedASCII.unsafelyUnwrapped

    /// Runs `body` for a proxy operation.
    @inline(__always)
    private func withTrap<T>(
        _ proxy: JSProxy,
        _ name: String,
        packed: PackedASCII? = nil,
        _ body: (ProxyTrap) throws -> T
    ) throws -> T {
        guard let target = proxy.target, let handler = proxy.handler else {
            throw JSError.type("cannot perform '\(name)' on a revoked proxy")
        }
        try step()
        let function: JSValue
        if let packed, handler.hostProperties?.value == nil, let own = handler.ownData(packed: packed) {
            function = own
        } else {
            function = try get(handler, name)
        }
        if JSInterpreter.isNullish(function) {
            return try body(ProxyTrap(target: target, handler: handler, function: nil))
        }
        guard JSInterpreter.isCallable(function) else {
            throw JSError.type("the proxy trap '\(name)' is not a function")
        }
        return try body(ProxyTrap(target: target, handler: handler, function: function))
    }

    /// True if `target` is guaranteed to have either no own property for `key` or a configurable
    /// non-lazy own property (and is extensible when `requiresExtensible` is true), so proxy
    /// `get`/`set`/`has` invariants hold without materializing `JSProperty`.
    @inline(__always)
    private func hasNoFixedOwnProperty(
        _ target: JSObject,
        _ key: JSPropertyKey,
        requiresExtensible: Bool = false
    ) -> Bool {
        guard target.storesEveryNamedProperty else { return false }
        if requiresExtensible && !target.extensible { return false }
        if target.shape.flags.contains(.allPlain) { return true }
        guard case .string(let name) = key else { return false }
        let index =
            name.packedASCII.flatMap { target.shape.index(packed: $0) }
            ?? target.shape.index(of: .string(name))
        guard let index else { return true }
        let attributes = target.shape.property(at: index).attributes
        return attributes.contains(.configurable) && !attributes.contains(.lazy)
    }

    private static func sameObject(_ left: JSObject?, _ right: JSObject?) -> Bool { left === right }

    // MARK: Prototype and extensibility

    /// `[[GetPrototypeOf]]`.
    func getPrototypeOf(_ object: JSObject) throws -> JSObject? {
        guard let proxy = object.proxy else { return prototype(of: object) }
        return try withTrap(proxy, "getPrototypeOf") { trap in
            guard trap.function != nil else { return try getPrototypeOf(trap.target) }
            let prototype: JSObject?
            switch try trap.call(self) {
            case .object(let result): prototype = result
            case .null: prototype = nil
            default: throw JSError.type("the 'getPrototypeOf' trap must return an object or null")
            }
            if try proxy.isView || isExtensible(trap.target) { return prototype }
            guard JSInterpreter.sameObject(prototype, try getPrototypeOf(trap.target)) else {
                throw JSError.type("the 'getPrototypeOf' trap disagrees with a non-extensible target")
            }
            return prototype
        }
    }

    /// `[[SetPrototypeOf]]` of a proxy.
    func setPrototypeOf(proxy: JSProxy, to prototype: JSObject?) throws -> Bool {
        try withTrap(proxy, "setPrototypeOf") { trap in
            let value = prototype.map(JSValue.object) ?? .null
            guard trap.function != nil else { return try setPrototype(of: .object(trap.target), to: value) }
            guard JSInterpreter.toBoolean(try trap.call(self, value)) else { return false }
            if try proxy.isView || isExtensible(trap.target) { return true }
            guard JSInterpreter.sameObject(prototype, try getPrototypeOf(trap.target)) else {
                throw JSError.type("the 'setPrototypeOf' trap disagrees with a non-extensible target")
            }
            return true
        }
    }

    /// `[[IsExtensible]]`.
    func isExtensible(_ object: JSObject) throws -> Bool {
        guard let proxy = object.proxy else { return object.extensible }
        return try withTrap(proxy, "isExtensible") { trap in
            guard trap.function != nil else { return try isExtensible(trap.target) }
            let result = JSInterpreter.toBoolean(try trap.call(self))
            guard try proxy.isView || result == isExtensible(trap.target) else {
                throw JSError.type("the 'isExtensible' trap disagrees with its target")
            }
            return result
        }
    }

    /// `[[PreventExtensions]]`.
    func preventExtensions(_ object: JSObject) throws -> Bool {
        guard let proxy = object.proxy else {
            guard object.hostOperations == nil else { return false }
            // `IsTypedArrayFixedLength`: a later resize could add elements.
            if object.typedArray?.isResizable == true { return false }
            object.restrictStored(.preventExtensions)
            return true
        }
        return try withTrap(proxy, "preventExtensions") { trap in
            guard trap.function != nil else { return try preventExtensions(trap.target) }
            let result = JSInterpreter.toBoolean(try trap.call(self))
            if result, !proxy.isView, try isExtensible(trap.target) {
                throw JSError.type("the 'preventExtensions' trap left its target extensible")
            }
            return result
        }
    }

    // MARK: Own properties

    /// `[[GetOwnProperty]]`.
    func getOwnProperty(_ object: JSObject, _ key: JSPropertyKey) throws -> JSProperty? {
        guard let proxy = object.proxy else { return object.ownProperty(key) }
        return try withTrap(proxy, "getOwnPropertyDescriptor") { trap in
            guard trap.function != nil else { return try getOwnProperty(trap.target, key) }
            let result = try trap.call(self, key.value)
            if proxy.isView {
                if case .undefined = result { return nil }
                return JSInterpreter.completed(try toPropertyDescriptor(result))
            }
            let current = try getOwnProperty(trap.target, key)
            if case .undefined = result {
                guard let current else { return nil }
                guard current.configurable, try isExtensible(trap.target) else {
                    throw JSError.type("the 'getOwnPropertyDescriptor' trap hid the property '\(key)'")
                }
                return nil
            }
            guard case .object = result else {
                throw JSError.type("the 'getOwnPropertyDescriptor' trap must return an object or undefined")
            }
            let extensible = try isExtensible(trap.target)
            let descriptor = try toPropertyDescriptor(result)
            let property = JSInterpreter.completed(descriptor)
            guard isCompatible(descriptor, with: current, extensible: extensible) else {
                throw JSError.type("the 'getOwnPropertyDescriptor' trap reported an incompatible '\(key)'")
            }
            if !property.configurable {
                guard let current, !current.configurable else {
                    throw JSError.type("the 'getOwnPropertyDescriptor' trap reported '\(key)' as fixed")
                }
                if descriptor.writable == false, !current.isAccessor, current.writable {
                    throw JSError.type("the 'getOwnPropertyDescriptor' trap reported '\(key)' as read-only")
                }
            }
            return property
        }
    }

    /// `CompletePropertyDescriptor`, as a stored property.
    private static func completed(_ descriptor: JSPropertyDescriptor) -> JSProperty {
        completePropertyDescriptor(descriptor)
    }

    /// `IsCompatiblePropertyDescriptor`.
    private func isCompatible(
        _ descriptor: JSPropertyDescriptor,
        with current: JSProperty?,
        extensible: Bool
    ) -> Bool {
        isCompatiblePropertyDescriptor(descriptor, with: current, extensible: extensible)
    }

    /// `FromPropertyDescriptor` for a descriptor that may lack fields.
    private func descriptorObject(_ descriptor: JSPropertyDescriptor) -> JSValue {
        let result = makeObject()
        func add(_ name: String, _ value: JSValue?) {
            if let value { result.defineOwn(name, JSProperty(slot: .data(value))) }
        }
        add("value", descriptor.value)
        add("writable", descriptor.writable.map(JSValue.boolean))
        if descriptor.hasGetter { add("get", descriptor.getter.map(JSValue.object) ?? .undefined) }
        if descriptor.hasSetter { add("set", descriptor.setter.map(JSValue.object) ?? .undefined) }
        add("enumerable", descriptor.enumerable.map(JSValue.boolean))
        add("configurable", descriptor.configurable.map(JSValue.boolean))
        return .object(result)
    }

    /// `[[DefineOwnProperty]]` of a proxy.
    func defineOwnProperty(proxy: JSProxy, _ key: JSPropertyKey, _ descriptor: JSPropertyDescriptor) throws
        -> Bool
    {
        try withTrap(proxy, "defineProperty") { trap in
            guard trap.function != nil else {
                return try defineOwnProperty(trap.target, key, descriptor, origin: .data)
            }
            guard JSInterpreter.toBoolean(try trap.call(self, key.value, descriptorObject(descriptor)))
            else { return false }
            if proxy.isView { return true }
            let current = try getOwnProperty(trap.target, key)
            let extensible = try isExtensible(trap.target)
            let fixes = descriptor.configurable == false
            guard let current else {
                guard extensible, !fixes else {
                    throw JSError.type("the 'defineProperty' trap added '\(key)' against its target")
                }
                return true
            }
            guard isCompatible(descriptor, with: current, extensible: extensible),
                !fixes || !current.configurable
            else { throw JSError.type("the 'defineProperty' trap defined an incompatible '\(key)'") }
            if !current.isAccessor, !current.configurable, current.writable, descriptor.writable == false {
                throw JSError.type("the 'defineProperty' trap made '\(key)' read-only against its target")
            }
            return true
        }
    }

    /// Calls a trap function with 2–4 arguments, invoking entered bytecode directly without building a
    /// closure or retaining intermediate trap records.
    @inline(__always)
    private func callTrap2(
        _ trap: JSObject,
        handler: JSObject,
        _ first: JSObject,
        _ second: JSValue
    ) throws -> JSValue {
        if let code = trap.enteredCode {
            return try code._withUnsafeGuaranteedRef { code in
                let count = code.entry.takesEveryArgument ? 2 : min(2, code.parameterCount)
                return try run(code, trap, count: count) { registers in
                    if count > 0 { registers.initialize(to: .object(first)) }
                    if count > 1 { (registers + 1).initialize(to: second) }
                    return .object(handler)
                }
            }
        }
        return try callBack(.object(trap), this: .object(handler), count: 2) {
            $0 == 0 ? .object(first) : second
        }
    }

    @inline(__always)
    private func callTrap3(
        _ trap: JSObject,
        handler: JSObject,
        _ first: JSObject,
        _ second: JSValue,
        _ third: JSValue
    ) throws -> JSValue {
        if let code = trap.enteredCode {
            return try code._withUnsafeGuaranteedRef { code in
                let count = code.entry.takesEveryArgument ? 3 : min(3, code.parameterCount)
                return try run(code, trap, count: count) { registers in
                    if count > 0 { registers.initialize(to: .object(first)) }
                    if count > 1 { (registers + 1).initialize(to: second) }
                    if count > 2 { (registers + 2).initialize(to: third) }
                    return .object(handler)
                }
            }
        }
        return try callBack(.object(trap), this: .object(handler), count: 3) {
            switch $0 {
            case 0: .object(first)
            case 1: second
            default: third
            }
        }
    }

    @inline(__always)
    private func callTrap4(
        _ trap: JSObject,
        handler: JSObject,
        _ first: JSObject,
        _ second: JSValue,
        _ third: JSValue,
        _ fourth: JSValue
    ) throws -> JSValue {
        if let code = trap.enteredCode {
            return try code._withUnsafeGuaranteedRef { code in
                let count = code.entry.takesEveryArgument ? 4 : min(4, code.parameterCount)
                return try run(code, trap, count: count) { registers in
                    if count > 0 { registers.initialize(to: .object(first)) }
                    if count > 1 { (registers + 1).initialize(to: second) }
                    if count > 2 { (registers + 2).initialize(to: third) }
                    if count > 3 { (registers + 3).initialize(to: fourth) }
                    return .object(handler)
                }
            }
        }
        return try callBack(.object(trap), this: .object(handler), count: 4) {
            switch $0 {
            case 0: .object(first)
            case 1: second
            case 2: third
            default: fourth
            }
        }
    }

    @inline(__always)
    private func resolveTrapFunction(
        _ proxy: JSProxy,
        _ name: StaticString,
        packed: PackedASCII,
        cachedShape: inout UInt32,
        cachedSlot: inout UInt32
    ) throws -> (target: JSObject, handler: JSObject, trap: JSObject?) {
        guard let target = proxy.target, let handler = proxy.handler else {
            throw JSError.type("cannot perform '\(name)' on a revoked proxy")
        }
        try step()
        if handler.hostProperties == nil, !handler.isProxy {
            let shapeID = handler.shapeID
            var storage: UnsafeMutablePointer<JSValue>?
            if shapeID != 0, shapeID == cachedShape {
                storage = handler.cachedStorage(at: cachedSlot)
            } else if let index = handler.shape.index(packed: packed),
                case let property = handler.shape.property(at: index),
                property.attributes.isData,
                property.attributes.isDisjoint(with: [.host, .lazy])
            {
                if shapeID != 0 {
                    cachedShape = shapeID
                    cachedSlot = property.slot
                }
                storage = handler.cachedStorage(at: property.slot)
            }
            if let storage {
                if storage.isObject {
                    let fn = storage.knownObject.takeUnretainedValue()
                    if fn.isCallable { return (target, handler, fn) }
                    throw JSError.type("the proxy trap '\(name)' is not a function")
                }
                if storage.isNullish { return (target, handler, nil) }
                throw JSError.type("the proxy trap '\(name)' is not a function")
            }
        }
        let raw = try get(handler, String(describing: name))
        switch raw {
        case .object(let fn) where fn.isCallable: return (target, handler, fn)
        case .undefined, .null: return (target, handler, nil)
        default: throw JSError.type("the proxy trap '\(name)' is not a function")
        }
    }

    func checkProxyHasInvariant(target: JSObject, key: JSPropertyKey) throws {
        guard !hasNoFixedOwnProperty(target, key, requiresExtensible: true),
            let current = try getOwnProperty(target, key)
        else { return }
        guard current.configurable, try isExtensible(target) else {
            throw JSError.type("the 'has' trap hid the property '\(key)'")
        }
    }

    func checkProxyGetInvariant(target: JSObject, key: JSPropertyKey, result: JSValue) throws {
        guard !hasNoFixedOwnProperty(target, key),
            let current = try getOwnProperty(target, key), !current.configurable
        else { return }
        switch current.slot {
        case .data(let value) where !current.writable:
            guard JSInterpreter.sameValue(result, value) else {
                throw JSError.type("the 'get' trap changed the read-only property '\(key)'")
            }
        case .accessor(nil, _):
            guard case .undefined = result else {
                throw JSError.type(
                    "the 'get' trap returned a value for '\(key)', which has no getter"
                )
            }
        default: break
        }
    }

    func checkProxySetInvariant(target: JSObject, key: JSPropertyKey, value: JSValue) throws {
        guard !hasNoFixedOwnProperty(target, key),
            let current = try getOwnProperty(target, key), !current.configurable
        else { return }
        switch current.slot {
        case .data(let existing) where !current.writable:
            guard JSInterpreter.sameValue(value, existing) else {
                throw JSError.type("the 'set' trap changed the read-only property '\(key)'")
            }
        case .accessor(_, nil):
            throw JSError.type("the 'set' trap accepted '\(key)', which has no setter")
        default: break
        }
    }

    /// `[[HasProperty]]` of a proxy.
    func hasProperty(proxy: JSProxy, _ key: JSPropertyKey) throws -> Bool {
        let (target, handler, trap) = try resolveTrapFunction(
            proxy,
            "has",
            packed: Self.hasTrapPacked,
            cachedShape: &proxy.hasTrapShape,
            cachedSlot: &proxy.hasTrapSlot
        )
        guard let trap else { return try hasProperty(target, key) }
        let result = JSInterpreter.toBoolean(try callTrap2(trap, handler: handler, target, key.value))
        if !result { try checkProxyHasInvariant(target: target, key: key) }
        return result
    }

    /// `[[Get]]` of a proxy.
    func get(proxy: JSProxy, _ key: JSPropertyKey, receiver: JSValue) throws -> JSValue {
        let (target, handler, trap) = try resolveTrapFunction(
            proxy,
            "get",
            packed: Self.getTrapPacked,
            cachedShape: &proxy.getTrapShape,
            cachedSlot: &proxy.getTrapSlot
        )
        guard let trap else { return try get(target, key, receiver: receiver) }
        let result = try callTrap3(trap, handler: handler, target, key.value, receiver)
        try checkProxyGetInvariant(target: target, key: key, result: result)
        return result
    }

    /// `[[Set]]` of a proxy.
    func set(proxy: JSProxy, _ key: JSPropertyKey, _ value: JSValue, receiver: JSValue) throws -> Bool {
        let (target, handler, trap) = try resolveTrapFunction(
            proxy,
            "set",
            packed: Self.setTrapPacked,
            cachedShape: &proxy.setTrapShape,
            cachedSlot: &proxy.setTrapSlot
        )
        guard let trap else {
            return try set(target, key, value, receiver: receiver, origin: .data)
        }
        guard
            JSInterpreter.toBoolean(try callTrap4(trap, handler: handler, target, key.value, value, receiver))
        else {
            return false
        }
        try checkProxySetInvariant(target: target, key: key, value: value)
        return true
    }

    /// `[[Delete]]` of a proxy.
    func deleteProperty(proxy: JSProxy, _ key: JSPropertyKey) throws -> Bool {
        try withTrap(proxy, "deleteProperty") { trap in
            guard trap.function != nil else { return try deleteProperty(trap.target, key) }
            guard JSInterpreter.toBoolean(try trap.call(self, key.value)) else { return false }
            guard let current = try getOwnProperty(trap.target, key) else { return true }
            guard current.configurable, try isExtensible(trap.target) else {
                throw JSError.type("the 'deleteProperty' trap removed the fixed property '\(key)'")
            }
            return true
        }
    }

    /// `[[OwnPropertyKeys]]`.
    func ownPropertyKeys(_ object: JSObject) throws -> [JSPropertyKey] {
        guard let proxy = object.proxy else { return object.allOwnKeys() }
        let (target, handler, trap) = try resolveTrapFunction(
            proxy,
            "ownKeys",
            packed: Self.ownKeysTrapPacked,
            cachedShape: &proxy.ownKeysTrapShape,
            cachedSlot: &proxy.ownKeysTrapSlot
        )
        guard let trap else { return try ownPropertyKeys(target) }
        let rawList: JSValue
        if let code = trap.enteredCode {
            rawList = try code._withUnsafeGuaranteedRef { code in
                let count = code.entry.takesEveryArgument ? 1 : min(1, code.parameterCount)
                return try run(code, trap, count: count) { registers in
                    if count > 0 { registers.initialize(to: .object(target)) }
                    return .object(handler)
                }
            }
        } else {
            rawList = try callBack(.object(trap), this: .object(handler), count: 1) { _ in
                .object(target)
            }
        }
        let skipInvariantCheck =
            proxy.isView
            || (target.storesEveryNamedProperty && target.extensible
                && target.shape.flags.contains(.allPlain))
        if case .object(let arr) = rawList, arr.kind == .array, !arr.isProxy, arr.elements.isComplete {
            let count = arr.elements.count
            var keys: [JSPropertyKey] = []
            keys.reserveCapacity(count)
            if skipInvariantCheck, count <= 8 {
                for index in 0..<count {
                    let key: JSPropertyKey
                    switch arr.elements[index] {
                    case .string(let name): key = .string(name)
                    case .symbol(let symbol): key = .symbol(symbol)
                    default: throw JSError.type("the 'ownKeys' trap may only return strings and symbols")
                    }
                    if keys.contains(key) {
                        throw JSError.type("the 'ownKeys' trap returned '\(key)' twice")
                    }
                    keys.append(key)
                }
                return keys
            }
            var seen: Set<JSPropertyKey> = []
            seen.reserveCapacity(count)
            for index in 0..<count {
                let key: JSPropertyKey
                switch arr.elements[index] {
                case .string(let name): key = .string(name)
                case .symbol(let symbol): key = .symbol(symbol)
                default: throw JSError.type("the 'ownKeys' trap may only return strings and symbols")
                }
                guard seen.insert(key).inserted else {
                    throw JSError.type("the 'ownKeys' trap returned '\(key)' twice")
                }
                keys.append(key)
            }
            if skipInvariantCheck { return keys }
            let extensible = try isExtensible(target)
            var fixed: [JSPropertyKey] = []
            var configurable: [JSPropertyKey] = []
            for key in try ownPropertyKeys(target) {
                try step()
                if try getOwnProperty(target, key)?.configurable == false {
                    fixed.append(key)
                } else {
                    configurable.append(key)
                }
            }
            if extensible, fixed.isEmpty { return keys }
            for key in fixed {
                guard seen.remove(key) != nil else {
                    throw JSError.type("the 'ownKeys' trap omitted the fixed property '\(key)'")
                }
            }
            if extensible { return keys }
            for key in configurable {
                guard seen.remove(key) != nil else {
                    throw JSError.type("the 'ownKeys' trap omitted '\(key)' of a non-extensible target")
                }
            }
            guard seen.isEmpty else {
                throw JSError.type("the 'ownKeys' trap added keys to a non-extensible target")
            }
            return keys
        }
        var keys: [JSPropertyKey] = []
        var seen: Set<JSPropertyKey> = []
        for element in try list(fromArrayLike: rawList) {
            let key: JSPropertyKey
            switch element {
            case .string(let name): key = .string(name)
            case .symbol(let symbol): key = .symbol(symbol)
            default: throw JSError.type("the 'ownKeys' trap may only return strings and symbols")
            }
            guard seen.insert(key).inserted else {
                throw JSError.type("the 'ownKeys' trap returned '\(key)' twice")
            }
            keys.append(key)
        }
        if skipInvariantCheck { return keys }
        let extensible = try isExtensible(target)
        var fixed: [JSPropertyKey] = []
        var configurable: [JSPropertyKey] = []
        for key in try ownPropertyKeys(target) {
            try step()
            if try getOwnProperty(target, key)?.configurable == false {
                fixed.append(key)
            } else {
                configurable.append(key)
            }
        }
        if extensible, fixed.isEmpty { return keys }
        for key in fixed {
            guard seen.remove(key) != nil else {
                throw JSError.type("the 'ownKeys' trap omitted the fixed property '\(key)'")
            }
        }
        if extensible { return keys }
        for key in configurable {
            guard seen.remove(key) != nil else {
                throw JSError.type("the 'ownKeys' trap omitted '\(key)' of a non-extensible target")
            }
        }
        guard seen.isEmpty else {
            throw JSError.type("the 'ownKeys' trap added keys to a non-extensible target")
        }
        return keys
    }

    /// The own string keys of an object, in property order.
    func ownStringKeys(_ object: JSObject) throws -> [JSString] {
        guard object.isProxy else { return object.ownStringKeys() }
        return try ownPropertyKeys(object).compactMap {
            if case .string(let name) = $0 { return name }
            return nil
        }
    }

    // MARK: Calls

    /// `[[Call]]` of a proxy.
    func call(proxy: JSProxy, this: JSValue, _ arguments: [JSValue]) throws -> JSValue {
        try withTrap(proxy, "apply") { trap in
            guard trap.function != nil else { return try call(.object(trap.target), this: this, arguments) }
            return try trap.call(self, this, .object(makeArray(arguments)))
        }
    }

    /// `[[Construct]]` of a proxy.
    func construct(proxy: JSProxy, _ arguments: [JSValue], newTarget: JSObject) throws -> JSValue {
        try withTrap(proxy, "construct") { trap in
            guard trap.function != nil else {
                return try construct(trap.target, arguments, newTarget: newTarget)
            }
            let result = try trap.call(self, .object(makeArray(arguments)), .object(newTarget))
            guard case .object = result else {
                throw JSError.type("the 'construct' trap must return an object")
            }
            return result
        }
    }

    /// `IsArray`.
    func isArray(_ value: JSValue) throws -> Bool {
        guard case .object(var object) = value else { return false }
        var remaining = limits.maximumCallDepth
        while let proxy = object.proxy {
            guard let target = proxy.target else { throw JSError.type("the proxy has been revoked") }
            guard remaining > 0 else { throw JSError.range("proxy nesting is too deep") }
            remaining -= 1
            object = target
        }
        return object.kind == .array
    }

    // MARK: Constructor

    /// `ProxyCreate`.
    func makeProxy(_ target: JSValue, _ handler: JSValue, isView: Bool = false) throws -> JSObject {
        guard case .object(let targetObject) = target, case .object(let handlerObject) = handler else {
            throw JSError.type("a proxy needs an object as its target and as its handler")
        }
        let object = makeObject(prototype: nil)
        object.proxy = JSProxy(target: targetObject, handler: handlerObject, isView: isView)
        if targetObject.isCallable {
            object.becomeCallableProxy(constructs: JSInterpreter.isConstructor(targetObject))
        }
        return object
    }

    func installProxy() {
        let proxy = makeBuiltin("Proxy", 2, constructs: true) { interpreter, _, arguments, newTarget in
            guard newTarget != nil else { throw JSError.type("the Proxy constructor requires 'new'") }
            return .object(try interpreter.makeProxy(arguments.at(0), arguments.at(1)))
        }
        globalObject.defineOwn("Proxy", .hidden(.object(proxy)))
        method(proxy, "revocable", 2) { interpreter, _, arguments, _ in
            let object = try interpreter.makeProxy(arguments.at(0), arguments.at(1))
            guard let state = object.proxy else { throw JSError.type("Proxy.revocable requires a proxy") }
            let revoke = interpreter.makeBuiltin("", 0, capturing: state) { state, _, _ in
                state.target = nil
                state.handler = nil
                return .undefined
            }
            let result = interpreter.makeObject()
            result.defineOwn("proxy", JSProperty(slot: .data(.object(object))))
            result.defineOwn("revoke", JSProperty(slot: .data(.object(revoke))))
            return .object(result)
        }
    }
}

extension JSContext {
    /// A host view whose visible properties and permissions may change between
    /// calls. Only named assignments explicitly handled by the host can succeed. Everything else
    /// goes to the object that `base` returns for a name, or for symbols and the prototype.
    package func makeHostProxy(
        keys: @escaping () throws -> [String],
        has: @escaping (String) throws -> Bool,
        read: @escaping (String) throws -> JSValue?,
        checkWrite: @escaping () throws -> Void,
        write: @escaping (String, JSValue) throws -> Bool,
        base: @escaping (String?) throws -> JSObject?
    ) throws -> JSObject {
        let handler = interpreter.makeObject(prototype: nil)
        let target = interpreter.makeObject(prototype: nil)
        func lookup(_ key: JSValue) throws -> JSValue? {
            guard case .string(let name) = key else { return nil }
            return try read(name.text)
        }
        func owner(of key: JSValue) throws -> JSObject? {
            guard case .string(let name) = key else { return try base(nil) }
            return try base(name.text)
        }
        interpreter.method(handler, "get", 3) { vm, _, args, _ in
            if case .symbol(let symbol) = args[1] {
                return try base(nil).map { try vm.get($0, .symbol(symbol)) } ?? .undefined
            }
            return try lookup(args[1]) ?? .undefined
        }
        interpreter.method(handler, "has", 2) { vm, _, args, _ in
            guard case .string(let name) = args[1] else {
                guard let object = try base(nil) else { return .boolean(false) }
                return .boolean(try vm.hasProperty(object, vm.toPropertyKey(args[1])))
            }
            return .boolean(try has(name.text))
        }
        interpreter.method(handler, "getOwnPropertyDescriptor", 2) { vm, _, args, _ in
            if let object = try owner(of: args[1]) {
                guard let property = try vm.getOwnProperty(object, vm.toPropertyKey(args[1])) else {
                    return .undefined
                }
                return vm.fromPropertyDescriptor(property)
            }
            guard let value = try lookup(args[1]) else { return .undefined }
            let descriptor = vm.makeObject(prototype: nil)
            descriptor["value"] = value
            descriptor["configurable"] = .boolean(true)
            return .object(descriptor)
        }
        interpreter.method(handler, "ownKeys", 1) { vm, _, _, _ in
            .object(vm.makeArray(try keys().map(JSValue.string)))
        }
        interpreter.method(handler, "set", 4) { _, _, args, _ in
            try checkWrite()
            guard case .string(let name) = args[1] else { return .boolean(false) }
            return .boolean(try write(name.text, args[2]))
        }
        interpreter.method(handler, "defineProperty", 3) { vm, _, args, _ in
            try checkWrite()
            guard let object = try owner(of: args[1]) else { return .boolean(false) }
            let descriptor = try vm.toPropertyDescriptor(args[2])
            return .boolean(try vm.defineOwnProperty(object, vm.toPropertyKey(args[1]), descriptor))
        }
        interpreter.method(handler, "deleteProperty", 2) { vm, _, args, _ in
            try checkWrite()
            guard let object = try owner(of: args[1]) else { return .boolean(false) }
            return .boolean(try vm.deleteProperty(object, vm.toPropertyKey(args[1])))
        }
        interpreter.method(handler, "getPrototypeOf", 1) { vm, _, _, _ in
            guard let object = try base(nil), let prototype = try vm.getPrototypeOf(object) else {
                return .null
            }
            return .object(prototype)
        }
        interpreter.method(handler, "setPrototypeOf", 2) { _, _, _, _ in .boolean(false) }
        interpreter.method(handler, "preventExtensions", 1) { _, _, _, _ in .boolean(false) }
        return try interpreter.makeProxy(.object(target), .object(handler), isView: true)
    }

    /// A dense Array proxy for observable host lists. Keeping values in the
    /// target gives the usual iterator, own keys and cycle collection.
    package func makeObservableArray(
        set: @escaping (Int, JSValue) throws -> Void,
        truncate: @escaping (Int) -> Void
    ) throws -> JSValue {
        let handler = interpreter.makeObject(prototype: nil)
        let target = interpreter.makeArray()
        func shorten(_ array: JSObject, to count: Int) -> Bool {
            guard count <= array.arrayLength else { return false }
            if count < array.arrayLength {
                truncate(count)
                _ = array.setArrayLength(count)
            }
            return true
        }
        func write(_ vm: JSInterpreter, _ array: JSObject, _ name: String, _ value: JSValue) throws -> Bool {
            if name == "length" {
                guard let count = UInt32(exactly: try vm.toNumber(value)) else {
                    throw JSError.range("Invalid array length")
                }
                return shorten(array, to: Int(count))
            }
            guard let index = JSObject.arrayIndex(name), index <= array.arrayLength else { return false }
            try set(index, value)
            array[name] = value
            return true
        }
        interpreter.method(handler, "set", 4) { vm, _, args, _ in
            guard case .object(let array) = args[0] else { return .boolean(false) }
            let key = try vm.toPropertyKey(args[1])
            if case .string(let name) = key, name == "length" || JSObject.arrayIndex(name) != nil {
                return .boolean(try write(vm, array, name.text, args[2]))
            }
            return .boolean(try vm.set(array, key, args[2], receiver: args[3]))
        }
        interpreter.method(handler, "defineProperty", 3) { vm, _, args, _ in
            guard case .object(let array) = args[0] else { return .boolean(false) }
            let key = try vm.toPropertyKey(args[1])
            let descriptor = try vm.toPropertyDescriptor(args[2])
            if case .string(let name) = key, name == "length" || JSObject.arrayIndex(name) != nil {
                let length = name == "length"
                guard !descriptor.isAccessor, descriptor.configurable != length,
                    descriptor.enumerable != length, descriptor.writable != false
                else { return .boolean(false) }
                guard let value = descriptor.value else { return .boolean(true) }
                return .boolean(try write(vm, array, name.text, value))
            }
            return .boolean(try vm.defineOwnProperty(array, key, descriptor))
        }
        interpreter.method(handler, "deleteProperty", 2) { vm, _, args, _ in
            guard case .object(let array) = args[0] else { return .boolean(false) }
            let key = try vm.toPropertyKey(args[1])
            if case .string(let name) = key, let index = JSObject.arrayIndex(name) {
                return .boolean(index == array.arrayLength - 1 && shorten(array, to: index))
            }
            return .boolean(try vm.deleteProperty(array, key))
        }
        interpreter.method(handler, "preventExtensions", 1) { _, _, _, _ in .boolean(false) }
        return .object(try interpreter.makeProxy(.object(target), .object(handler)))
    }

    package func replaceObservableArray(_ array: JSValue, with values: [JSValue]) throws {
        try requireLive()
        try interpreter.put(array, "length", .number(0))
        for (index, value) in values.enumerated() {
            try interpreter.put(array, String(index), value)
        }
    }
}
