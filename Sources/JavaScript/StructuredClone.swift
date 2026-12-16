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
    private var nodes: [JSStructuredCloneNode?] = []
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

        let root = try serialize(value, depth: 0)
        let completedNodes = nodes.compactMap { $0 }
        guard completedNodes.count == nodes.count else {
            throw JSStructuredCloneError.invalidGraph
        }
        return JSStructuredClone(root: root, nodes: completedNodes)
    }

    private func serialize(_ value: JSValue, depth: Int) throws -> JSStructuredCloneValue {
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
            return try serialize(object, depth: depth)
        }
    }

    private func serialize(_ object: JSObject, depth: Int) throws -> JSStructuredCloneValue {
        guard object.realm === interpreter.realm else {
            throw JSError.type("structured-clone value belongs to a different context")
        }
        if let reference = identities[ObjectIdentifier(object)] { return .reference(reference) }
        guard depth <= limits.maximumDepth else { throw JSStructuredCloneError.maximumDepthExceeded }
        guard nodes.count < limits.maximumNodes else { throw JSStructuredCloneError.maximumNodeCountExceeded }
        guard object.proxy == nil, object.callable == nil else {
            throw JSStructuredCloneError.unsupportedValue
        }

        let isArray: Bool
        switch object.kind {
        case .array:
            guard interpreter.prototype(of: object) === interpreter.arrayPrototype else {
                throw JSStructuredCloneError.unsupportedValue
            }
            isArray = true
        case .ordinary:
            let prototype = interpreter.prototype(of: object)
            guard prototype == nil || prototype === interpreter.objectPrototype else {
                throw JSStructuredCloneError.unsupportedValue
            }
            isArray = false
        default:
            throw JSStructuredCloneError.unsupportedValue
        }

        let reference = nodes.count
        identities[ObjectIdentifier(object)] = reference
        nodes.append(nil)
        try charge(bytes: 1)
        let properties = try serializeProperties(of: object, depth: depth + 1)
        nodes[reference] =
            isArray
            ? .array(length: object.arrayLength, properties: properties)
            : .object(properties: properties)
        return .reference(reference)
    }

    private func serializeProperties(of object: JSObject, depth: Int) throws -> [JSStructuredCloneProperty] {
        var properties: [JSStructuredCloneProperty] = []
        for name in try interpreter.ownStringKeys(object) {
            guard try interpreter.getOwnProperty(object, .string(name))?.enumerable == true else { continue }
            guard propertyCount < limits.maximumProperties else {
                throw JSStructuredCloneError.maximumPropertyCountExceeded
            }
            propertyCount += 1
            try charge(bytes: name.utf8.count)
            let value = try serialize(interpreter.get(object, name), depth: depth)
            properties.append(JSStructuredCloneProperty(name: name, value: value))
        }
        return properties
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
                guard arrayLength >= 0 else { throw JSStructuredCloneError.invalidGraph }
                length = arrayLength
                properties = values
            case .object(let values):
                length = nil
                properties = values
            }
            var names: Set<String> = []
            for property in properties {
                guard names.insert(property.name).inserted else { throw JSStructuredCloneError.invalidGraph }
                if let length, let index = JSObject.arrayIndex(property.name), index >= length {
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
