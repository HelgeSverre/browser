/// A native wrapper participates in transfer without exposing its JavaScript
/// references to the receiving realm. Preparation must leave the source intact.
package protocol JSHostTransferable: AnyObject {
    func prepareTransfer() throws -> JSHostTransfer
    func commitTransfer()
}

/// A native wrapper that supports both cloning and transfer (such as ImageBitmap).
/// Its serialized state travels as a `.hostObject` snapshot so transferring detaches
/// the source after `accept` without occupying a `hostTransfers` endpoint slot.
package protocol JSHostCloneableTransferable: AnyObject {
    func prepareStructuredClone(transferring: Bool) throws -> any JSImmutableClone
    func commitTransfer()
}

package struct JSHostTransfer: Sendable, Equatable {
    package let payload: any AnyObject & Sendable

    package init(_ payload: any AnyObject & Sendable) {
        self.payload = payload
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.payload === rhs.payload
    }
}

/// Host state that is itself an immutable snapshot. It must contain no script
/// references. Each reconstruction gets a fresh wrapper around the snapshot.
package protocol JSImmutableClone: AnyObject, Sendable {
    var structuredCloneByteCount: Int { get }
    var structuredCloneSnapshot: Self { get }
}

extension JSImmutableClone {
    package var structuredCloneSnapshot: Self { self }
}

/// Internal references to views and snapshot-backed objects participate in
/// the same graph as the caller's other references to those objects.
package protocol JSHostCloneSource: JSReferenceHolder {
    var structuredCloneReferences: [JSValue] { get }
    var structuredCloneMetadata: any JSHostCloneMetadata { get }
}

extension JSHostCloneSource {
    package func visitReferences(_ graph: inout JSReferenceGraph) {
        for reference in structuredCloneReferences { graph.visit(reference) }
    }
}

package protocol JSHostCloneMetadata: JSImmutableClone {
    func restore(references: [JSValue], in context: JSContext) throws -> AnyObject
}

package struct JSHostClone: Sendable, Equatable {
    let state: any JSImmutableClone
    let references: [Int]

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state === rhs.state && lhs.references == rhs.references
    }
}

package struct JSStructuredClone: Sendable, Equatable {
    package let root: JSStructuredCloneValue
    package let nodes: [JSStructuredCloneNode]
    package private(set) var hostTransfers: [JSHostTransfer] = []
}

package enum JSStructuredCloneValue: Sendable, Equatable {
    case undefined
    case null
    case boolean(Bool)
    case number(Double)
    case bigInt(JSBigInt)
    case string(JSString)
    case reference(Int)
}

package enum JSStructuredCloneNode: Sendable, Equatable {
    package enum ViewKind: Sendable, Equatable {
        case typedArray(JSTypedElementKind)
        case dataView
    }

    case array(length: Int, properties: [JSStructuredCloneProperty])
    case object(properties: [JSStructuredCloneProperty])
    case map([JSStructuredCloneMapEntry])
    case set([JSStructuredCloneValue])
    case date(Double)
    /// The name is one of the native error constructors. The stack is what the source realm recorded.
    case error(name: String, message: JSString?, stack: JSString?)
    case regExp(source: JSString, flags: String)
    case arrayBuffer([UInt8])
    case resizableArrayBuffer([UInt8], maximumLength: Int)
    case hostObject(JSHostClone)
    case hostTransfer(Int)
    /// A nil length tracks the length of a resizable buffer.
    case view(ViewKind, buffer: Int, byteOffset: Int, byteLength: Int?)
}

extension JSStructuredCloneNode {
    static let errorNames: Set = [
        "Error", "EvalError", "RangeError", "ReferenceError", "SyntaxError", "TypeError", "URIError",
    ]
}

package struct JSStructuredCloneMapEntry: Sendable, Equatable {
    package let key: JSStructuredCloneValue
    package let value: JSStructuredCloneValue

    package init(key: JSStructuredCloneValue, value: JSStructuredCloneValue) {
        self.key = key
        self.value = value
    }
}

package struct JSStructuredCloneProperty: Sendable, Equatable {
    package let name: JSString
    package let value: JSStructuredCloneValue

    package init(name: JSString, value: JSStructuredCloneValue) {
        self.name = name
        self.value = value
    }
}

package struct JSStructuredCloneLimits: Sendable, Equatable {
    package static let `default` = Self()

    package var maximumDepth: Int
    package var maximumNodes: Int
    package var maximumProperties: Int
    package var maximumBytes: Int

    package init(
        maximumDepth: Int = .max,
        maximumNodes: Int = .max,
        maximumProperties: Int = .max,
        maximumBytes: Int = .max
    ) {
        self.maximumDepth = maximumDepth
        self.maximumNodes = maximumNodes
        self.maximumProperties = maximumProperties
        self.maximumBytes = maximumBytes
    }
}

package enum JSStructuredCloneError: Error, Sendable, Equatable {
    case invalidLimits
    case unsupportedValue
    case maximumDepthExceeded
    case maximumNodeCountExceeded
    case maximumPropertyCountExceeded
    case maximumByteCountExceeded
    case invalidGraph
}

package enum JSCloneTransfer {
    case sequence(JSValue)
    case options(JSValue)
    case sequenceOrOptions(JSValue)
}

extension JSContext {
    /// Resolve the receiving realm's original interface even if script has
    /// since removed its constructor from the global object.
    package func registerClonePrototype<State: JSImmutableClone>(
        for type: State.Type,
        _ prototype: @escaping (State) -> JSObject
    ) {
        hostClonePrototypes[ObjectIdentifier(type)] = { ($0 as? State).map(prototype) }
    }

    /// For host functions called by script, keep the original exception thrown by a getter
    /// or iterator, including its object identity, in the current activation.
    package func withStructuredClone<Result>(
        _ value: JSValue,
        transfer: JSCloneTransfer,
        excluding source: JSObject? = nil,
        limits: JSStructuredCloneLimits = .default,
        beforeSerialization: () throws -> Void = {},
        accept: (JSStructuredClone) throws -> Result
    ) throws -> Result {
        try requireLive()
        return try interpreter.withActivation {
            let list = try transferList(transfer, maximumCount: limits.maximumNodes)
            try beforeSerialization()
            if let source, list.contains(where: { $0 === source }) {
                throw JSStructuredCloneError.unsupportedValue
            }
            return try JSStructuredCloneSerializer(interpreter: interpreter, limits: limits)
                .serialize(value, transferring: list, accept: accept)
        }
    }

    private func transferList(_ transfer: JSCloneTransfer, maximumCount: Int) throws -> [JSObject] {
        let iterator: JSIteratorRecord
        switch transfer {
        case .sequence(let sequence):
            if case .undefined = sequence { return [] }
            _ = try interpreter.requireObject(sequence, "transfer")
            iterator = try interpreter.getIterator(sequence)
        case .options(let options):
            if JSInterpreter.isNullish(options) { return [] }
            let object = try interpreter.requireObject(options, "transfer options")
            return try transferList(
                .sequence(interpreter.get(object, "transfer")),
                maximumCount: maximumCount
            )
        case .sequenceOrOptions(let value):
            if JSInterpreter.isNullish(value) { return [] }
            _ = try interpreter.requireObject(value, "transfer options")
            let method = try interpreter.getValue(value, .symbol(interpreter.symbols.iterator))
            if JSInterpreter.isNullish(method) {
                return try transferList(.options(value), maximumCount: maximumCount)
            }
            iterator = try interpreter.getIterator(value, method: method)
        }
        var objects: [JSObject] = []
        while let value = try interpreter.iteratorStep(iterator) {
            guard objects.count < maximumCount else { throw JSStructuredCloneError.maximumNodeCountExceeded }
            objects.append(try interpreter.requireObject(value, "transfer entry"))
        }
        return objects
    }
}

final class JSStructuredCloneSerializer {
    private let interpreter: JSInterpreter
    private let limits: JSStructuredCloneLimits
    private var identities: [ObjectIdentifier: Int] = [:]
    private var transfers: Set<ObjectIdentifier> = []
    // Keep each source alive until serialization ends. A later getter can drop
    // all other references and return a new object at the same address.
    private final class Record {
        enum CollectionKind {
            case map
            case set
        }
        let source: JSObject
        let length: Int?
        var remaining: ArraySlice<JSString>
        var properties: [JSStructuredCloneProperty] = []
        var collectionKind: CollectionKind?
        var remainingEntries: ArraySlice<(key: JSValue, value: JSValue)> = []
        var mapEntries: [JSStructuredCloneMapEntry] = []
        var setValues: [JSStructuredCloneValue] = []
        var intrinsic: JSStructuredCloneNode?

        init(source: JSObject, keys: [JSString] = [], intrinsic: JSStructuredCloneNode? = nil) {
            self.source = source
            length = source.kind == .array ? source.arrayLength : nil
            remaining = keys[...]
            self.intrinsic = intrinsic
        }

        init(source: JSObject, collectionKind: CollectionKind, entries: [(key: JSValue, value: JSValue)]) {
            self.source = source
            length = nil
            remaining = []
            self.collectionKind = collectionKind
            self.remainingEntries = entries[...]
            self.intrinsic = nil
        }

        var node: JSStructuredCloneNode {
            if let intrinsic { return intrinsic }
            if let collectionKind {
                switch collectionKind {
                case .map: return .map(mapEntries)
                case .set: return .set(setValues)
                }
            }
            if let length { return .array(length: length, properties: properties) }
            return .object(properties: properties)
        }
    }

    private var records: [Record] = []
    private var pending: [Record] = []
    private var propertyCount = 0
    private var byteCount = 0

    init(interpreter: JSInterpreter, limits: JSStructuredCloneLimits) {
        self.interpreter = interpreter
        self.limits = limits
    }

    func serialize(_ value: JSValue) throws -> JSStructuredClone {
        try serialize(value, transferring: []) { $0 }
    }

    /// The destination may reject a full queue. Only commit the detachments after it accepts
    /// the clone. No script may run between the final attachment checks and the commit.
    func serialize<Result>(
        _ value: JSValue,
        transferring objects: [JSObject],
        accept: (JSStructuredClone) throws -> Result
    ) throws -> Result {
        guard limits.maximumDepth >= 0,
            limits.maximumNodes >= 0,
            limits.maximumProperties >= 0,
            limits.maximumBytes >= 0
        else {
            throw JSStructuredCloneError.invalidLimits
        }

        var buffers: [(JSObject, JSArrayBuffer)] = []
        var hosts: [any JSHostTransferable] = []
        var cloneableTransfers: [(JSObject, any JSHostCloneableTransferable)] = []
        for object in objects {
            guard object.realm === interpreter.realm, transfers.insert(ObjectIdentifier(object)).inserted
            else { throw JSStructuredCloneError.unsupportedValue }
            if let buffer = object.arrayBuffer, buffer.isTransferable {
                buffers.append((object, buffer))
            } else if let host = object.hostState as? any JSHostTransferable {
                // Reserve the identity before visiting the graph. A host can also
                // occur only in the transfer list, with no reference from the root.
                _ = try register(Record(source: object, intrinsic: .hostTransfer(hosts.count)))
                hosts.append(host)
            } else if let host = object.hostState as? any JSHostCloneableTransferable {
                cloneableTransfers.append((object, host))
            } else {
                throw JSStructuredCloneError.unsupportedValue
            }
        }
        let root = try encode(value)
        // Visit getters depth first without consuming the worker's native stack.
        // Snapshot enumerability once, then recheck only ownership before reading.
        while let record = pending.last {
            if let collectionKind = record.collectionKind {
                guard let entry = record.remainingEntries.popFirst() else {
                    pending.removeLast()
                    continue
                }
                switch collectionKind {
                case .map:
                    let key = try encode(entry.key)
                    let value = try encode(entry.value)
                    record.mapEntries.append(.init(key: key, value: value))
                case .set:
                    let value = try encode(entry.key)
                    record.setValues.append(value)
                }
                continue
            }
            guard let name = record.remaining.popFirst() else {
                pending.removeLast()
                continue
            }
            guard try interpreter.getOwnProperty(record.source, .string(name)) != nil else { continue }
            try charge(bytes: name.byteCount)
            let value = try encode(interpreter.get(record.source, .string(name)))
            record.properties.append(.init(name: name, value: value))
        }
        // Getters may have changed bytes or performed nested transfers. Snapshot the final
        // bytes only now, and check even the transfer entries not reachable from the message.
        for (object, buffer) in buffers {
            guard !buffer.isDetached else { throw JSStructuredCloneError.unsupportedValue }
            if let index = identities[ObjectIdentifier(object)] {
                records[index].intrinsic = try Self.node(for: buffer)
            }
        }
        for (object, host) in cloneableTransfers {
            let snapshot = try host.prepareStructuredClone(transferring: true)
            if let index = identities[ObjectIdentifier(object)] {
                try charge(bytes: snapshot.structuredCloneByteCount)
                records[index].intrinsic = .hostObject(JSHostClone(state: snapshot, references: []))
            }
        }
        let prepared = try hosts.map { try $0.prepareTransfer() }
        let result = try accept(
            JSStructuredClone(root: root, nodes: records.map(\.node), hostTransfers: prepared)
        )
        for (_, buffer) in buffers { buffer.detach() }
        for host in hosts { host.commitTransfer() }
        for (_, host) in cloneableTransfers { host.commitTransfer() }
        return result
    }

    private func encode(_ value: JSValue) throws -> JSStructuredCloneValue {
        switch value {
        case .undefined:
            try charge(bytes: 1)
            return .undefined
        case .null:
            try charge(bytes: 1)
            return .null
        case .boolean(let boolean):
            try charge(bytes: 1)
            return .boolean(boolean)
        case .number(let number):
            try charge(bytes: 8)
            return .number(number)
        case .bigInt(let value):
            try charge(bytes: 1 + value.wordCount * MemoryLayout<UInt64>.size)
            return .bigInt(value)
        case .string(let string):
            try charge(bytes: string.byteCount)
            return .string(string)
        case .symbol:
            throw JSStructuredCloneError.unsupportedValue
        case .object(let object):
            return .reference(try reference(to: object))
        }
    }

    private func reference(to object: JSObject) throws -> Int {
        guard object.realm === interpreter.realm else {
            throw JSError.type("structured-clone value belongs to a different context")
        }
        if let reference = identities[ObjectIdentifier(object)] { return reference }
        guard pending.count <= limits.maximumDepth else { throw JSStructuredCloneError.maximumDepthExceeded }
        guard records.count < limits.maximumNodes else {
            throw JSStructuredCloneError.maximumNodeCountExceeded
        }
        guard object.proxy == nil, object.callable == nil, !(object.hostState is any JSHostTransferable)
        else {
            throw JSStructuredCloneError.unsupportedValue
        }

        switch object.kind {
        case .date:
            guard let time = object.dateValue else { throw JSStructuredCloneError.unsupportedValue }
            try charge(bytes: 8)
            return try register(Record(source: object, intrinsic: .date(time)))
        case .error:
            return try register(Record(source: object, intrinsic: try errorNode(object)))
        case .regExp:
            guard let state = object.regExp else { throw JSStructuredCloneError.unsupportedValue }
            let flags = state.program.flags.text
            try charge(bytes: state.source.byteCount)
            try charge(bytes: flags.utf8.count)
            return try register(
                Record(source: object, intrinsic: .regExp(source: state.source, flags: flags))
            )
        case .arrayBuffer:
            guard let buffer = object.arrayBuffer else { throw JSStructuredCloneError.unsupportedValue }
            try charge(bytes: buffer.byteLength)
            if transfers.contains(ObjectIdentifier(object)) {
                return try register(Record(source: object, intrinsic: .arrayBuffer([])))
            }
            guard !buffer.isDetached else { throw JSStructuredCloneError.unsupportedValue }
            return try register(Record(source: object, intrinsic: try Self.node(for: buffer)))
        case .typedArray, .dataView:
            let kind: JSStructuredCloneNode.ViewKind
            let bufferObject: JSObject
            let byteOffset: Int
            let byteLength: Int?
            if let view = object.typedArray, view.isDetached || !view.isOutOfBounds {
                kind = .typedArray(view.elementKind)
                bufferObject = view.bufferObject
                byteOffset = view.byteOffset
                byteLength = view.tracksLength ? nil : view.byteLength
            } else if let view = object.dataView, view.buffer.isDetached || !view.isOutOfBounds {
                kind = .dataView
                bufferObject = view.bufferObject
                byteOffset = view.byteOffset
                byteLength = view.tracksLength ? nil : view.byteLength
            } else {
                throw JSStructuredCloneError.unsupportedValue
            }
            let intrinsic = JSStructuredCloneNode.view(
                kind,
                buffer: try reference(to: bufferObject),
                byteOffset: byteOffset,
                byteLength: byteLength
            )
            return try register(Record(source: object, intrinsic: intrinsic))
        case .array:
            break
        case .ordinary:
            let host: JSHostClone
            if let transferable = object.hostState as? any JSHostCloneableTransferable {
                if transfers.contains(ObjectIdentifier(object)) {
                    return try register(Record(source: object, intrinsic: .object(properties: [])))
                }
                let snapshot = try transferable.prepareStructuredClone(transferring: false)
                host = JSHostClone(state: snapshot, references: [])
            } else if let source = object.hostState as? any JSHostCloneSource {
                let references = try source.structuredCloneReferences.map { value in
                    guard case .object(let child) = value,
                        child.typedArray != nil || child.hostState is any JSImmutableClone
                    else { throw JSStructuredCloneError.unsupportedValue }
                    return try reference(to: child)
                }
                host = JSHostClone(state: source.structuredCloneMetadata, references: references)
            } else if let state = object.hostState as? any JSImmutableClone {
                host = JSHostClone(state: state, references: [])
            } else if let collection = object.collection {
                let entries = collection.liveEntries
                guard entries.count <= limits.maximumProperties - propertyCount else {
                    throw JSStructuredCloneError.maximumPropertyCountExceeded
                }
                propertyCount += entries.count
                let record = Record(
                    source: object,
                    collectionKind: collection.isSet ? .set : .map,
                    entries: entries
                )
                pending.append(record)
                return try register(record)
            } else {
                let prototype = interpreter.prototype(of: object)
                guard prototype == nil || prototype === interpreter.objectPrototype else {
                    throw JSStructuredCloneError.unsupportedValue
                }
                break
            }
            try charge(bytes: host.state.structuredCloneByteCount)
            return try register(Record(source: object, intrinsic: .hostObject(host)))
        default:
            throw JSStructuredCloneError.unsupportedValue
        }

        let keys = try interpreter.enumerableKeys(of: object)
        guard keys.count <= limits.maximumProperties - propertyCount else {
            throw JSStructuredCloneError.maximumPropertyCountExceeded
        }
        propertyCount += keys.count
        let record = Record(source: object, keys: keys)
        pending.append(record)
        return try register(record)
    }

    /// HTML StructuredSerializeInternal keeps a native error's name, own message and stack.
    private func errorNode(_ object: JSObject) throws -> JSStructuredCloneNode {
        var name = "Error"
        let nameValue = try interpreter.get(object, "name")
        if case .undefined = nameValue {
        } else {
            let text = try interpreter.toString(nameValue)
            if JSStructuredCloneNode.errorNames.contains(text) { name = text }
        }
        var message: JSString?
        if case .data(let value)? = object.ownProperty("message")?.slot {
            message = try interpreter.toJSString(value)
        }
        var stack: JSString?
        if case .data(.string(let text))? = object.ownProperty("stack")?.slot { stack = text }
        try charge(bytes: name.utf8.count + (message?.byteCount ?? 0) + (stack?.byteCount ?? 0))
        return .error(name: name, message: message, stack: stack)
    }

    private static func node(for buffer: JSArrayBuffer) throws -> JSStructuredCloneNode {
        let bytes = try buffer.copiedBytes()
        guard let maximumLength = buffer.maximumLength else { return .arrayBuffer(bytes) }
        return .resizableArrayBuffer(bytes, maximumLength: maximumLength)
    }

    private func register(_ record: Record) throws -> Int {
        // A view may have just registered its backing buffer.
        guard records.count < limits.maximumNodes else {
            throw JSStructuredCloneError.maximumNodeCountExceeded
        }
        try charge(bytes: 1)
        let reference = records.count
        identities[ObjectIdentifier(record.source)] = reference
        records.append(record)
        return reference
    }

    private func charge(bytes: Int) throws {
        guard bytes >= 0, bytes <= limits.maximumBytes - byteCount else {
            throw JSStructuredCloneError.maximumByteCountExceeded
        }
        byteCount += bytes
    }
}

struct JSStructuredCloneReconstructor {
    let context: JSContext
    private var interpreter: JSInterpreter { context.interpreter }

    func reconstruct(_ clone: JSStructuredClone, transfers: [JSObject] = []) throws -> JSValue {
        guard transfers.count == clone.hostTransfers.count,
            transfers.allSatisfy({ $0.realm === interpreter.realm })
        else { throw JSStructuredCloneError.invalidGraph }
        try validate(clone)
        var objects: [JSObject] = []
        objects.reserveCapacity(clone.nodes.count)
        for node in clone.nodes {
            switch node {
            case .hostTransfer(let index):
                objects.append(transfers[index])
            case .hostObject(let host):
                let state = host.state.structuredCloneSnapshot
                guard let prototype = context.hostClonePrototypes[ObjectIdentifier(type(of: state))]?(state),
                    prototype.realm === interpreter.realm
                else { throw JSStructuredCloneError.unsupportedValue }
                let object = context.makeHostObject(prototype: prototype)
                if let metadata = state as? any JSHostCloneMetadata {
                    let references = host.references.map { JSValue.object(objects[$0]) }
                    object.hostState = try metadata.restore(references: references, in: context)
                } else {
                    object.hostState = state
                }
                objects.append(object)
            case .array(let length, _):
                let array = interpreter.makeArray()
                guard array.setArrayLength(length) else { throw JSStructuredCloneError.invalidGraph }
                objects.append(array)
            case .object:
                objects.append(interpreter.makeObject())
            case .map:
                let object = interpreter.makeObject(prototype: interpreter.mapPrototype)
                object.collection = JSCollection(isSet: false)
                objects.append(object)
            case .set:
                let object = interpreter.makeObject(prototype: interpreter.setPrototype)
                object.collection = JSCollection(isSet: true)
                objects.append(object)
            case .date(let time):
                objects.append(interpreter.makeDate(time: time))
            case .error(let name, let message, let stack):
                let error = interpreter.makeObject(
                    prototype: interpreter.nativeErrorPrototypes[name] ?? interpreter.errorPrototype,
                    kind: .error
                )
                error.nativeError = JSObject.NativeError(rawValue: name)
                if let message { error.defineOwn("message", .hidden(.string(message))) }
                if let stack { error.defineOwn("stack", .hidden(.string(stack))) }
                objects.append(error)
            case .regExp(let source, let flags):
                do {
                    let program = try JSInterpreter.compileRegExp(source, flags, limits: interpreter.limits)
                    objects.append(interpreter.makeRegExp(JSRegExpState(source: source, program: program)))
                } catch is JSSyntaxFailure {
                    throw JSStructuredCloneError.invalidGraph
                }
            case .arrayBuffer(let bytes):
                objects.append(try interpreter.makeArrayBuffer(copying: bytes))
            case .resizableArrayBuffer(let bytes, let maximumLength):
                objects.append(try interpreter.makeArrayBuffer(copying: bytes, maximumLength: maximumLength))
            case .view(let kind, let buffer, let offset, let length):
                let object: JSObject
                switch kind {
                case .typedArray(let element):
                    object = try interpreter.makeTypedArray(
                        element,
                        bufferObject: objects[buffer],
                        byteOffset: offset,
                        length: length.map { $0 / element.byteWidth }
                    )
                case .dataView:
                    object = try interpreter.makeDataView(
                        bufferObject: objects[buffer],
                        byteOffset: offset,
                        byteLength: length
                    )
                }
                objects.append(object)
            }
        }

        for (index, node) in clone.nodes.enumerated() {
            switch node {
            case .array(_, let values), .object(let values):
                for property in values {
                    objects[index].defineOwn(
                        .string(property.name),
                        JSProperty(slot: .data(try value(property.value, objects: objects))),
                        origin: .data
                    )
                }
            case .map(let entries):
                guard let collection = objects[index].collection, !collection.isSet else {
                    throw JSStructuredCloneError.invalidGraph
                }
                for entry in entries {
                    let key = try value(entry.key, objects: objects)
                    let val = try value(entry.value, objects: objects)
                    collection.set(key, val)
                }
            case .set(let values):
                guard let collection = objects[index].collection, collection.isSet else {
                    throw JSStructuredCloneError.invalidGraph
                }
                for item in values {
                    collection.add(try value(item, objects: objects))
                }
            case .date, .error, .regExp, .arrayBuffer, .resizableArrayBuffer, .hostObject, .hostTransfer,
                .view:
                continue
            }
        }
        return try value(clone.root, objects: objects)
    }

    private func validate(_ clone: JSStructuredClone) throws {
        func validate(_ value: JSStructuredCloneValue) throws {
            if case .reference(let index) = value, !(0..<clone.nodes.count).contains(index) {
                throw JSStructuredCloneError.invalidGraph
            }
        }

        try validate(clone.root)
        for (index, node) in clone.nodes.enumerated() {
            let length: Int?
            let properties: [JSStructuredCloneProperty]
            switch node {
            case .hostTransfer(let slot):
                guard slot == index, clone.hostTransfers.indices.contains(slot) else {
                    throw JSStructuredCloneError.invalidGraph
                }
                continue
            case .hostObject(let host):
                guard host.references.isEmpty || host.state is any JSHostCloneMetadata,
                    host.references.allSatisfy({ (0..<index).contains($0) })
                else { throw JSStructuredCloneError.invalidGraph }
                continue
            case .date(let time):
                guard time.isNaN || time == JSTime.timeClip(time) else {
                    throw JSStructuredCloneError.invalidGraph
                }
                continue
            case .error(let name, _, _):
                guard JSStructuredCloneNode.errorNames.contains(name) else {
                    throw JSStructuredCloneError.invalidGraph
                }
                continue
            case .regExp:
                // Validate the pattern and flags together when compiling in the destination realm.
                continue
            case .arrayBuffer(let bytes):
                guard bytes.count <= JSArrayBuffer.maximumByteLength else {
                    throw JSStructuredCloneError.invalidGraph
                }
                continue
            case .resizableArrayBuffer(let bytes, let maximumLength):
                guard bytes.count <= maximumLength, maximumLength <= JSArrayBuffer.maximumByteLength else {
                    throw JSStructuredCloneError.invalidGraph
                }
                continue
            case .view(let kind, let buffer, let offset, let count):
                if case .typedArray(let element) = kind {
                    guard offset.isMultiple(of: element.byteWidth),
                        (count ?? 0).isMultiple(of: element.byteWidth)
                    else { throw JSStructuredCloneError.invalidGraph }
                }
                guard buffer >= 0, buffer < index else { throw JSStructuredCloneError.invalidGraph }
                let available: Int
                switch clone.nodes[buffer] {
                case .arrayBuffer(let bytes) where count != nil: available = bytes.count
                case .resizableArrayBuffer(let bytes, _): available = bytes.count
                default: throw JSStructuredCloneError.invalidGraph
                }
                guard offset >= 0, offset <= available, (count ?? 0) >= 0, (count ?? 0) <= available - offset
                else { throw JSStructuredCloneError.invalidGraph }
                continue
            case .array(let arrayLength, let values):
                guard UInt32(exactly: arrayLength) != nil else { throw JSStructuredCloneError.invalidGraph }
                length = arrayLength
                properties = values
            case .object(let values):
                length = nil
                properties = values
            case .map(let entries):
                for entry in entries {
                    try validate(entry.key)
                    try validate(entry.value)
                }
                continue
            case .set(let values):
                for item in values {
                    try validate(item)
                }
                continue
            }
            var names: Set<JSString> = []
            for property in properties {
                guard names.insert(property.name).inserted else {
                    throw JSStructuredCloneError.invalidGraph
                }
                if let length,
                    property.name == "length" || (JSObject.arrayIndex(property.name) ?? -1) >= length
                {
                    throw JSStructuredCloneError.invalidGraph
                }
                try validate(property.value)
            }
        }
    }

    private func value(_ value: JSStructuredCloneValue, objects: [JSObject]) throws -> JSValue {
        switch value {
        case .undefined: return .undefined
        case .null: return .null
        case .boolean(let boolean): return .boolean(boolean)
        case .number(let number): return .number(number)
        case .bigInt(let integer): return .bigInt(integer)
        case .string(let string): return .string(string)
        case .reference(let index):
            guard objects.indices.contains(index) else { throw JSStructuredCloneError.invalidGraph }
            return .object(objects[index])
        }
    }
}
