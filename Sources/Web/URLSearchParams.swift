import JavaScript

extension URLQuery {
    private static func require(_ value: JSValue) throws -> URLQuery {
        guard case .object(let object) = value, let query = object.hostState as? URLQuery else {
            throw JSError.type("Expected URLSearchParams")
        }
        return query
    }

    private func initialize(_ input: JSValue, in context: JSContext) throws {
        switch input {
        case .undefined: return
        case .object(let object):
            let sequence = try context.forEachIterable(input) { entry in
                var fields: [String] = []
                let iterable = try context.forEachIterable(entry) { value in
                    fields.append(try context.string(value))
                }
                guard iterable, fields.count == 2 else { throw JSError.type("Expected a name/value pair") }
                pairs.append((fields[0], fields[1]))
            }
            if !sequence {
                try context.forEachRecordEntry(object) { name, value in
                    let text = try context.string(value)
                    pairs.append((name, text))
                }
            }
        default:
            let text = try context.string(input)
            replace(with: text.hasPrefix("?") ? String(text.dropFirst()) : text)
        }
    }

    static func install(in context: JSContext) -> JSObject {
        let interface = context.installHostInterface("URLSearchParams", length: 0) {
            [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            let query = URLQuery()
            try query.initialize(args.first ?? .undefined, in: context)
            object.hostState = query
        }
        interface.getter("size") { .number(Double(try require($0).pairs.count)) }
        interface.method("toString", length: 0) { value, _ in .string(try require(value).serialized) }
        interface.method("sort", length: 0) { value, _ in
            try require(value).pairs.sort { $0.name.utf16.lexicographicallyPrecedes($1.name.utf16) }
            return .undefined
        }
        for method in ["append", "set", "get", "getAll", "has", "delete"] {
            let length = method == "append" || method == "set" ? 2 : 1
            interface.method(method, length: length) { [weak context] receiver, args in
                let query = try require(receiver)
                guard let context, args.count >= length else { throw JSError.type("Missing parameter") }
                let name = try context.string(args[0])
                func matches(_ pair: Pair) -> Bool { pair.name.utf8.elementsEqual(name.utf8) }
                switch method {
                case "append", "set":
                    let value = try context.string(args[1])
                    if method == "set", let first = query.pairs.firstIndex(where: matches) {
                        query.pairs.removeAll(where: matches)
                        query.pairs.insert((name, value), at: first)
                    } else {
                        query.pairs.append((name, value))
                    }
                case "get":
                    return query.pairs.first(where: matches).map { .string($0.value) } ?? .null
                case "getAll":
                    return try context.makeArray(query.pairs.filter(matches).map { .string($0.value) })
                default:
                    let filter = try args.dropFirst().first.flatMap { value -> String? in
                        if case .undefined = value { return nil }
                        return try context.string(value)
                    }
                    func selected(_ pair: Pair) -> Bool {
                        matches(pair) && (filter.map { pair.value.utf8.elementsEqual($0.utf8) } ?? true)
                    }
                    if method == "has" { return .boolean(query.pairs.contains(where: selected)) }
                    query.pairs.removeAll(where: selected)
                }
                return .undefined
            }
        }
        installIteration(interface, in: context)
        return interface.prototype
    }

    private final class Cursor {
        var query: URLQuery?
        var index = 0
        let method: String

        init(_ query: URLQuery, method: String) {
            self.query = query
            self.method = method
        }
    }

    private static func installIteration(_ interface: JSHostInterface, in context: JSContext) {
        let iterator = context.makeHostIteratorPrototype("URLSearchParams Iterator")
        iterator.method("next", length: 0) { [weak context] receiver, _ in
            guard let context, case .object(let object) = receiver, let cursor = object.hostState as? Cursor
            else {
                throw JSError.type("Expected a URLSearchParams iterator")
            }
            let result = try context.makeObject()
            if let query = cursor.query, cursor.index < query.pairs.count {
                let pair = query.pairs[cursor.index]
                cursor.index += 1
                result["done"] = .boolean(false)
                switch cursor.method {
                case "keys": result["value"] = .string(pair.name)
                case "values": result["value"] = .string(pair.value)
                default: result["value"] = try context.makeArray([.string(pair.name), .string(pair.value)])
                }
            } else {
                cursor.query = nil
                result["done"] = .boolean(true)
                result["value"] = .undefined
            }
            return .object(result)
        }
        let prototype = iterator.prototype
        for method in ["entries", "keys", "values"] {
            interface.method(method, length: 0) { [weak context] receiver, _ in
                guard let context else { throw JSError.host("Context closed") }
                let object = context.makeHostObject(prototype: prototype)
                object.hostState = Cursor(try require(receiver), method: method)
                return .object(object)
            }
        }
        context.installIterator(on: interface.prototype, method: "entries")
        interface.method("forEach", length: 1) { [weak context] receiver, args in
            guard let context else { throw JSError.host("Context closed") }
            let query = try require(receiver)
            let callback = try context.callback(from: args.first ?? .undefined)
            var index = 0
            while index < query.pairs.count {
                try context.hostIterationStep()
                let pair = query.pairs[index]
                index += 1
                _ = try context.invokeCallback(
                    callback,
                    this: args.dropFirst().first ?? .undefined,
                    arguments: [.string(pair.value), .string(pair.name), receiver]
                )
            }
            return .undefined
        }
    }
}
