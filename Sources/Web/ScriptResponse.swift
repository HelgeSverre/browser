import Foundation
import JavaScript
import Networking
import WebAssemblyBindings

/// Realm-local Fetch response bindings shared by document and worker hosts.
final class ScriptResponse {
    /// The filtered HTTP fields and body belong to the response, independently
    /// of any properties that script shadows on its wrapper.
    final class State: JSReferenceHolder {
        var abortError: JSStoredError?
        func visitReferences(_ graph: inout JSReferenceGraph) { abortError?.visitReferences(&graph) }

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

        fileprivate init(_ response: Response, body: ScriptFetches.Body?, fetches: ScriptFetches) {
            status = response.status
            let local = response.url.scheme == "blob"
            statusText = local ? (status == 206 ? "Partial Content" : "OK") : ""
            type = response.isCORS ? "cors" : "basic"
            url = String(response.url.absoluteString.prefix { $0 != "#" })
            redirected = response.redirected
            headers = ScriptHeaders(network: response.headers)
            if local {
                content = .bytes(response.data)
            } else if let body, !Response.isNullBodyStatus(status) {
                content = .stream(body)
            }
            self.fetches = fetches
        }

        fileprivate init(_ args: [JSValue], in context: JSContext) throws {
            let body = try ScriptBodyInit(args.first ?? .null, in: context)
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
                guard !Response.isNullBodyStatus(code) else {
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
                fetches.read(body, into: compilation) { [self] result in
                    try complete(abortError.map { .failure($0.error) } ?? result)
                }
            case .bytes(let bytes):
                content = .used
                try complete(.success(bytes))
            case .used:
                throw JSError.type("Response body has already been read")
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

    init(in context: JSContext, headers headerPrototype: JSObject, blobPrototype: JSObject) {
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
        ScriptHeaders.installGetter(on: interface, prototype: headerPrototype, in: context) {
            try Self.require($0).headers
        }
        ScriptBodyInit.installReaders(on: interface, in: context, blobPrototype: blobPrototype) {
            receiver,
            complete in
            let response = try Self.require(receiver)
            try response.consume { try complete($0, response.contentType) }
        }
    }

    func value(
        for response: Response,
        body: ScriptFetches.Body?,
        fetches: ScriptFetches,
        in context: JSContext
    ) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = State(response, body: body, fetches: fetches)
        return .object(object)
    }

}
