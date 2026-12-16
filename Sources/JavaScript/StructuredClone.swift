package struct JSStructuredClone: Sendable, Equatable {
    package let root: JSStructuredCloneValue
    package let nodes: [JSStructuredCloneNode]

    package init(root: JSStructuredCloneValue, nodes: [JSStructuredCloneNode]) {
        self.root = root
        self.nodes = nodes
    }
}

package enum JSStructuredCloneValue: Sendable, Equatable {
    case undefined
    case null
    case boolean(Bool)
    case number(Double)
    case string(String)
    case reference(Int)
}

package enum JSStructuredCloneNode: Sendable, Equatable {
    case array(length: Int, properties: [JSStructuredCloneProperty])
    case object(properties: [JSStructuredCloneProperty])
}

package struct JSStructuredCloneProperty: Sendable, Equatable {
    package let name: String
    package let value: JSStructuredCloneValue

    package init(name: String, value: JSStructuredCloneValue) {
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
        maximumDepth: Int = 256,
        maximumNodes: Int = 16_384,
        maximumProperties: Int = 65_536,
        maximumBytes: Int = 8 * 1024 * 1024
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

final class JSStructuredCloneSerializer {
    private let interpreter: JSInterpreter
    private let limits: JSStructuredCloneLimits
    private var identities: [ObjectIdentifier: Int] = [:]
    // Keep each source alive until serialization ends. A later getter can drop
    // all other references and return a new object at the same address.
    private final class Record {
        let source: JSObject
        let length: Int?
        var remaining: ArraySlice<String>
        var properties: [JSStructuredCloneProperty] = []

        init(source: JSObject, keys: [String]) {
            self.source = source
            length = source.kind == .array ? source.arrayLength : nil
            remaining = keys[...]
        }

        var node: JSStructuredCloneNode {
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
        guard limits.maximumDepth >= 0,
            limits.maximumNodes >= 0,
            limits.maximumProperties >= 0,
            limits.maximumBytes >= 0
        else {
            throw JSStructuredCloneError.invalidLimits
        }

        let root = try encode(value)
        // Visit getters depth first without consuming the worker's native stack.
        // Snapshot enumerability once, then recheck only ownership before reading.
        while let record = pending.last {
            guard let name = record.remaining.popFirst() else {
                pending.removeLast()
                continue
            }
            guard try interpreter.getOwnProperty(record.source, .string(name)) != nil else { continue }
            try charge(bytes: name.utf8.count)
            let value = try encode(interpreter.get(record.source, name))
            record.properties.append(.init(name: name, value: value))
        }
        return JSStructuredClone(root: root, nodes: records.map(\.node))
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
        case .string(let string):
            try charge(bytes: string.utf8.count)
            return .string(string)
        case .symbol:
            throw JSStructuredCloneError.unsupportedValue
        case .object(let object):
            return try reference(to: object)
        }
    }

    private func reference(to object: JSObject) throws -> JSStructuredCloneValue {
        guard object.realm === interpreter.realm else {
            throw JSError.type("structured-clone value belongs to a different context")
        }
        if let reference = identities[ObjectIdentifier(object)] { return .reference(reference) }
        guard pending.count <= limits.maximumDepth else { throw JSStructuredCloneError.maximumDepthExceeded }
        guard records.count < limits.maximumNodes else {
            throw JSStructuredCloneError.maximumNodeCountExceeded
        }
        guard object.proxy == nil, object.callable == nil else {
            throw JSStructuredCloneError.unsupportedValue
        }

        switch object.kind {
        case .array:
            break
        case .ordinary:
            let prototype = interpreter.prototype(of: object)
            guard prototype == nil || prototype === interpreter.objectPrototype else {
                throw JSStructuredCloneError.unsupportedValue
            }
        default:
            throw JSStructuredCloneError.unsupportedValue
        }

        try charge(bytes: 1)
        let keys = try interpreter.enumerableKeys(of: object)
        guard keys.count <= limits.maximumProperties - propertyCount else {
            throw JSStructuredCloneError.maximumPropertyCountExceeded
        }
        propertyCount += keys.count
        let reference = records.count
        identities[ObjectIdentifier(object)] = reference
        let record = Record(source: object, keys: keys)
        records.append(record)
        pending.append(record)
        return .reference(reference)
    }

    private func charge(bytes: Int) throws {
        guard bytes >= 0, bytes <= limits.maximumBytes - byteCount else {
            throw JSStructuredCloneError.maximumByteCountExceeded
        }
        byteCount += bytes
    }
}

struct JSStructuredCloneReconstructor {
    let interpreter: JSInterpreter

    func reconstruct(_ clone: JSStructuredClone) throws -> JSValue {
        try validate(clone)
        var objects: [JSObject] = []
        objects.reserveCapacity(clone.nodes.count)
        for node in clone.nodes {
            switch node {
            case .array(let length, _):
                let array = interpreter.makeArray()
                guard array.setArrayLength(length) else { throw JSStructuredCloneError.invalidGraph }
                objects.append(array)
            case .object:
                objects.append(interpreter.makeObject())
            }
        }

        for (index, node) in clone.nodes.enumerated() {
            let properties: [JSStructuredCloneProperty]
            switch node {
            case .array(_, let values), .object(let values): properties = values
            }
            for property in properties {
                objects[index].defineOwn(
                    property.name,
                    JSProperty(slot: .data(try value(property.value, objects: objects)))
                )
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
        for node in clone.nodes {
            let length: Int?
            let properties: [JSStructuredCloneProperty]
            switch node {
            case .array(let arrayLength, let values):
                guard UInt32(exactly: arrayLength) != nil else { throw JSStructuredCloneError.invalidGraph }
                length = arrayLength
                properties = values
            case .object(let values):
                length = nil
                properties = values
            }
            var names: Set<String> = []
            for property in properties {
                guard names.insert(property.name).inserted else { throw JSStructuredCloneError.invalidGraph }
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
        case .string(let string): return .string(string)
        case .reference(let index):
            guard objects.indices.contains(index) else { throw JSStructuredCloneError.invalidGraph }
            return .object(objects[index])
        }
    }
}
