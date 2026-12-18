import Foundation
import JavaScript
import Networking

/// The Fetch request belongs to the realm. Only its validated transport fields
/// are passed to the network session, never script-visible wrapper properties.
final class ScriptRequest: JSReferenceHolder {
    typealias Settings = (client: URL, base: () -> URLRecord?, policy: ScriptPolicy)

    private struct Options {
        var method = "GET"
        var mode = "cors"
        var credentials = ScriptCredentials.sameOrigin
        var cache = "default"
        var redirect = "follow"
        var integrity = ""
        var keepalive = false
        var referrer = "about:client"
        var referrerPolicy: ReferrerPolicy?
    }

    private let url: String
    private let blob: BlobURLStore.Blob?
    private let options: Options
    private let headers: ScriptHeaders
    private let signal: JSValue
    private var bytes: Data?
    private var used = false
    private var readable: JSValue?
    private weak var stream: ScriptStream?

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(signal)
        graph.visit(readable)
    }

    private var bodyUsed: Bool { used || stream?.disturbed == true }

    private func checkBody() throws {
        guard !bodyUsed, stream?.reader == nil else { throw JSError.type("Request body is unusable") }
    }

    private func consume() throws -> Data {
        guard let bytes else { return Data() }
        try checkBody()
        try stream?.consumeBufferedBody()
        used = true
        // A consumed body is still non-null, but no longer needs its backing data.
        self.bytes = Data()
        return bytes
    }

    static func parse(_ address: String, base: URLRecord?) throws -> URLRecord {
        guard let record = URLRecord.parse(address, base: base) else {
            throw JSError.type("Invalid request URL")
        }
        return record
    }

    private static func require(_ receiver: JSValue) throws -> ScriptRequest {
        guard case .object(let object) = receiver, let request = object.hostState as? ScriptRequest else {
            throw JSError.type("Expected a Request")
        }
        return request
    }

    init(
        _ arguments: [JSValue],
        in context: JSContext,
        events: EventInterfaces,
        streams: ScriptStreams.Readable,
        settings: () -> Settings,
        cloning: Bool = false
    ) throws {
        guard let input = arguments.first else { throw JSError.type("Missing request URL") }
        let source = try? Self.require(input)
        let address = try source?.url ?? context.string(input)
        let initValue = arguments.dropFirst().first ?? .undefined
        var options = source?.options ?? Options()
        var hasOptions = false
        func field(_ name: String) throws -> JSValue? {
            switch initValue {
            case .null, .undefined: return nil
            case .object: break
            default: throw JSError.type("Invalid request options")
            }
            let value = try context.property(name, of: initValue)
            if case .undefined = value { return nil }
            hasOptions = true
            return value
        }
        func string(_ key: String, allowed: [String]? = nil) throws -> String? {
            guard let value = try field(key) else { return nil }
            let text = try context.string(value)
            if let allowed, !allowed.contains(text) { throw JSError.type("Invalid request " + key) }
            return text
        }

        // Web IDL converts dictionary members in lexicographic order before
        // resolving URLs, extracting bytes or transferring the original body.
        let bodyValue = try field("body") ?? .null
        guard !streams.contains(bodyValue) else { throw JSError.type("Unsupported streaming upload") }
        let body = try ScriptBodyInit(bodyValue, in: context)
        if let cache = try string(
            "cache",
            allowed: [
                "default", "no-store", "reload", "no-cache", "force-cache", "only-if-cached",
            ]
        ) {
            options.cache = cache
        }
        if let credentials = try string("credentials") {
            guard let value = ScriptCredentials(rawValue: credentials) else {
                throw JSError.type("Invalid credentials")
            }
            options.credentials = value
        }
        _ = try string("duplex", allowed: ["half"])
        let fields = try field("headers").map { try ScriptHeaders.entries($0, in: context) }
        if let integrity = try string("integrity") { options.integrity = integrity }
        if let keepalive = try field("keepalive") { options.keepalive = keepalive.isTruthy }
        let method = try string("method")
        if let method { try ScriptHeaders.validateByteString(method) }
        if let mode = try string("mode", allowed: ["navigate", "cors", "same-origin", "no-cors"]) {
            options.mode = mode
        }
        _ = try string("priority", allowed: ["auto", "high", "low"])
        if let redirect = try string("redirect", allowed: ["follow", "error", "manual"]) {
            options.redirect = redirect
        }
        let referrer = try string("referrer")
        let policy = try string("referrerPolicy")
        if let policy, !policy.isEmpty, ReferrerPolicy(rawValue: policy) == nil {
            throw JSError.type("Invalid referrer policy")
        }
        let parent = try field("signal") ?? source?.signal ?? .null
        let sourceSignal: ScriptAbortSignal?
        if case .null = parent {
            sourceSignal = nil
        } else {
            sourceSignal = try ScriptAbortSignal.require(parent, in: context)
        }
        if let window = try field("window") {
            guard case .null = window else { throw JSError.type("Invalid request window") }
        }

        let environment = settings()
        if let source {
            url = source.url
            blob = source.blob
        } else {
            let record = try Self.parse(address, base: environment.base())
            guard record.get(.username).isEmpty, record.get(.password).isEmpty else {
                throw JSError.type("Request URL contains credentials")
            }
            url = record.href
            blob = record.get(.protocol) == "blob:" ? environment.policy.blobURLs.resolve(record.href) : nil
        }
        if hasOptions {
            options.referrer = "about:client"
            options.referrerPolicy = policy.flatMap(ReferrerPolicy.init(rawValue:))
        }
        if let referrer {
            if referrer.isEmpty {
                options.referrer = ""
            } else {
                let record = try Self.parse(referrer, base: environment.base())
                if let origin = HTTPOrigin(environment.client), record.origin == origin.serialized {
                    options.referrer = record.href
                }
            }
        }
        if let method {
            guard let normalized = FetchMethod.normalized(method) else {
                throw JSError.type("Invalid method")
            }
            options.method = normalized
        }
        guard options.mode != "navigate",
            options.cache != "only-if-cached" || options.mode == "same-origin",
            options.mode != "no-cors" || ["GET", "HEAD", "POST"].contains(options.method)
        else { throw JSError.type("Invalid request mode") }
        self.options = options
        headers = try ScriptHeaders(
            fields ?? source?.headers.entries ?? [],
            guardKind: options.mode == "no-cors" ? .noCORS : .request
        )
        guard !["GET", "HEAD"].contains(options.method) || (body == nil && source?.bytes == nil) else {
            throw JSError.type("GET and HEAD requests cannot have a body")
        }
        if let body {
            bytes = try body.extract(in: context, headers: headers)
        } else {
            try source?.checkBody()
            bytes = source?.bytes
        }
        signal = try ScriptAbortSignal.dependent(on: sourceSignal, in: context, events: events)
        if body == nil, !cloning { _ = try source?.consume() }
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        streams: ScriptStreams.Readable,
        headers: JSObject,
        blobPrototype: JSObject,
        settings: @escaping () -> Settings
    ) {
        let make = {
            [weak context, weak events] (arguments: [JSValue], cloning: Bool) throws -> ScriptRequest in
            guard let context, let events else { throw JSError.host("Request realm closed") }
            return try ScriptRequest(
                arguments,
                in: context,
                events: events,
                streams: streams,
                settings: settings,
                cloning: cloning
            )
        }
        let interface = context.installHostInterface("Request", length: 1) { object, arguments in
            object.hostState = try make(arguments, false)
        }
        let prototype = interface.prototype
        interface.method("clone", length: 0) { [weak context, weak prototype] receiver, _ in
            guard let context, let prototype else { throw JSError.host("Request realm closed") }
            _ = try require(receiver)
            let copy = context.makeHostObject(prototype: prototype)
            copy.hostState = try make([receiver], true)
            return .object(copy)
        }
        interface.getter("url") { .string(try require($0).url) }
        interface.getter("method") { .string(try require($0).options.method) }
        interface.getter("mode") { .string(try require($0).options.mode) }
        interface.getter("credentials") { .string(try require($0).options.credentials.rawValue) }
        interface.getter("cache") { .string(try require($0).options.cache) }
        interface.getter("redirect") { .string(try require($0).options.redirect) }
        interface.getter("integrity") { .string(try require($0).options.integrity) }
        interface.getter("referrer") { .string(try require($0).options.referrer) }
        interface.getter("referrerPolicy") { .string(try require($0).options.referrerPolicy?.rawValue ?? "") }
        interface.getter("keepalive") { .boolean(try require($0).options.keepalive) }
        interface.getter("destination") {
            _ = try require($0)
            return .string("")
        }
        interface.getter("duplex") {
            _ = try require($0)
            return .string("half")
        }
        interface.getter("isHistoryNavigation") {
            _ = try require($0)
            return .boolean(false)
        }
        interface.getter("isReloadNavigation") {
            _ = try require($0)
            return .boolean(false)
        }
        interface.getter("signal") { try require($0).signal }
        interface.getter("body") { [weak context] receiver in
            guard let context else { throw JSError.host("Request realm closed") }
            let request = try require(receiver)
            guard let bytes = request.bytes else { return .null }
            if let readable = request.readable { return readable }
            let (readable, stream) = try streams.buffered(bytes, in: context)
            if request.used { try stream.consumeBufferedBody() }
            request.readable = readable
            request.stream = stream
            return readable
        }
        interface.getter("bodyUsed") { .boolean(try require($0).bodyUsed) }
        ScriptHeaders.installGetter(on: interface, prototype: headers, in: context) {
            try require($0).headers
        }
        ScriptBodyInit.installReaders(on: interface, in: context, blobPrototype: blobPrototype) {
            receiver,
            complete in
            let request = try require(receiver)
            try complete(.success(request.consume()), request.headers.get("content-type"))
        }
    }

    func start(
        _ promise: JSHostPromise,
        with fetches: ScriptFetches,
        in context: JSContext,
        settings: Settings,
        defaultPolicy: ReferrerPolicy?
    ) throws {
        let signal = try ScriptAbortSignal.require(signal, in: context)
        if signal.aborted { throw JSStoredError.thrown(signal.reason).error }
        if url.hasPrefix("blob:") {
            // Strip the fragment before Foundation can encode its delimiter
            // into the opaque path. The Request itself retains the fragment.
            guard options.method == "GET", options.integrity.isEmpty, let blob,
                let target = URL(string: String(url.prefix { $0 != "#" })),
                settings.policy.allowsResolvedBlobConnection(target),
                let response = blob.response(url: target, range: headers.get("range"))
            else { throw JSError.type("Failed to fetch") }
            let id = fetches.enqueueLocal(response, for: promise)
            try fetches.observeAbort(self.signal, for: id, in: context)
            return
        }
        guard let target = URL(string: url), target.isWebAddress, options.mode != "no-cors",
            options.redirect == "follow", options.integrity.isEmpty, !options.keepalive,
            options.cache == "default"
        else { throw JSError.type("Unsupported fetch options") }

        // The transport can send a UTF-8 text POST to the same origin.
        // Never silently turn other requests into a GET or change their content type.
        guard let method = FetchMethod(options.method, body: bytes) else {
            throw JSError.type("Unsupported fetch method")
        }
        guard bytes == nil || headers.get("content-type") == FetchHeader.textContentType else {
            throw JSError.type("Unsupported POST content type")
        }
        let client = settings.client
        let referrer: RequestReferrer?
        switch options.referrer {
        case "": referrer = RequestReferrer(client, policy: .noReferrer)
        case "about:client":
            referrer = (options.referrerPolicy ?? defaultPolicy).map { RequestReferrer(client, policy: $0) }
        default:
            guard let source = URL(string: options.referrer), let origin = HTTPOrigin(client),
                HTTPOrigin(source) == origin
            else { throw JSError.type("Invalid request referrer") }
            referrer = RequestReferrer(
                source,
                policy: options.referrerPolicy ?? defaultPolicy ?? .strictOriginWhenCrossOrigin
            )
        }
        let id = fetches.enqueue(
            .promise(promise),
            url: target,
            client: client,
            referrer: referrer,
            method: method,
            headers: headers.author,
            credentials: options.credentials,
            policy: settings.policy,
            sameOriginOnly: options.mode == "same-origin",
            context: context
        )
        try fetches.observeAbort(self.signal, for: id, in: context)
    }
}
