import Foundation
import JavaScript
import Networking

/// Realm-local Fetch response bindings shared by document and worker hosts.
final class ScriptResponse {
    /// The filtered HTTP fields and body belong to the response, independently
    /// of any properties that script shadows on its wrapper.
    final class State {
        let status: Int
        let type: String
        fileprivate let url: String
        fileprivate let redirected: Bool
        fileprivate let headers: [String: [String]]
        private let hasBody: Bool
        private var bytes: Data?

        fileprivate init(_ response: Response) {
            status = response.status
            type = response.isCORS ? "cors" : "basic"
            url = String(response.url.absoluteString.prefix { $0 != "#" })
            redirected = response.redirected
            headers = response.headers
            hasBody = ![101, 103, 204, 205, 304].contains(status)
            bytes = hasBody ? response.data : nil
        }

        var ok: Bool { (200..<300).contains(status) }
        var contentType: String? { headers["content-type"]?.joined(separator: ", ") }
        var isUsed: Bool { hasBody && bytes == nil }

        func consume() throws -> Data {
            guard hasBody else { return Data() }
            guard let data = bytes else { throw JSError.type("Response body has already been read") }
            bytes = nil
            return data
        }
    }

    static func require(_ receiver: JSValue) throws -> State {
        guard case .object(let object) = receiver, let state = object.hostState as? State else {
            throw JSError.type("Expected a Response")
        }
        return state
    }

    static func consumeWebAssembly(_ value: JSValue) throws -> [UInt8] {
        let response = try require(value)
        // The WebAssembly Web API compares the whole field, including any parameters.
        guard let type = response.contentType?.trimmingCharacters(in: CharacterSet(charactersIn: " \t")),
            type.utf8.allSatisfy({ $0 < 128 }), type.lowercased() == "application/wasm"
        else { throw JSError.type("Expected application/wasm") }
        guard response.type == "basic" || response.type == "cors" || response.type == "default", response.ok
        else { throw JSError.type("Expected an accessible, successful response") }
        return Array(try response.consume())
    }

    private let prototype: JSObject
    private let headers = JSHostSlot("headers")

    init(in context: JSContext) {
        let slot = headers
        prototype = context.installHostInterface("Response") { interface in
            interface.getter("url") { .string(try Self.require($0).url) }
            interface.getter("status") { .number(Double(try Self.require($0).status)) }
            interface.getter("ok") { .boolean(try Self.require($0).ok) }
            interface.getter("type") { .string(try Self.require($0).type) }
            interface.getter("redirected") { .boolean(try Self.require($0).redirected) }
            interface.getter("bodyUsed") { .boolean(try Self.require($0).isUsed) }
            interface.getter("headers") { receiver in
                guard case .object(let object) = receiver, let fields = slot[object] else {
                    throw JSError.type("Expected a Response")
                }
                return fields
            }
            for name in ["arrayBuffer", "text", "json"] {
                interface.method(name, length: 0) { [weak context] receiver, _ in
                    guard let context else { return .undefined }
                    let promise = try context.makePromise()
                    do {
                        let bytes = try Self.require(receiver).consume()
                        switch name {
                        case "arrayBuffer":
                            try context.resolve(
                                promise,
                                with: try context.makeArrayBuffer(copying: Array(bytes))
                            )
                        case "json":
                            try context.resolve(promise, json: Self.decodeText(bytes))
                        default:
                            try context.resolve(promise, with: .string(Self.decodeText(bytes)))
                        }
                    } catch {
                        try context.reject(promise, because: error)
                    }
                    return promise.value
                }
            }
        }
    }

    func value(for response: Response, in context: JSContext) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        let state = State(response)
        object.hostState = state
        headers[object] = .object(headerObject(state.headers, in: context))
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

    private static func decodeText(_ bytes: Data) -> String {
        let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        return String(decoding: bytes.dropFirst(start), as: UTF8.self)
    }
}
