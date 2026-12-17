import Foundation
import JavaScript
import Networking

/// The native Fetch header list and its Web IDL mutation guard.
final class ScriptHeaders {
    enum Guard { case none, immutable, response, request, noCORS }
    private var fields: [String: [String]]
    private let guardKind: Guard
    private(set) var author = AuthorRequestHeaders()

    init(network fields: [String: [String]]) {
        self.fields = fields
        guardKind = .immutable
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
        fields.map { ($0.key, $0.value.joined(separator: ", ")) }
    }

    static func entries(_ value: JSValue, in context: JSContext) throws -> [(name: String, value: String)] {
        if case .undefined = value { return [] }
        guard case .object(let object) = value else { throw JSError.type("Invalid headers") }
        if let headers = object.hostState as? ScriptHeaders { return headers.entries }
        return try context.stringPairs(object, validating: validateByteString)
    }

    private static func name(_ input: String) throws -> String {
        guard FetchHeader.isToken(input) else { throw JSError.type("Invalid header name") }
        return input.lowercased()
    }

    func authorExcluding(_ name: String) throws -> AuthorRequestHeaders {
        var result = AuthorRequestHeaders()
        for (other, values) in fields where other != name {
            for value in values {
                guard let field = FetchHeader(name: other, value: value), result.combine(field)
                else { throw JSError.type("Request header capacity exceeded") }
            }
        }
        return result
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
                        guard candidate.combine(field) else { return }
                    }
                    guard candidate.combine(header), candidate.isCORSSafelisted else { return }
                }
            }
            if method == "append" || fields[name] == nil {
                guard method != "delete" else { return }
                guard author.combine(header) else { throw JSError.type("Request header capacity exceeded") }
            } else {
                // Replacing or deleting an entry returns its space to the shared transport budget.
                var replacement = try authorExcluding(name)
                if method == "set", !replacement.combine(header) {
                    throw JSError.type("Request header capacity exceeded")
                }
                author = replacement
            }
        }
        switch method {
        case "append": fields[name, default: []].append(header.value)
        case "set": fields[name] = [header.value]
        default: fields.removeValue(forKey: name)
        }
    }

    static func install(in context: JSContext) -> JSObject {
        let interface = context.installHostInterface("Headers", length: 0) { [weak context] object, args in
            guard let context else { throw JSError.host("Context closed") }
            object.hostState = try ScriptHeaders(
                entries(args.first ?? .undefined, in: context),
                guardKind: .none
            )
        }

        for method in ["get", "has", "append", "set", "delete"] {
            let length = method == "append" || method == "set" ? 2 : 1
            interface.method(method, length: length) { [weak context] receiver, args in
                guard case .object(let object) = receiver,
                    let headers = object.hostState as? ScriptHeaders,
                    let context, args.count >= length
                else { throw JSError.type("Expected Headers and a header name") }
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
