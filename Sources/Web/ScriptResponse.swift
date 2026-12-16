import Foundation
import JavaScript
import Networking

/// Realm-local Fetch response bindings shared by document and worker hosts.
final class ScriptResponse {
    private let prototype: JSObject

    init(in context: JSContext) {
        prototype = context.installHostInterface("Response")
    }

    func value(for response: Response, in context: JSContext) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        let finalURL = String(response.url.absoluteString.prefix { $0 != "#" })
        let code = response.status
        object.defineAccessor("url", getter: { .string(finalURL) })
        object.defineAccessor("status", getter: { .number(Double(code)) })
        object.defineAccessor("ok", getter: { .boolean((200..<300).contains(code)) })
        object.defineAccessor("type", getter: { .string(response.isCORS ? "cors" : "basic") })
        object.defineAccessor("redirected", getter: { .boolean(response.redirected) })
        let headers = headerObject(response.headers, in: context)
        object.defineAccessor("headers", getter: { .object(headers) })

        let body = ScriptResponseBody(response: response)
        object.defineAccessor("bodyUsed", getter: { .boolean(body.isUsed) })
        installBodyMethods(on: object, body: body, in: context)
        return .object(object)
    }

    private func headerObject(_ headers: [String: [String]], in context: JSContext) -> JSObject {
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
        return fields
    }

    private func installBodyMethods(on object: JSObject, body: ScriptResponseBody, in context: JSContext) {
        for name in ["arrayBuffer", "text", "json"] {
            object.defineHostFunction(name) { [weak context] _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                guard let bytes = body.consume() else {
                    try context.reject(promise, typeError: "Response body has already been read")
                    return promise.value
                }
                switch name {
                case "arrayBuffer":
                    try context.resolve(promise, with: try context.makeArrayBuffer(copying: Array(bytes)))
                case "json":
                    try context.resolve(promise, json: Self.decodeText(bytes))
                default:
                    try context.resolve(promise, with: .string(Self.decodeText(bytes)))
                }
                return promise.value
            }
        }
    }

    private static func decodeText(_ bytes: Data) -> String {
        let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        return String(decoding: bytes.dropFirst(start), as: UTF8.self)
    }
}

private final class ScriptResponseBody {
    private let hasBody: Bool
    private var bytes: Data?

    init(response: Response) {
        hasBody = ![101, 103, 204, 205, 304].contains(response.status)
        bytes = hasBody ? response.data : nil
    }

    var isUsed: Bool { hasBody && bytes == nil }

    func consume() -> Data? {
        guard hasBody else { return Data() }
        defer { bytes = nil }
        return bytes
    }
}
