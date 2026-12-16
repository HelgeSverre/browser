import Foundation
import JavaScript
import Networking

extension ScriptBridge {
    func installFetch() {
        window.defineHostFunction("fetch") { [weak self] arguments in
            guard let self else { return .undefined }
            let promise = try context.makePromise()
            do {
                guard let input = arguments.first else { throw JSError.type("Missing request URL") }
                let address = try context.string(input)
                let document = location.url
                guard address.utf8.count <= 65_536,
                    let url = URL(string: address, relativeTo: document)?.absoluteURL,
                    url.isWebAddress
                else { throw JSError.type("Invalid request URL") }
                let options = try FetchOptions(arguments.dropFirst().first, in: context)
                try fetches.enqueue(
                    promise,
                    url: url,
                    document: document,
                    credentials: options.credentials,
                    policy: policy.connectionPolicy(sameOriginOnly: options.sameOriginOnly)
                )
            } catch {
                try context.reject(promise, because: error)
            }
            return promise.value
        }
    }
}

/// Only issue simple GETs. Unsupported request options must never silently
/// turn a caller's request into one with different access or credentials.
private struct FetchOptions {
    var credentials: ScriptCredentials = .sameOrigin
    var sameOriginOnly = false

    init(_ options: JSValue?, in context: JSContext) throws {
        switch options {
        case nil, .undefined, .null: return
        case .object(let object):
            func field(_ name: String) throws -> JSValue? {
                let value = try context.property(name, of: .object(object))
                if case .undefined = value { return nil }
                return value
            }
            func string(_ key: String, default fallback: String) throws -> String {
                try field(key).map(context.string) ?? fallback
            }
            switch try field("body") {
            case nil, .null: break
            default: throw JSError.type("GET request cannot have a body")
            }
            let mode = try string("mode", default: "cors")
            guard
                let credentials = try ScriptCredentials(
                    rawValue: string("credentials", default: "same-origin")
                ),
                mode == "cors" || mode == "same-origin",
                try string("method", default: "GET").uppercased() == "GET",
                try string("redirect", default: "follow") == "follow",
                try string("integrity", default: "").isEmpty,
                try field("headers") == nil, try field("signal") == nil
            else {
                throw JSError.type("Unsupported fetch options")
            }
            self.credentials = credentials
            sameOriginOnly = mode == "same-origin"
        default:
            throw JSError.type("Invalid request options")
        }
    }
}

extension Response {
    func scriptValue(in context: JSContext) -> JSValue {
        let object = JSObject()
        let finalURL = String(url.absoluteString.prefix { $0 != "#" })
        let code = status
        let kind = isCORS ? "cors" : "basic"
        let followed = redirected
        object.defineAccessor("url", getter: { .string(finalURL) })
        object.defineAccessor("status", getter: { .number(Double(code)) })
        object.defineAccessor("ok", getter: { .boolean((200..<300).contains(code)) })
        object.defineAccessor("type", getter: { .string(kind) })
        object.defineAccessor("redirected", getter: { .boolean(followed) })
        let fields = JSObject()
        for name in ["get", "has"] {
            fields.defineHostFunction(name) { [weak context, headers] arguments in
                guard let input = arguments.first, let context else {
                    throw JSError.type("Missing header name")
                }
                let key = try context.string(input).lowercased()
                let values = headers[key]
                if name == "has" { return .boolean(values != nil) }
                return values.map { .string($0.joined(separator: ", ")) } ?? .null
            }
        }
        object.defineAccessor("headers", getter: { .object(fields) })

        let nullBody = [101, 103, 204, 205, 304].contains(code)
        var body: Data? = nullBody ? nil : data
        object.defineAccessor("bodyUsed", getter: { .boolean(!nullBody && body == nil) })
        for name in ["text", "json"] {
            object.defineHostFunction(name) { [weak context] _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                guard let bytes = nullBody ? Data() : body else {
                    try context.reject(promise, typeError: "Response body has already been read")
                    return promise.value
                }
                body = nil
                let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
                let text = String(decoding: bytes.dropFirst(start), as: UTF8.self)
                if name == "json" {
                    try context.resolve(promise, json: text)
                } else {
                    try context.resolve(promise, with: .string(text))
                }
                return promise.value
            }
        }
        return .object(object)
    }
}
