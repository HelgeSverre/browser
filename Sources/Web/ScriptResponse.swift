import Foundation
import JavaScript
import Networking
import WebAssemblyBindings

/// Realm-local Fetch response bindings shared by document and worker hosts.
final class ScriptResponse {
    /// The filtered HTTP fields and body belong to the response, independently
    /// of any properties that script shadows on its wrapper.
    final class State {
        let status: Int
        fileprivate let statusText: String
        let type: String
        fileprivate let url: String
        fileprivate let redirected: Bool
        fileprivate let headers: ScriptHeaders
        private enum Content {
            case null
            case bytes(Data)
            case stream(ScriptFetches.Body)
            case used
        }
        private var content = Content.null
        private weak var fetches: ScriptFetches?

        fileprivate init(_ response: Response, body: ScriptFetches.Body, fetches: ScriptFetches) {
            status = response.status
            statusText = ""
            type = response.isCORS ? "cors" : "basic"
            url = String(response.url.absoluteString.prefix { $0 != "#" })
            redirected = response.redirected
            headers = ScriptHeaders(network: response.headers)
            if !Self.nullBodyStatuses.contains(status) { content = .stream(body) }
            self.fetches = fetches
        }

        private static let nullBodyStatuses = [101, 103, 204, 205, 304]

        fileprivate init(_ args: [JSValue], in context: JSContext) throws {
            let body = try Body(args.first ?? .null, in: context)
            var entries: [(name: String, value: String)] = []
            var code = 200
            var message = ""
            let options = args.dropFirst().first ?? .undefined
            switch options {
            case .null, .undefined: break
            case .object:
                entries = try ScriptHeaders.entries(context.property("headers", of: options), in: context)
                switch try context.property("status", of: options) {
                case .undefined: break
                case let value: code = Int(UInt16(truncatingIfNeeded: try context.int32(value)))
                }
                switch try context.property("statusText", of: options) {
                case .undefined: break
                case let text:
                    message = try context.string(text)
                    try ScriptHeaders.validateByteString(message)
                }
            default: throw JSError.type("Invalid response options")
            }
            guard (200...599).contains(code) else { throw JSError.range("Invalid response status") }
            guard message.utf16.allSatisfy({ $0 == 9 || ($0 >= 32 && $0 != 127) }) else {
                throw JSError.type("Invalid status text")
            }
            status = code
            statusText = message
            type = "default"
            url = ""
            redirected = false
            headers = try ScriptHeaders(entries)
            if let body {
                guard !Self.nullBodyStatuses.contains(code) else {
                    throw JSError.type("Response status does not allow a body")
                }
                content = .bytes(try body.extract(in: context, headers: headers))
            }
        }

        var ok: Bool { (200..<300).contains(status) }
        var contentType: String? { headers.get("content-type") }
        var isUsed: Bool {
            if case .used = content { return true }
            return false
        }

        func consume(
            into compilation: WebAssemblyHost.Compilation? = nil,
            complete: @escaping (Result<Data, any Error>) throws -> Void
        ) throws {
            switch content {
            case .null:
                try complete(.success(Data()))
            case .stream(let body):
                guard let fetches else { throw JSError.host("Context closed") }
                content = .used
                fetches.read(body, into: compilation, complete: complete)
            case .bytes(let bytes):
                content = .used
                try complete(.success(bytes))
            case .used:
                throw JSError.type("Response body has already been read")
            }
        }
    }

    /// Convert the BodyInit union before reading ResponseInit. The byte snapshot
    /// happens after the dictionary getters, which can mutate or detach the buffer.
    private enum Body {
        case buffer(JSValue)
        case query(URLQuery)
        case text(String)

        init?(_ value: JSValue, in context: JSContext) throws {
            switch value {
            case .undefined, .null: return nil
            case .object(let object):
                if let query = object.hostState as? URLQuery {
                    self = .query(query)
                    return
                }
                do {
                    try context.validateBufferSource(value, operation: "Response")
                    self = .buffer(value)
                    return
                } catch JSError.type { break }
            default: break
            }
            self = .text(try context.string(value))
        }

        func extract(in context: JSContext, headers: ScriptHeaders) throws -> Data {
            switch self {
            case .buffer(let value):
                return Data(
                    try context.bufferSourceBytes(value, operation: "Response", detachedAsEmpty: true)
                )
            case .query(let query):
                headers.defaultContentType("application/x-www-form-urlencoded;charset=UTF-8")
                return Data(query.serialized.utf8)
            case .text(let text):
                headers.defaultContentType("text/plain;charset=UTF-8")
                return Data(text.utf8)
            }
        }
    }

    static func require(_ receiver: JSValue) throws -> State {
        guard case .object(let object) = receiver, let state = object.hostState as? State else {
            throw JSError.type("Expected a Response")
        }
        return state
    }

    static func consumeWebAssembly(
        _ value: JSValue,
        compilation: WebAssemblyHost.Compilation,
        complete: @escaping (Result<Data, any Error>) throws -> Void
    ) throws {
        let response = try require(value)
        // The WebAssembly Web API compares the whole field, including any parameters.
        guard let type = response.contentType?.trimmingCharacters(in: CharacterSet(charactersIn: " \t")),
            type.utf8.allSatisfy({ $0 < 128 }), type.lowercased() == "application/wasm"
        else { throw JSError.type("Expected application/wasm") }
        guard response.type == "basic" || response.type == "cors" || response.type == "default", response.ok
        else { throw JSError.type("Expected an accessible, successful response") }
        try response.consume(into: compilation, complete: complete)
    }

    private let prototype: JSObject

    init(in context: JSContext) {
        let slot = JSHostSlot("headers")
        let headerPrototype = ScriptHeaders.install(in: context)
        let interface = context.installHostInterface("Response", length: 0) {
            [weak context] object, arguments in
            guard let context else { throw JSError.host("Context closed") }
            object.hostState = try State(arguments, in: context)
        }
        prototype = interface.prototype
        interface.getter("statusText") { .string(try Self.require($0).statusText) }
        interface.getter("url") { .string(try Self.require($0).url) }
        interface.getter("status") { .number(Double(try Self.require($0).status)) }
        interface.getter("ok") { .boolean(try Self.require($0).ok) }
        interface.getter("type") { .string(try Self.require($0).type) }
        interface.getter("redirected") { .boolean(try Self.require($0).redirected) }
        interface.getter("bodyUsed") { .boolean(try Self.require($0).isUsed) }
        interface.getter("headers") { [weak context] receiver in
            guard let context, case .object(let object) = receiver else {
                throw JSError.type("Expected a Response")
            }
            let state = try Self.require(receiver)
            if let cached = slot[object] { return cached }
            let fields = context.makeHostObject(prototype: headerPrototype)
            fields.hostState = state.headers
            slot[object] = .object(fields)
            return .object(fields)
        }
        for name in ["arrayBuffer", "bytes", "text", "json"] {
            interface.method(name, length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    try Self.require(receiver).consume { result in
                        try Self.settle(promise, method: name, body: result, in: context)
                    }
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }
        }
    }

    func value(
        for response: Response,
        body: ScriptFetches.Body,
        fetches: ScriptFetches,
        in context: JSContext
    ) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = State(response, body: body, fetches: fetches)
        return .object(object)
    }

    private static func settle(
        _ promise: JSHostPromise,
        method: String,
        body: Result<Data, any Error>,
        in context: JSContext
    ) throws {
        do {
            let bytes = try body.get()
            switch method {
            case "arrayBuffer":
                try context.resolve(promise, with: try context.makeArrayBuffer(copying: Array(bytes)))
            case "bytes":
                try context.resolve(promise, with: try context.makeUint8Array(copying: Array(bytes)))
            case "json":
                try context.resolve(promise, json: decodeText(bytes))
            default:
                try context.resolve(promise, with: .string(decodeText(bytes)))
            }
        } catch {
            try context.reject(promise, because: error)
        }
    }

    private static func decodeText(_ bytes: Data) -> String {
        let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        return String(decoding: bytes.dropFirst(start), as: UTF8.self)
    }
}
