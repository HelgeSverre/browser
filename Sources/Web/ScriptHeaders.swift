import Foundation
import JavaScript
import Networking

/// The native Fetch header list and its Web IDL mutation guard.
final class ScriptHeaders {
    enum Guard: Sendable { case none, immutable, response, request, noCORS }
    struct Snapshot: Sendable {
        let fields: [String: [String]]
        let guardKind: Guard

        func get(_ name: String) -> String? {
            fields[name.lowercased()]?.joined(separator: ", ")
        }
    }
    private typealias Pair = (name: String, value: String)
    private var ordered: [Pair]?
    private var fields: [String: [String]] {
        didSet { ordered = nil }
    }
    private let guardKind: Guard
    private(set) var author = AuthorRequestHeaders()

    init(network fields: [String: [String]]) {
        self.fields = fields
        guardKind = .immutable
    }

    var snapshot: Snapshot { Snapshot(fields: fields, guardKind: guardKind) }

    init(snapshot: Snapshot) {
        fields = snapshot.fields
        guardKind = snapshot.guardKind
        if guardKind == .request || guardKind == .noCORS {
            for (name, values) in fields {
                for value in values {
                    if let header = FetchHeader(name: name, value: value) {
                        author.combine(header)
                    }
                }
            }
        }
    }

    init(copying original: ScriptHeaders) {
        fields = original.fields
        guardKind = original.guardKind
        author = original.author
    }

    init(_ entries: [(name: String, value: String)], guardKind: Guard = .response) throws {
        fields = [:]
        self.guardKind = guardKind
        for entry in entries {
            try update("append", name: Self.name(entry.name), value: entry.value)
        }
    }

    func get(_ name: String) -> String? { fields[name]?.joined(separator: ", ") }

    func defaultContentType(_ value: String) throws {
        if fields["content-type"] == nil { try update("set", name: "content-type", value: value) }
    }

    static func validateByteString(_ string: String) throws {
        guard string.utf16.allSatisfy({ $0 <= 255 }) else { throw JSError.type("Expected a ByteString") }
    }

    var entries: [(name: String, value: String)] {
        // Fetch sorts and combines the current list on each iterator step.
        // Reuse it until a mutation changes the pairs at those indices.
        if let ordered { return ordered }
        var result: [Pair] = []
        for (name, values) in fields.sorted(by: { $0.key < $1.key }) {
            if name == "set-cookie" {
                result.append(contentsOf: values.map { (name, $0) })
            } else {
                result.append((name, values.joined(separator: ", ")))
            }
        }
        ordered = result
        return result
    }

    static func entries(_ value: JSValue, in context: JSContext) throws -> StringPairs {
        if case .undefined = value { return .success([]) }
        guard case .object(let object) = value else { throw JSError.type("Invalid headers") }
        return try context.stringPairs(object, validating: validateByteString)
    }

    private static func name(_ input: String) throws -> String {
        guard FetchHeader.isToken(input) else { throw JSError.type("Invalid header name") }
        return input.lowercased()
    }

    private func update(_ method: String, name: String, value: String) throws {
        guard let header = FetchHeader(name: name, value: value) else {
            throw JSError.type("Invalid header value")
        }
        switch guardKind {
        case .immutable: throw JSError.type("Headers are immutable")
        case .none: break
        case .response:
            guard name != "set-cookie", name != "set-cookie2" else { return }
        case .request, .noCORS:
            if header.forbiddenRequestHeader { return }
            if guardKind == .noCORS {
                guard ["accept", "accept-language", "content-language", "content-type"].contains(name) else {
                    return
                }
                if method != "delete" {
                    var candidate = AuthorRequestHeaders()
                    if method == "append", let previous = get(name),
                        let field = FetchHeader(name: name, value: previous)
                    {
                        candidate.combine(field)
                    }
                    candidate.combine(header)
                    guard candidate.isCORSSafelisted else { return }
                }
            }
            if method != "append" { author.remove(name) }
            if method != "delete" { author.combine(header) }
        }
        switch method {
        case "append": fields[name, default: []].append(header.value)
        case "set": fields[name] = [header.value]
        default: fields.removeValue(forKey: name)
        }
    }

    private static func require(_ value: JSValue) throws -> ScriptHeaders {
        guard case .object(let object) = value, let headers = object.hostState as? ScriptHeaders else {
            throw JSError.type("Expected Headers")
        }
        return headers
    }

    static func install(in context: JSContext) -> JSObject {
        let interface = context.installHostInterface("Headers", length: 0) { [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            object.hostState = try ScriptHeaders(
                entries(args.first ?? .undefined, in: context).get(),
                guardKind: .none
            )
        }

        for method in ["get", "has", "append", "set", "delete"] {
            let length = method == "append" || method == "set" ? 2 : 1
            interface.method(method, length: length) { [weak context] receiver, args in
                let headers = try require(receiver)
                guard let context, args.count >= length else { throw JSError.type("Missing header argument") }
                let key = try context.string(args[0])
                try validateByteString(key)
                let value = length == 2 ? try context.string(args[1]) : ""
                try validateByteString(value)
                let name = try Self.name(key)
                switch method {
                case "get": return headers.get(name).map(JSValue.string) ?? .null
                case "has": return .boolean(headers.fields[name] != nil)
                default:
                    try headers.update(method, name: name, value: value)
                    return .undefined
                }
            }
        }
        interface.method("getSetCookie", length: 0) { [weak context] receiver, _ in
            let cookies = try require(receiver).fields["set-cookie"] ?? []
            guard let context else { throw JSError.host("Context closed") }
            return try context.makeArray(cookies.map(JSValue.string))
        }
        context.installPairIteration("Headers", on: interface, require: require) { headers, index in
            let entries = headers.entries
            guard entries.indices.contains(index) else { return nil }
            let (name, value) = entries[index]
            return (name, .string(value))
        }
        return interface.prototype
    }

    static func installGetter(
        on interface: JSHostInterface,
        prototype: JSObject,
        in context: JSContext,
        require: @escaping (JSValue) throws -> ScriptHeaders
    ) {
        let slot = JSHostSlot("headers")
        interface.getter("headers") { [weak context] receiver in
            guard let context, case .object(let object) = receiver else {
                throw JSError.type("Expected a Fetch object")
            }
            let headers = try require(receiver)
            if let cached = slot[object] { return cached }
            let fields = context.makeHostObject(prototype: prototype)
            fields.hostState = headers
            slot[object] = .object(fields)
            return .object(fields)
        }
    }
}
