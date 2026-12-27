import Foundation
import JavaScript
import Networking

/// The Fetch request belongs to the realm. Only its validated transport fields
/// are passed to the network session, never script-visible wrapper properties.
final class ScriptRequest: JSReferenceHolder {
    struct Snapshot: Sendable {
        let url: String
        let method: String
        let headers: ScriptHeaders.Snapshot
    }

    typealias Settings = (client: URL, base: () -> URLRecord?, policy: ScriptPolicy)

    private struct Options {
        var method = "GET"
        var mode = "cors"
        var credentials = ScriptCredentials.sameOrigin
        var cache = FetchCacheMode.default
        var redirect = FetchRedirectMode.follow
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
    private var body: ScriptFetchBody?
    // The transport currently supports buffered uploads only.
    private var bytes: Data?

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(signal)
        body?.visitReferences(&graph)
    }

    static func parse(_ address: String, base: URLRecord?) throws -> URLRecord {
        guard let record = URLRecord.parse(address, base: base) else {
            throw JSError.type("Invalid request URL")
        }
        return record
    }

    static func require(_ receiver: JSValue) throws -> ScriptRequest {
        guard case .object(let object) = receiver, let request = object.hostState as? ScriptRequest else {
            throw JSError.type("Expected a Request")
        }
        return request
    }

    var requestURL: String { url }
    var requestMethod: String { options.method }
    var snapshot: Snapshot { Snapshot(url: url, method: options.method, headers: headers.snapshot) }

    private struct RequestInit {
        let input: JSValue
        let context: JSContext
        private(set) var isEmpty = true

        mutating func field(_ name: String) throws -> JSValue? {
            switch input {
            case .null, .undefined: return nil
            case .object: break
            default: throw JSError.type("Invalid request options")
            }
            let value = try context.property(name, of: input)
            if case .undefined = value { return nil }
            isEmpty = false
            return value
        }

        mutating func string(_ key: String, allowed: [String]? = nil) throws -> String? {
            guard let value = try field(key) else { return nil }
            let text = try context.string(value)
            if let allowed, !allowed.contains(text) { throw JSError.type("Invalid request " + key) }
            return text
        }
    }

    init(
        _ arguments: [JSValue],
        in context: JSContext,
        events: EventInterfaces,
        streams: ScriptStreams.Readable,
        settings: () throws -> Settings,
        cloning: Bool = false
    ) throws {
        guard let input = arguments.first else { throw JSError.type("Missing request URL") }
        let source = try? Self.require(input)
        let address = try source?.url ?? context.string(input)
        var options = source?.options ?? Options()
        var dictionary = RequestInit(input: arguments.dropFirst().first ?? .undefined, context: context)

        // Web IDL converts dictionary members in lexicographic order before
        // resolving URLs, extracting bytes or transferring the original body.
        let bodyValue = try dictionary.field("body") ?? .null
        let streaming = streams.contains(bodyValue)
        let body = try streaming ? nil : ScriptBodyInit(bodyValue, in: context)
        if let cache = try dictionary.string("cache") {
            guard let value = FetchCacheMode(rawValue: cache) else {
                throw JSError.type("Invalid cache mode")
            }
            options.cache = value
        }
        if let credentials = try dictionary.string("credentials") {
            guard let value = ScriptCredentials(rawValue: credentials) else {
                throw JSError.type("Invalid credentials")
            }
            options.credentials = value
        }
        let duplex = try dictionary.string("duplex", allowed: ["half"])
        let fields = try dictionary.field("headers").map { try ScriptHeaders.entries($0, in: context) }
        if let integrity = try dictionary.string("integrity") { options.integrity = integrity }
        if let keepalive = try dictionary.field("keepalive") { options.keepalive = keepalive.isTruthy }
        let method = try dictionary.string("method")
        if let method { try ScriptHeaders.validateByteString(method) }
        if let mode = try dictionary.string("mode", allowed: ["navigate", "cors", "same-origin", "no-cors"]) {
            options.mode = mode
        }
        _ = try dictionary.string("priority", allowed: ["auto", "high", "low"])
        if let redirect = try dictionary.string("redirect") {
            guard let value = FetchRedirectMode(rawValue: redirect) else {
                throw JSError.type("Invalid request redirect")
            }
            options.redirect = value
        }
        let referrer = try dictionary.string("referrer")
        let policy = try dictionary.string("referrerPolicy")
        if let policy, !policy.isEmpty, ReferrerPolicy(rawValue: policy) == nil {
            throw JSError.type("Invalid referrer policy")
        }
        let parent = try dictionary.field("signal") ?? source?.signal ?? .null
        let sourceSignal: ScriptAbortSignal.Parent?
        if case .null = parent {
            sourceSignal = nil
        } else {
            sourceSignal = try ScriptAbortSignal.Parent(parent, in: context)
        }
        if let window = try dictionary.field("window") {
            guard case .null = window else { throw JSError.type("Invalid request window") }
        }

        let environment = try settings()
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
        if !dictionary.isEmpty {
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
            options.cache != .onlyIfCached || options.mode == "same-origin",
            options.mode != "no-cors" || ["GET", "HEAD", "POST"].contains(options.method)
        else { throw JSError.type("Invalid request mode") }
        self.options = options
        headers = try ScriptHeaders(
            fields?.get() ?? source?.headers.entries ?? [],
            guardKind: options.mode == "no-cors" ? .noCORS : .request
        )
        guard !["GET", "HEAD"].contains(options.method) || (!streaming && body == nil && source?.body == nil)
        else {
            throw JSError.type("GET and HEAD requests cannot have a body")
        }
        signal = ScriptAbortSignal.dependent(on: sourceSignal.map { [$0] } ?? [], in: context, events: events)
        if streaming {
            guard duplex != nil, !options.keepalive, options.mode != "no-cors" else {
                throw JSError.type("Invalid streaming request options")
            }
            self.body = try ScriptFetchBody(bodyValue, using: streams)
        } else if let body {
            let data = try body.extract(in: context, headers: headers)
            bytes = data
            self.body = try ScriptFetchBody(streams.buffered(data, in: context))
        } else {
            if source?.body != nil, source?.bytes == nil, options.mode == "no-cors" {
                throw JSError.type("A streaming request requires CORS or same-origin mode")
            }
            bytes = source?.bytes
            self.body =
                try cloning ? source?.body?.clone(using: streams) : source?.body?.proxy(using: streams)
            if !cloning { source?.bytes = nil }
        }
    }

    private init(snapshot: Snapshot, in context: JSContext, events: EventInterfaces) {
        url = snapshot.url
        blob = nil
        var options = Options()
        options.method = snapshot.method
        self.options = options
        headers = ScriptHeaders(snapshot: snapshot.headers)
        signal = ScriptAbortSignal.dependent(on: [], in: context, events: events)
        body = nil
        bytes = nil
    }

    static func makeValue(
        for snapshot: Snapshot,
        prototype: JSObject,
        in context: JSContext,
        events: EventInterfaces
    ) -> JSValue {
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = ScriptRequest(snapshot: snapshot, in: context, events: events)
        return .object(object)
    }

    @discardableResult
    static func install(
        in context: JSContext,
        events: EventInterfaces,
        streams: @escaping () -> ScriptStreams.Readable,
        headers: JSObject,
        bodyPrototypes: ScriptBlob.Prototypes,
        settings: @escaping () -> Settings
    ) -> JSObject {
        let make = {
            [weak context, weak events] (arguments: [JSValue], cloning: Bool) throws -> ScriptRequest in
            guard let context, let events else { throw JSError.host("Request realm closed") }
            return try ScriptRequest(
                arguments,
                in: context,
                events: events,
                streams: streams(),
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
        interface.getter("cache") { .string(try require($0).options.cache.rawValue) }
        interface.getter("redirect") { .string(try require($0).options.redirect.rawValue) }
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
        interface.getter("body") { try require($0).body?.value ?? .null }
        interface.getter("bodyUsed") { .boolean(try require($0).body?.stream.disturbed ?? false) }
        ScriptHeaders.installGetter(on: interface, prototype: headers, in: context) {
            try require($0).headers
        }
        ScriptBodyInit.installReaders(on: interface, in: context, bodyPrototypes: bodyPrototypes) {
            receiver,
            complete in
            let request = try require(receiver)
            let headers = request.headers
            guard let body = request.body else {
                return try complete(.success(Data()), headers.get("content-type"))
            }
            try body.consume { try complete($0, headers.get("content-type")) }
            request.bytes = nil
        }
        return prototype
    }

    func start(
        _ promise: JSHostPromise,
        with fetches: ScriptFetches,
        in context: JSContext,
        settings: Settings,
        defaultPolicy: ReferrerPolicy?,
        owner: WindowFetchClient? = nil
    ) throws {
        let signal = try ScriptAbortSignal.require(signal, in: context)
        if signal.aborted { throw JSStoredError.thrown(signal.reason).error }
        let isBlob = url.hasPrefix("blob:")
        if isBlob || url.hasPrefix("data:") {
            // Strip the fragment before Foundation can encode its delimiter
            // into the opaque path. The Request itself retains the fragment.
            guard !isBlob || (options.method == "GET" && blob != nil),
                let target = URL(string: String(url.prefix { $0 != "#" }))
            else { throw JSError.type("Failed to fetch") }
            try validateLocalConnection(
                target,
                resolvedBlob: isBlob,
                fetches: fetches,
                in: context,
                settings: settings
            )
            let response: Response?
            if isBlob {
                response = blob?.response(url: target, range: headers.get("range"))
            } else {
                response = try? dataURLResponse(target)
            }
            guard let response else { throw JSError.type("Failed to fetch") }
            if !options.integrity.isEmpty {
                let targetForIntegrity =
                    isBlob
                    ? Response(
                        data: response.data,
                        url: settings.client,
                        status: response.status,
                        mimeType: response.mimeType
                    )
                    : response
                do {
                    try targetForIntegrity.verifyScriptIntegrity(options.integrity, from: settings.client)
                } catch {
                    throw JSError.type("Failed to fetch")
                }
            }
            let id = fetches.enqueueLocal(
                response,
                for: .promise(promise, owner),
                client: settings.client,
                initiatorType: "fetch"
            )
            try fetches.observeAbort(self.signal, for: id, in: context)
            return
        }
        guard let target = URL(string: url), target.isWebAddress,
            let fetchMode = ScriptFetchMode(rawValue: options.mode)
        else { throw JSError.type("Unsupported fetch options") }

        // Only buffered uploads can be replayed across redirects by this transport.
        guard body == nil || bytes != nil else { throw JSError.type("Unsupported streaming upload") }
        guard let method = FetchMethod(options.method, body: bytes) else {
            throw JSError.type("Unsupported fetch method")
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
        let keepaliveLease: ScriptFetches.KeepaliveLease?
        if options.keepalive {
            guard let lease = fetches.reserveKeepalive(byteCount: bytes?.count ?? 0) else {
                throw JSError.type("Keepalive request body exceeds quota")
            }
            keepaliveLease = lease
        } else {
            keepaliveLease = nil
        }
        let id = fetches.enqueue(
            .promise(promise, owner),
            url: target,
            client: client,
            referrer: referrer,
            method: method,
            headers: headers.author,
            cacheMode: options.cache,
            credentials: options.credentials,
            policy: settings.policy,
            fetchMode: fetchMode,
            redirectMode: options.redirect,
            integrity: options.integrity,
            keepaliveLease: keepaliveLease,
            initiatorType: "fetch",
            context: context
        )
        try fetches.observeAbort(self.signal, for: id, in: context)
    }

    private func validateLocalConnection(
        _ target: URL,
        resolvedBlob: Bool,
        fetches: ScriptFetches,
        in context: JSContext,
        settings: Settings
    ) throws {
        let allowed =
            resolvedBlob
            ? settings.policy.allowsResolvedBlobConnection(target)
            : settings.policy.connectionPolicy(sameOriginOnly: false).allows(target)
        guard allowed else {
            if let violation = settings.policy.violatedConnectionPolicy(
                for: target,
                resolvedBlob: resolvedBlob
            ) {
                let position = PageConsole.position(in: context)
                fetches.reporting?.recordCSPViolation(
                    documentURL: settings.client.absoluteString,
                    referrer: nil,
                    blockedURL: target.absoluteString,
                    effectiveDirective: violation.effectiveDirective,
                    originalPolicy: violation.originalPolicy,
                    sourceFile: position?.address,
                    disposition: "enforce",
                    statusCode: 0,
                    lineNumber: position?.line,
                    columnNumber: position?.column
                )
            }
            throw JSError.type("Failed to fetch")
        }
    }

}
