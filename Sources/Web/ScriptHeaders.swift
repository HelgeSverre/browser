import Foundation
import JavaScript

/// The response header list shared by the native consumer and the Headers wrapper.
final class ScriptHeaders {
    private var fields: [String: [String]]
    private let immutable: Bool

    init(network fields: [String: [String]]) {
        self.fields = fields
        immutable = true
    }

    init(_ entries: [(name: String, value: String)]) throws {
        fields = [:]
        immutable = false
        for entry in entries {
            try update("append", name: Self.name(entry.name), value: entry.value)
        }
    }

    func get(_ name: String) -> String? { fields[name]?.joined(separator: ", ") }

    func defaultContentType(_ value: String) {
        if fields["content-type"] == nil { fields["content-type"] = [value] }
    }

    static func validateByteString(_ string: String) throws {
        guard string.utf16.allSatisfy({ $0 <= 255 }) else { throw JSError.type("Expected a ByteString") }
    }

    static func entries(_ value: JSValue, in context: JSContext) throws -> [(name: String, value: String)] {
        if case .undefined = value { return [] }
        guard case .object(let object) = value else { throw JSError.type("Invalid headers") }
        if let headers = object.hostState as? ScriptHeaders {
            return headers.fields.map { ($0.key, $0.value.joined(separator: ", ")) }
        }
        return try context.stringPairs(object, validating: validateByteString)
    }

    private static let token = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~"
    )

    static func isToken(_ input: String) -> Bool {
        !input.isEmpty && input.unicodeScalars.allSatisfy(token.contains)
    }

    private static func name(_ input: String) throws -> String {
        guard isToken(input) else {
            throw JSError.type("Invalid header name")
        }
        return input.lowercased()
    }

    private func update(_ method: String, name: String, value: String) throws {
        let normalized = value.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        guard !normalized.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else {
            throw JSError.type("Invalid header value")
        }
        guard !immutable else { throw JSError.type("Headers are immutable") }
        guard name != "set-cookie", name != "set-cookie2" else { return }
        switch method {
        case "append": fields[name, default: []].append(normalized)
        case "set": fields[name] = [normalized]
        default: fields.removeValue(forKey: name)
        }
    }

    static func install(in context: JSContext) -> JSObject {
        context.installHostInterface("Headers") { interface in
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
        }
    }
}
