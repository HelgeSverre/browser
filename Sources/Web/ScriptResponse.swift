import Foundation
import JavaScript
import Networking
import WebAssemblyBindings

/// Realm-local Fetch response bindings shared by document and worker hosts.
final class ScriptResponse {
    struct Snapshot: Sendable {
        let status: Int
        let statusText: String
        let type: String
        let url: String
        let redirected: Bool
        let headers: ScriptHeaders.Snapshot
        let body: Data?
    }

    /// The filtered HTTP fields and body belong to the response, independently
    /// of any properties that script shadows on its wrapper.
    final class State: JSReferenceHolder {
        var abortError: JSStoredError?
        func visitReferences(_ graph: inout JSReferenceGraph) {
            abortError?.visitReferences(&graph)
            if case .readable(let body) = content { body.visitReferences(&graph) }
        }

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
            case readable(ScriptFetchBody)
            case used
        }
        private var content = Content.null
        private weak var fetches: ScriptFetches?

        fileprivate init(_ response: Response, body: ScriptFetches.Body?, fetches: ScriptFetches) {
            status = response.status
            let local = response.url.scheme == "blob" || response.url.scheme == "data"
            statusText = local ? (status == 206 ? "Partial Content" : "OK") : response.statusText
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

        private static func parseInit(_ options: JSValue, in context: JSContext) throws -> (
            status: Int, statusText: String, headers: ScriptHeaders
        ) {
            var entries: StringPairs = .success([])
            var code = 200
            var message = ""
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
            return (code, message, try ScriptHeaders(entries.get()))
        }

        fileprivate init(emptyType: String) {
            status = 0
            statusText = ""
            type = emptyType
            url = ""
            redirected = false
            headers = ScriptHeaders(network: [:])
        }

        fileprivate init(redirect location: String, status code: Int) {
            status = code
            statusText = ""
            type = "default"
            url = ""
            redirected = false
            headers = ScriptHeaders(network: ["location": [location]])
        }

        fileprivate init(json data: JSValue, options: JSValue, in context: JSContext) throws {
            guard let text = try context.stringifyJSON(data) else {
                throw JSError.type("Value is not JSON serializable")
            }
            let parsed = try Self.parseInit(options, in: context)
            guard !Response.isNullBodyStatus(parsed.status) else {
                throw JSError.type("Response status does not allow a body")
            }
            try parsed.headers.defaultContentType("application/json")
            status = parsed.status
            statusText = parsed.statusText
            type = "default"
            url = ""
            redirected = false
            headers = parsed.headers
            content = .bytes(Data(text.utf8))
        }

        fileprivate init(_ args: [JSValue], streams: ScriptStreams.Readable, in context: JSContext) throws {
            let input = args.first ?? .null
            let streaming = streams.contains(input)
            let body = try streaming ? nil : ScriptBodyInit(input, in: context)
            let parsed = try Self.parseInit(args.dropFirst().first ?? .undefined, in: context)
            status = parsed.status
            statusText = parsed.statusText
            type = "default"
            url = ""
            redirected = false
            headers = parsed.headers
            if (streaming || body != nil) && Response.isNullBodyStatus(parsed.status) {
                throw JSError.type("Response status does not allow a body")
            }
            if streaming {
                content = .readable(try ScriptFetchBody(input, using: streams))
            } else if let body {
                content = .bytes(try body.extract(in: context, headers: headers))
            }
        }

        fileprivate init(cloning source: State, streams: ScriptStreams.Readable, in context: JSContext) throws
        {
            status = source.status
            statusText = source.statusText
            type = source.type
            url = source.url
            redirected = source.redirected
            headers = ScriptHeaders(copying: source.headers)
            if var body = try source.readable(using: streams, in: context) {
                let copy = try body.clone(using: streams)
                source.content = .readable(body)
                content = .readable(copy)
            }
        }

        fileprivate init(snapshot: Snapshot) {
            status = snapshot.status
            statusText = snapshot.statusText
            type = snapshot.type
            url = snapshot.url
            redirected = snapshot.redirected
            headers = ScriptHeaders(snapshot: snapshot.headers)
            if let body = snapshot.body {
                content = .bytes(body)
            } else {
                content = .null
            }
        }

        /// Keep native reads (including streaming compilation) off the JS heap until
        /// script asks for a stream or cloning requires two independent branches.
        fileprivate func readable(using streams: ScriptStreams.Readable, in context: JSContext) throws
            -> ScriptFetchBody?
        {
            let body: ScriptFetchBody
            switch content {
            case .null: return nil
            case .readable(let current): return current
            case .bytes(let bytes):
                body = try ScriptFetchBody(streams.buffered(bytes, in: context))
            case .stream(let input):
                guard let fetches else { throw JSError.host("Context closed") }
                body = try ScriptFetchBody(streams.create(byteStream: true, in: context))
                if let abortError {
                    try body.stream.fail(abortError.error)
                } else {
                    try fetches.connect(input, to: body.stream)
                }
            case .used:
                body = try ScriptFetchBody(streams.buffered(Data(), in: context))
                try body.stream.consumeBufferedBody()
            }
            content = .readable(body)
            return body
        }

        var ok: Bool { (200..<300).contains(status) }
        var contentType: String? { headers.get("content-type") }
        var headerSnapshot: ScriptHeaders.Snapshot { headers.snapshot }
        var hasBody: Bool {
            if case .null = content { return false }
            return true
        }
        var isLocked: Bool {
            if case .readable(let body) = content { return body.stream.reader != nil }
            return false
        }
        var isUsed: Bool {
            if case .used = content { return true }
            if case .readable(let body) = content { return body.stream.disturbed }
            return false
        }

        func snapshot(body: Data?) -> Snapshot {
            Snapshot(
                status: status,
                statusText: statusText,
                type: type,
                url: url,
                redirected: redirected,
                headers: headers.snapshot,
                body: body
            )
        }

        func consume(
            into compilation: WebAssemblyHost.Compilation? = nil,
            complete: @escaping (Result<Data, any Error>) throws -> Void
        ) throws {
            switch content {
            case .null:
                try complete(.success(Data()))
            case .readable(let body):
                try body.consume(into: compilation, complete: complete)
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

    init(
        in context: JSContext,
        streams: @escaping () -> ScriptStreams.Readable,
        headers headerPrototype: JSObject,
        bodyPrototypes: ScriptBlob.Prototypes,
        settings: @escaping () -> ScriptRequest.Settings
    ) {
        let interface = context.installHostInterface("Response", length: 0) {
            [weak context] object, arguments in
            guard let context else { throw JSError.host("Context closed") }
            object.hostState = try State(arguments, streams: streams(), in: context)
        }
        prototype = interface.prototype
        interface.getter("body") { [weak context] receiver in
            guard let context else { throw JSError.host("Context closed") }
            return try Self.require(receiver).readable(using: streams(), in: context)?.value ?? .null
        }
        interface.method("clone", length: 0) { [weak context, weak prototype] receiver, _ in
            guard let context, let prototype else { throw JSError.host("Context closed") }
            let copy = context.makeHostObject(prototype: prototype)
            copy.hostState = try State(cloning: Self.require(receiver), streams: streams(), in: context)
            return .object(copy)
        }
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
        ScriptBodyInit.installReaders(on: interface, in: context, bodyPrototypes: bodyPrototypes) {
            receiver,
            complete in
            let response = try Self.require(receiver)
            try response.consume { try complete($0, response.contentType) }
        }
        guard case .object(let constructor) = prototype["constructor"] else { return }
        constructor["error"] = .object(
            context.makeHostFunction("error", length: 0) { [weak context, weak prototype] _ in
                guard let context, let prototype else { throw JSError.host("Context closed") }
                let object = context.makeHostObject(prototype: prototype)
                object.hostState = State(emptyType: "error")
                return .object(object)
            }
        )
        constructor["redirect"] = .object(
            context.makeHostFunction("redirect", length: 1) { [weak context, weak prototype] args in
                guard let context, let prototype else { throw JSError.host("Context closed") }
                guard let input = args.first else { throw JSError.type("Missing redirect URL") }
                let urlText = try context.string(input)
                let code: Int
                if let statusArg = args.dropFirst().first, case .undefined = statusArg {
                    code = 302
                } else if let statusArg = args.dropFirst().first {
                    code = Int(UInt16(truncatingIfNeeded: try context.int32(statusArg)))
                } else {
                    code = 302
                }
                guard let parsed = URLRecord.parse(urlText, base: settings().base()) else {
                    throw JSError.type("Invalid redirect URL")
                }
                guard [301, 302, 303, 307, 308].contains(code) else {
                    throw JSError.range("Invalid redirect status")
                }
                let object = context.makeHostObject(prototype: prototype)
                object.hostState = State(redirect: parsed.href, status: code)
                return .object(object)
            }
        )
        constructor["json"] = .object(
            context.makeHostFunction("json", length: 1) { [weak context, weak prototype] args in
                guard let context, let prototype else { throw JSError.host("Context closed") }
                let object = context.makeHostObject(prototype: prototype)
                object.hostState = try State(
                    json: args.first ?? .undefined,
                    options: args.dropFirst().first ?? .undefined,
                    in: context
                )
                return .object(object)
            }
        )
    }

    func value(
        for response: Response,
        body: ScriptFetches.Body?,
        fetches: ScriptFetches,
        in context: JSContext
    ) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState =
            if response.isOpaqueRedirect {
                State(emptyType: "opaqueredirect")
            } else if response.isOpaque {
                State(emptyType: "opaque")
            } else {
                State(response, body: body, fetches: fetches)
            }
        return .object(object)
    }

    func value(for snapshot: Snapshot, in context: JSContext) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = State(snapshot: snapshot)
        return .object(object)
    }

}
