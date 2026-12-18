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
            pairs = try context.stringPairs(object).get()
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
        context.installPairIteration("URLSearchParams", on: interface, require: require) { query, index in
            guard query.pairs.indices.contains(index) else { return nil }
            let pair = query.pairs[index]
            return (pair.name, .string(pair.value))
        }
        return interface.prototype
    }
}
