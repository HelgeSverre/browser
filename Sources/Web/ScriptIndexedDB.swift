import DOM
import Foundation
import JavaScript
import Networking

/// W3C IndexedDB 3.0 JavaScript bindings for Window and DedicatedWorker realms.
///
/// Storage is partitioned by session and origin via `IDBStorageRegistry.shared`
/// keyed by `events.ports.storageKey`, so Window and DedicatedWorker realms on
/// the same origin share databases while distinct origins and sessions stay isolated.
final class ScriptIndexedDB: JSReferenceHolder {
    struct KeyRangeState {
        let range: IDBKeyRangeValue
    }

    final class StringListState {
        let names: () -> [String]
        init(_ names: @escaping () -> [String]) {
            self.names = names
        }
    }

    weak var context: JSContext?
    weak var events: EventInterfaces?
    weak var timers: ScriptTimers?

    // Captured realm intrinsics immune to script mutation.
    let dateConstructor: JSObject?
    let dateGetTime: JSCallback?
    let arrayIsArray: JSCallback?
    let objectHasOwn: JSCallback?
    let arrayBufferIsView: JSCallback?
    let arrayBufferByteLength: JSCallback?
    let typedArrayBuffer: JSCallback?
    let dataViewBuffer: JSCallback?

    // Installed interface prototypes.
    var factoryPrototype: JSObject!
    var databasePrototype: JSObject!
    var objectStorePrototype: JSObject!
    var indexPrototype: JSObject!
    var transactionPrototype: JSObject!
    var requestPrototype: JSObject!
    var openDBRequestPrototype: JSObject!
    var cursorPrototype: JSObject!
    var cursorWithValuePrototype: JSObject!
    var keyRangePrototype: JSObject!
    var versionChangeEventPrototype: JSObject!
    var stringListPrototype: JSObject!

    // Weakly tracked open connections in this realm for versionchange/blocked delivery.
    var openConnections: [IDBExactName: [WeakConnection]] = [:]
    var blockedOperations: [IDBExactName: [BlockedOperation]] = [:]
    // Active in-flight open/delete requests and unfinished transactions retained until settlement.
    private var activeObjects: [JSObject] = []

    struct WeakConnection {
        weak var connection: IDBDatabaseConnection?
    }

    struct BlockedOperation {
        let run: () -> Void
    }

    private let oldVersionSlot = JSHostSlot("idbOldVersion")
    private let newVersionSlot = JSHostSlot("idbNewVersion")

    private init(context: JSContext, events: EventInterfaces, timers: ScriptTimers) {
        self.context = context
        self.events = events
        self.timers = timers

        // Capture intrinsic helpers before any script can replace globals.
        let global = context.globalObject
        if case .object(let dateCtor) = global["Date"] {
            dateConstructor = dateCtor
            if case .object(let dateProto) = try? context.property("prototype", of: .object(dateCtor)),
                let getTime = try? context.property("getTime", of: .object(dateProto))
            {
                dateGetTime = try? context.callback(from: getTime)
            } else {
                dateGetTime = nil
            }
        } else {
            dateConstructor = nil
            dateGetTime = nil
        }
        if case .object(let arrayCtor) = global["Array"],
            let isArr = try? context.property("isArray", of: .object(arrayCtor))
        {
            arrayIsArray = try? context.callback(from: isArr)
        } else {
            arrayIsArray = nil
        }
        if case .object(let objCtor) = global["Object"],
            case .object(let objProto) = try? context.property("prototype", of: .object(objCtor)),
            let hasOwn = try? context.property("hasOwnProperty", of: .object(objProto))
        {
            objectHasOwn = try? context.callback(from: hasOwn)
        } else {
            objectHasOwn = nil
        }
        if case .object(let abCtor) = global["ArrayBuffer"] {
            if let isView = try? context.property("isView", of: .object(abCtor)) {
                arrayBufferIsView = try? context.callback(from: isView)
            } else {
                arrayBufferIsView = nil
            }
            if case .object(let abProto) = try? context.property("prototype", of: .object(abCtor)) {
                let desc = Self.ownGetter("byteLength", on: abProto, in: context)
                arrayBufferByteLength = desc
            } else {
                arrayBufferByteLength = nil
            }
        } else {
            arrayBufferIsView = nil
            arrayBufferByteLength = nil
        }
        if case .object(let u8Ctor) = global["Uint8Array"],
            let taProto = try? context.property("prototype", of: .object(u8Ctor)),
            case .object(let taBase) = try? Self.prototypeOf(taProto, in: context)
        {
            typedArrayBuffer = Self.ownGetter("buffer", on: taBase, in: context)
        } else {
            typedArrayBuffer = nil
        }
        if case .object(let dvCtor) = global["DataView"],
            case .object(let dvProto) = try? context.property("prototype", of: .object(dvCtor))
        {
            dataViewBuffer = Self.ownGetter("buffer", on: dvProto, in: context)
        } else {
            dataViewBuffer = nil
        }
    }

    private static func prototypeOf(_ value: JSValue, in context: JSContext) throws -> JSValue {
        guard case .object(let objCtor) = context.globalObject["Object"],
            let getProto = try? context.property("getPrototypeOf", of: .object(objCtor))
        else { return .null }
        return try context.invoke(
            context.callback(from: getProto),
            this: .object(objCtor),
            arguments: [value]
        )
    }

    private static func ownGetter(_ name: String, on prototype: JSObject, in context: JSContext)
        -> JSCallback?
    {
        guard case .object(let objCtor) = context.globalObject["Object"],
            let getDesc = try? context.property("getOwnPropertyDescriptor", of: .object(objCtor)),
            let descFn = try? context.callback(from: getDesc),
            case .object(let desc) = try? context.invoke(
                descFn,
                this: .object(objCtor),
                arguments: [.object(prototype), .string(name)]
            ),
            let getter = desc["get"]
        else { return nil }
        return try? context.callback(from: getter)
    }

    func retainActive(_ object: JSObject?) {
        guard let object else { return }
        if !activeObjects.contains(where: { $0 === object }) {
            activeObjects.append(object)
        }
    }

    func releaseActive(_ object: JSObject?) {
        guard let object else { return }
        activeObjects.removeAll { $0 === object }
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        activeObjects.claimStorage()
        for object in activeObjects {
            graph.visit(.object(object))
        }
    }

    var storageKey: LocalStorage.Key? {
        events?.ports.storageKey
    }

    func requireStorageKey() throws -> LocalStorage.Key {
        guard let key = storageKey else {
            throw JSHostException("InvalidStateError", "IndexedDB realm is closed")
        }
        guard key.origin != "null" else {
            throw JSHostException("SecurityError", "IndexedDB is unavailable in an opaque origin")
        }
        return key
    }

    func domException(for error: any Error) -> any Error {
        if let engineError = error as? IDBEngineError {
            return JSHostException(engineError.domExceptionName, engineError.message)
        }
        return error
    }

    func domExceptionValue(for error: any Error, in context: JSContext) throws -> JSValue {
        try context.rejectionValue(for: domException(for: error))
    }

    func close() {
        for list in openConnections.values {
            for entry in list {
                entry.connection?.teardown()
            }
        }
        openConnections.removeAll()
        blockedOperations.removeAll()
        activeObjects.removeAll()
    }

    // MARK: - Realm Installation

    @discardableResult
    static func install(
        in context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers
    ) -> ScriptIndexedDB {
        let manager = ScriptIndexedDB(context: context, events: events, timers: timers)
        manager.installInterfaces(in: context, events: events)
        timers.onCancelAll { [weak manager] in manager?.close() }
        return manager
    }

    private func installInterfaces(in context: JSContext, events: EventInterfaces) {
        installDOMStringList(in: context)
        installVersionChangeEvent(in: context, events: events)
        installKeyRange(in: context)
        installRequestInterfaces(in: context, events: events)
        installDatabaseInterface(in: context, events: events)
        installTransactionInterface(in: context, events: events)
        installObjectStoreInterface(in: context)
        installIndexInterface(in: context)
        installCursorInterfaces(in: context)
        installFactoryInterface(in: context)
    }

    // MARK: - DOMStringList

    private func installDOMStringList(in context: JSContext) {
        stringListPrototype = context.installHostInterface("DOMStringList") { interface in
            interface.getter("length") { receiver in
                let list = try Self.requireStringList(receiver)
                return .number(Double(list.names().count))
            }
            interface.method("item", length: 1) { [weak context] receiver, arguments in
                let list = try Self.requireStringList(receiver)
                guard let context else { throw JSError.host("Context closed") }
                guard let arg = arguments.first else {
                    throw JSError.type("DOMStringList.item requires an index")
                }
                let index = UInt32(bitPattern: try context.int32(arg))
                let items = list.names()
                let pos = Int(index)
                return items.indices.contains(pos) ? .string(items[pos]) : .null
            }
            interface.method("contains", length: 1) { [weak context] receiver, arguments in
                let list = try Self.requireStringList(receiver)
                guard let context else { throw JSError.host("Context closed") }
                guard let arg = arguments.first else {
                    throw JSError.type("DOMStringList.contains requires a string argument")
                }
                let needle = try context.string(arg)
                let exact = IDBExactName(needle)
                return .boolean(list.names().contains { IDBExactName($0) == exact })
            }
        }
        context.installArrayLikeIterator(on: stringListPrototype)
    }

    func makeStringList(_ names: @escaping () -> [String], in context: JSContext) -> JSObject {
        let state = StringListState(names)
        let object = context.makeHostObject(prototype: stringListPrototype)
        object.hostState = state
        object.defineLiveProperties(
            indexed: true,
            keys: { state.names().indices.map(String.init) },
            value: { key in
                guard let index = JSObject.arrayIndex(key) else { return nil }
                let items = state.names()
                guard items.indices.contains(index) else { return nil }
                return .string(items[index])
            }
        )
        return object
    }

    private static func requireStringList(_ receiver: JSValue) throws -> StringListState {
        guard case .object(let object) = receiver,
            let state = object.hostState as? StringListState
        else {
            throw JSError.type("Illegal invocation: expected a DOMStringList receiver")
        }
        return state
    }

    // MARK: - IDBVersionChangeEvent

    private func installVersionChangeEvent(in context: JSContext, events: EventInterfaces) {
        let interface = context.installHostInterface(
            "IDBVersionChangeEvent",
            length: 1,
            inheriting: events.eventPrototype
        ) { [weak self, weak events, weak context] object, arguments in
            guard let self, let events, let context else { throw JSError.host("Context closed") }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            var oldVersion: UInt64 = 0
            var newVersion: UInt64?
            if case .object = options {
                let rawOld = try context.property("oldVersion", of: options)
                if case .undefined = rawOld {
                    oldVersion = 0
                } else {
                    oldVersion = try Self.toUnsignedLongLong(rawOld, in: context)
                }
                let rawNew = try context.property("newVersion", of: options)
                switch rawNew {
                case .undefined, .null:
                    newVersion = nil
                default:
                    newVersion = try Self.toUnsignedLongLong(rawNew, in: context)
                }
            }
            oldVersionSlot[object] = .number(Double(oldVersion))
            newVersionSlot[object] = newVersion.map { .number(Double($0)) } ?? .null
        }
        interface.getter("oldVersion") { [oldVersionSlot] receiver in
            guard case .object(let object) = receiver,
                let value = oldVersionSlot[object]
            else {
                throw JSError.type("Illegal invocation: expected an IDBVersionChangeEvent receiver")
            }
            return value
        }
        interface.getter("newVersion") { [newVersionSlot] receiver in
            guard case .object(let object) = receiver,
                let value = newVersionSlot[object]
            else {
                throw JSError.type("Illegal invocation: expected an IDBVersionChangeEvent receiver")
            }
            return value
        }
        versionChangeEventPrototype = interface.prototype
    }

    func dispatchVersionChangeEvent(
        _ type: String,
        on target: JSObject,
        oldVersion: UInt64,
        newVersion: UInt64?
    ) {
        guard let events else { return }
        let event = DOMEvent(type: type, bubbles: false, cancelable: false)
        try? events.dispatch(event, on: target, prototype: versionChangeEventPrototype) { object in
            oldVersionSlot[object] = .number(Double(oldVersion))
            newVersionSlot[object] = newVersion.map { .number(Double($0)) } ?? .null
        }
    }

    // MARK: - IDBKeyRange

    private func installKeyRange(in context: JSContext) {
        keyRangePrototype = context.installHostInterface("IDBKeyRange") {
            [weak self, weak context] interface in
            interface.getter("lower") { [weak self, weak context] receiver in
                let range = try Self.requireKeyRange(receiver)
                guard let self, let context, let lower = range.lower else { return .undefined }
                return try self.jsValue(from: lower, in: context)
            }
            interface.getter("upper") { [weak self, weak context] receiver in
                let range = try Self.requireKeyRange(receiver)
                guard let self, let context, let upper = range.upper else { return .undefined }
                return try self.jsValue(from: upper, in: context)
            }
            interface.getter("lowerOpen") { receiver in
                let range = try Self.requireKeyRange(receiver)
                return .boolean(range.lower == nil ? true : range.lowerOpen)
            }
            interface.getter("upperOpen") { receiver in
                let range = try Self.requireKeyRange(receiver)
                return .boolean(range.upper == nil ? true : range.upperOpen)
            }
            interface.method("includes", length: 1) { [weak self, weak context] receiver, arguments in
                let range = try Self.requireKeyRange(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                guard let first = arguments.first else {
                    throw JSError.type("IDBKeyRange.includes requires a key argument")
                }
                let key = try self.idbKey(from: first, in: context)
                return .boolean(range.includes(key))
            }
        }

        if case .object(let constructor) = keyRangePrototype["constructor"] {
            constructor["only"] = .object(
                context.makeHostFunction("only", length: 1) { [weak self, weak context] arguments in
                    guard let self, let context else { throw JSError.host("Context closed") }
                    guard let first = arguments.first else {
                        throw JSError.type("IDBKeyRange.only requires 1 argument")
                    }
                    let key = try self.idbKey(from: first, in: context)
                    do {
                        return .object(self.makeKeyRange(try IDBKeyRangeValue.only(key), in: context))
                    } catch {
                        throw self.domException(for: error)
                    }
                }
            )
            constructor["lowerBound"] = .object(
                context.makeHostFunction("lowerBound", length: 1) { [weak self, weak context] arguments in
                    guard let self, let context else { throw JSError.host("Context closed") }
                    guard let first = arguments.first else {
                        throw JSError.type("IDBKeyRange.lowerBound requires at least 1 argument")
                    }
                    let key = try self.idbKey(from: first, in: context)
                    let open = arguments.dropFirst().first?.isTruthy ?? false
                    do {
                        return .object(
                            self.makeKeyRange(try IDBKeyRangeValue.lowerBound(key, open: open), in: context)
                        )
                    } catch {
                        throw self.domException(for: error)
                    }
                }
            )
            constructor["upperBound"] = .object(
                context.makeHostFunction("upperBound", length: 1) { [weak self, weak context] arguments in
                    guard let self, let context else { throw JSError.host("Context closed") }
                    guard let first = arguments.first else {
                        throw JSError.type("IDBKeyRange.upperBound requires at least 1 argument")
                    }
                    let key = try self.idbKey(from: first, in: context)
                    let open = arguments.dropFirst().first?.isTruthy ?? false
                    do {
                        return .object(
                            self.makeKeyRange(try IDBKeyRangeValue.upperBound(key, open: open), in: context)
                        )
                    } catch {
                        throw self.domException(for: error)
                    }
                }
            )
            constructor["bound"] = .object(
                context.makeHostFunction("bound", length: 2) { [weak self, weak context] arguments in
                    guard let self, let context else { throw JSError.host("Context closed") }
                    guard arguments.count >= 2 else {
                        throw JSError.type("IDBKeyRange.bound requires at least 2 arguments")
                    }
                    let lower = try self.idbKey(from: arguments[0], in: context)
                    let upper = try self.idbKey(from: arguments[1], in: context)
                    let lowerOpen = arguments.dropFirst(2).first?.isTruthy ?? false
                    let upperOpen = arguments.dropFirst(3).first?.isTruthy ?? false
                    do {
                        return .object(
                            self.makeKeyRange(
                                try IDBKeyRangeValue.bound(
                                    lower,
                                    upper,
                                    lowerOpen: lowerOpen,
                                    upperOpen: upperOpen
                                ),
                                in: context
                            )
                        )
                    } catch {
                        throw self.domException(for: error)
                    }
                }
            )
        }
    }

    func makeKeyRange(_ range: IDBKeyRangeValue, in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: keyRangePrototype)
        object.hostState = KeyRangeBox(range)
        return object
    }

    final class KeyRangeBox {
        let range: IDBKeyRangeValue
        init(_ range: IDBKeyRangeValue) { self.range = range }
    }

    static func requireKeyRange(_ receiver: JSValue) throws -> IDBKeyRangeValue {
        guard case .object(let object) = receiver,
            let box = object.hostState as? KeyRangeBox
        else {
            throw JSError.type("Illegal invocation: expected an IDBKeyRange receiver")
        }
        return box.range
    }

    // MARK: - IDBFactory

    private func installFactoryInterface(in context: JSContext) {
        final class FactoryBox {
            let manager: ScriptIndexedDB
            init(_ manager: ScriptIndexedDB) { self.manager = manager }
        }

        func requireFactory(_ receiver: JSValue) throws -> ScriptIndexedDB {
            guard case .object(let object) = receiver,
                let box = object.hostState as? FactoryBox
            else {
                throw JSError.type("Illegal invocation: expected an IDBFactory receiver")
            }
            return box.manager
        }

        factoryPrototype = context.installHostInterface("IDBFactory") { interface in
            interface.method("open", length: 1) { [weak context] receiver, arguments in
                let manager = try requireFactory(receiver)
                guard let context else { throw JSError.host("Context closed") }
                guard let first = arguments.first else {
                    throw JSError.type("IDBFactory.open requires at least 1 argument")
                }
                let name = try context.string(first)
                let requestedVersion: UInt64?
                if arguments.count >= 2, case .undefined = arguments[1] {
                    requestedVersion = nil
                } else if arguments.count >= 2 {
                    let parsed = try Self.toEnforceRangeUnsignedLongLong(arguments[1], in: context)
                    guard parsed >= 1 else {
                        throw JSError.type("IDBFactory.open version must be greater than 0")
                    }
                    requestedVersion = parsed
                } else {
                    requestedVersion = nil
                }
                return .object(try manager.openDatabase(name: name, version: requestedVersion, in: context))
            }

            interface.method("deleteDatabase", length: 1) { [weak context] receiver, arguments in
                let manager = try requireFactory(receiver)
                guard let context else { throw JSError.host("Context closed") }
                guard let first = arguments.first else {
                    throw JSError.type("IDBFactory.deleteDatabase requires a database name")
                }
                let name = try context.string(first)
                return .object(try manager.deleteDatabase(name: name, in: context))
            }

            interface.method("databases", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                try context.withExceptionCapture { take in
                    do {
                        let manager = try requireFactory(receiver)
                        let key = try manager.requireStorageKey()
                        let entries = try IDBStorageRegistry.shared.listDatabases(for: key)
                        let jsEntries: [JSValue] = try entries.map { entry in
                            let obj = try context.makeObject()
                            obj["name"] = .string(entry.name)
                            obj["version"] = .number(Double(entry.version))
                            return .object(obj)
                        }
                        try context.resolve(promise, with: context.makeArray(jsEntries))
                    } catch {
                        if let thrown = take() {
                            try context.reject(promise, because: try context.rejectionReason(thrown))
                        } else {
                            try context.reject(
                                promise,
                                because: (receiver.asObject.flatMap { $0.hostState as? FactoryBox }?.manager
                                    .domException(for: error)) ?? error
                            )
                        }
                    }
                }
                return promise.value
            }

            interface.method("cmp", length: 2) { [weak context] receiver, arguments in
                let manager = try requireFactory(receiver)
                guard let context else { throw JSError.host("Context closed") }
                guard arguments.count >= 2 else {
                    throw JSError.type("IDBFactory.cmp requires 2 arguments")
                }
                let first = try manager.idbKey(from: arguments[0], in: context)
                let second = try manager.idbKey(from: arguments[1], in: context)
                return .number(Double(IDBKey.compare(first, second)))
            }
        }

        let factory = context.makeHostObject(prototype: factoryPrototype)
        factory.hostState = FactoryBox(self)
        context.globalObject.defineThrowingAccessor("indexedDB") { .object(factory) }
    }

    // MARK: - Connection Tracking Helpers

    func trackConnection(_ connection: IDBDatabaseConnection) {
        let key = IDBExactName(connection.name)
        var list = openConnections[key] ?? []
        list.removeAll { $0.connection == nil || $0.connection?.isClosed == true }
        list.append(WeakConnection(connection: connection))
        openConnections[key] = list
    }

    func activeOtherConnections(named name: String, excluding: IDBDatabaseConnection? = nil)
        -> [IDBDatabaseConnection]
    {
        let key = IDBExactName(name)
        guard var list = openConnections[key] else { return [] }
        list.removeAll { $0.connection == nil || $0.connection?.isClosed == true }
        openConnections[key] = list.isEmpty ? nil : list
        return list.compactMap { entry in
            guard let conn = entry.connection, !conn.isClosed, !conn.closePending, conn !== excluding else {
                return nil
            }
            return conn
        }
    }

    func notifyConnectionClosed(name: String) {
        let key = IDBExactName(name)
        if var list = openConnections[key] {
            list.removeAll { $0.connection == nil || $0.connection?.isClosed == true }
            openConnections[key] = list.isEmpty ? nil : list
        }
        guard activeOtherConnections(named: name).isEmpty,
            let waiting = blockedOperations.removeValue(forKey: key)
        else {
            return
        }
        for op in waiting {
            op.run()
        }
    }

    func enqueueBlockedOperation(name: String, _ run: @escaping () -> Void) {
        let key = IDBExactName(name)
        blockedOperations[key, default: []].append(BlockedOperation(run: run))
    }

    // MARK: - Web IDL Numeric Conversions

    static let maxSafeInteger: Double = 9_007_199_254_740_991.0

    static func toEnforceRangeUnsignedLongLong(_ value: JSValue, in context: JSContext) throws -> UInt64 {
        let num = try context.number(value)
        guard num.isFinite else {
            throw JSError.type("Value is outside the 'unsigned long long' range")
        }
        let truncated = num.rounded(.towardZero)
        guard truncated >= 0, truncated <= maxSafeInteger else {
            throw JSError.type("Value is outside the 'unsigned long long' range")
        }
        return UInt64(truncated)
    }

    static func toUnsignedLongLong(_ value: JSValue, in context: JSContext) throws -> UInt64 {
        let num = try context.number(value)
        guard num.isFinite, num > 0 else { return 0 }
        let truncated = num.rounded(.towardZero)
        if truncated >= maxSafeInteger { return UInt64(maxSafeInteger) }
        return UInt64(truncated)
    }

    static func toEnforceRangeUnsignedLong(_ value: JSValue, in context: JSContext) throws -> UInt32 {
        let num = try context.number(value)
        guard num.isFinite else {
            throw JSError.type("Value is outside the 'unsigned long' range")
        }
        let truncated = num.rounded(.towardZero)
        guard truncated >= 0, truncated <= Double(UInt32.max) else {
            throw JSError.type("Value is outside the 'unsigned long' range")
        }
        return UInt32(truncated)
    }
}

extension JSValue {
    fileprivate var asObject: JSObject? {
        if case .object(let object) = self { return object }
        return nil
    }
    var isUndefined: Bool {
        if case .undefined = self { return true }
        return false
    }
}
