import Dispatch
import Foundation
import JavaScript
import Networking
import Synchronization

struct WorkerOptions: Sendable, Equatable {
    let name: String
    let module: Bool
    let credentials: ScriptCredentials

    init(name: String, module: Bool, credentials: ScriptCredentials) {
        self.name = name
        self.module = module
        self.credentials = credentials
    }

    init(shared value: JSValue?, in context: JSContext) throws {
        switch value {
        case nil, .null, .undefined:
            self.init(name: "", module: false, credentials: .sameOrigin)
        case .object:
            try self.init(value, in: context)
        default:
            self.init(name: try context.string(value!), module: false, credentials: .sameOrigin)
        }
    }

    init(_ value: JSValue?, in context: JSContext) throws {
        func member(_ key: String, default fallback: String) throws -> String {
            switch value {
            case nil, .null, .undefined: return fallback
            case .object(let object):
                let field = try context.property(key, of: .object(object))
                if case .undefined = field { return fallback }
                return try context.string(field)
            default: throw JSError.type("Invalid worker options")
            }
        }
        guard let mode = try ScriptCredentials(rawValue: member("credentials", default: "same-origin")) else {
            throw JSError.type("Invalid worker credentials")
        }
        name = try member("name", default: "")
        switch try member("type", default: "classic") {
        case "classic": module = false
        case "module": module = true
        default: throw JSError.type("Invalid worker type")
        }
        credentials = module ? mode : .sameOrigin
    }
}

struct WorkerRequest: Sendable {
    let url: URL
    private let identity: String
    private let blob: BlobURLStore.Blob?
    let owner: URL
    let client: URL
    let options: WorkerOptions
    let policy: ScriptPolicy
    let loader: WorkerScriptLoader?

    init(
        url record: URLRecord,
        owner: URL,
        client: URL,
        options: WorkerOptions,
        policy: ScriptPolicy,
        loader: WorkerScriptLoader?
    ) throws {
        identity = record.href
        // Parsing captures the blob synchronously, before the owner can revoke
        // the URL. Foundation would encode a fragment into an opaque path.
        let local = record.get(.protocol) == "blob:"
        guard let url = URL(string: local ? String(record.href.prefix { $0 != "#" }) : record.href)
        else { throw JSHostException("SyntaxError", "Invalid worker URL") }
        self.url = url
        blob = local ? policy.blobURLs.resolve(record.href) : nil
        self.owner = owner
        self.client = client
        self.options = options
        self.policy = policy
        self.loader = loader
    }

    func load(session: BrowserSession, imports: WorkerScriptFetch) async throws -> WorkerScript {
        let response: Response
        let boundary = policy.workerEntryPolicy
        // Client Hints Infrastructure §5 excludes the entry script. Permissions
        // Policy §9.15 also excludes requests made from the worker global.
        let network = policy.network?.snapshot()
        network?.clientHints.isWorkerRequest = true
        if url.scheme == "blob" {
            guard let local = blob?.response(url: url, range: nil),
                policy.allowsResolvedBlobWorker(local, options: options)
            else { throw BrowserSessionError.policyRejected }
            response = local
        } else if let loader {
            guard boundary.allows(url) else { throw BrowserSessionError.policyRejected }
            response = Response(
                data: Data(try await loader(url).utf8),
                url: url,
                status: 200,
                mimeType: "text/javascript"
            )
            guard boundary.allows(response) else { throw BrowserSessionError.policyRejected }
        } else {
            response = try await session.fetchScriptResource(
                url,
                from: client,
                credentials: options.credentials,
                referrer: RequestReferrer(owner, policy: policy.referrerPolicy),
                requestPolicy: boundary,
                destination: .worker,
                inspector: network?.source(.script, from: owner, policy: "Worker policy"),
                clientHints: network?.clientHints
            )
        }
        guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
        // Local-scheme workers inherit the creator's policy container.
        var policy =
            blob != nil
            ? self.policy
            : ScriptPolicy(
                documentURL: response.url,
                headerValues: response.headerValues(for: "Content-Security-Policy"),
                embedderPolicy: response.headerValues(for: "Cross-Origin-Embedder-Policy").first,
                ancestorURLs: self.policy.ancestorURLs
            )
        policy.network = network
        policy.opaqueOrigin = self.policy.opaqueOrigin
        policy.blobURLs = self.policy.blobURLs.peer()
        if let referrerPolicy = response.referrerPolicy { policy.referrerPolicy = referrerPolicy }
        return WorkerScript(
            identity: identity,
            base: response.url,
            source: String(decoding: response.data, as: UTF8.self),
            options: options,
            session: session,
            policy: policy,
            loader: loader,
            imports: imports
        )
    }
}

/// Only a worker's dedicated dispatch queue can wait here. Cancellation from
/// the owner interrupts a pending network request even inside importScripts.
final class WorkerScriptFetch: Sendable {
    private struct State {
        var cancelled = false
        var task: Task<Void, Never>?
        var result: Result<Response, Error>?
    }

    private let state = Mutex(State())
    private let ready = DispatchSemaphore(value: 0)

    func cancel() {
        let task = state.withLock { state in
            state.cancelled = true
            return state.task
        }
        task?.cancel()
        ready.signal()
    }

    func fetch(_ operation: @Sendable () async throws -> Response) async throws -> Response {
        guard !state.withLock({ $0.cancelled }) else { throw CancellationError() }
        let response = try await operation()
        guard !state.withLock({ $0.cancelled }) else { throw CancellationError() }
        return response
    }

    func load(_ operation: @escaping @Sendable () async throws -> Response) throws -> Response {
        try state.withLock { state in
            guard !state.cancelled else { throw CancellationError() }
            state.task = Task { [self] in
                defer { ready.signal() }
                do {
                    let response = try await operation()
                    self.state.withLock { $0.result = .success(response) }
                } catch {
                    self.state.withLock { $0.result = .failure(error) }
                }
            }
        }
        ready.wait()
        return try state.withLock { state in
            state.task = nil
            guard !state.cancelled else { throw CancellationError() }
            defer { state.result = nil }
            guard let response = try state.result?.get() else { throw CancellationError() }
            return response
        }
    }
}

struct WorkerScript: Sendable {
    let identity: String
    let base: URL
    let source: String
    let options: WorkerOptions
    let session: BrowserSession
    let policy: ScriptPolicy
    let loader: WorkerScriptLoader?
    let imports: WorkerScriptFetch

    /// Keep the opaque script base for relative resolution. Only a resolved
    /// entry with an HTTP(S) creator can supply a network client origin.
    var client: URL {
        guard base.scheme == "blob", let origin = URLRecord.parse(identity)?.origin,
            let url = URL(string: origin), HTTPOrigin(url) != nil
        else { return base }
        return url
    }

    func execute(
        in map: ModuleMap,
        mute: @escaping (String) -> Void,
        report: @escaping (JSValue) -> Void
    ) throws -> JSValue {
        let context = map.context
        installLocation(in: context)
        installReplaceable("name", value: options.name, in: context)
        context.setHostFunction("importScripts") { [weak context] arguments in
            guard let context else { throw JSError.host("Worker is closed") }
            let paths = try arguments.map(context.string)
            guard !options.module else {
                throw JSError.type("Cannot import classic scripts into a module worker")
            }
            // Resolve the full list before execution. An earlier imported
            // script may revoke the URL of a later one.
            let urls = try paths.map { path in
                guard let url = URLRecord.resolve(path, relativeTo: base)
                else {
                    throw JSHostException("SyntaxError", "Invalid script URL")
                }
                return (url, url.scheme == "blob" ? policy.blobURLs.resolve(url.absoluteString) : nil)
            }
            for (url, blob) in urls {
                let response: Response
                do {
                    response = try imports.load {
                        try await fetch(
                            url,
                            blob: blob,
                            kind: .classic(.noCORS),
                            from: base,
                            referrerPolicy: policy.referrerPolicy
                        )
                    }
                } catch {
                    throw JSHostException("NetworkError", "Cannot load imported script")
                }
                let opaque =
                    blob == nil && (response.crossedOrigin || !matchesCSPOrigin(response.url, client))
                if opaque { mute(response.url.absoluteString) }
                do {
                    try context.evaluateNestedScript(
                        String(decoding: response.data, as: UTF8.self),
                        sourceName: response.url.absoluteString
                    )
                } catch  where opaque {
                    throw JSHostException("NetworkError", "Cannot execute imported script")
                }
            }
            return .undefined
        }
        guard options.module else {
            return try context.reportingExceptions(to: report) {
                try context.evaluate(source, sourceName: base.absoluteString)
            }
        }
        try map.register(
            source,
            identity: identity,
            base: base,
            sourceStart: .init(address: base.absoluteString),
            credentials: options.credentials,
            policy: policy.referrerPolicy,
            options: .default
        )
        try map.loadDependencies(of: identity) { request in
            try imports.load { try await fetchModule(request) }
        }
        let graph = try map.moduleGraph()
        try graph.link(identity)
        return try context.reportingExceptions(to: report) {
            try graph.evaluateScript(identity)
            return .undefined
        }
    }

    private func installLocation(in context: JSContext) {
        let location = context.makeHostObject(prototype: context.installHostInterface("WorkerLocation"))
        let address = base.scheme == "blob" ? identity : base.absoluteString
        guard let record = URLRecord.parse(address) else { return }
        for field in URLRecord.Component.allCases where field != .username && field != .password {
            let value = record.get(field)
            location.defineAccessor(field.rawValue) { .string(value) }
        }
        let origin = record.origin
        location.defineAccessor("origin") { .string(origin) }
        location.defineHostFunction("toString") { _ in .string(record.href) }
        context.globalObject.defineAccessor("location") { .object(location) }
        installReplaceable("origin", value: origin, in: context)
    }

    /// [Replaceable] shadows only the global property. The worker's identity
    /// and network permissions stay bound to its script.
    private func installReplaceable(_ name: String, value: String, in context: JSContext) {
        context.globalObject.defineAccessor(
            name,
            getter: { .string(value) },
            setter: { [weak context] replacement in context?.setGlobal(name, value: replacement) }
        )
    }

    func fetchModule(_ request: ModuleMap.Request) async throws -> Response {
        let url = request.url
        let referrer = request.referrer
        return try await fetch(
            url,
            blob: url.scheme == "blob" ? policy.blobURLs.resolve(url.absoluteString) : nil,
            kind: .module(referrer.credentials),
            moduleType: request.type,
            from: referrer.base,
            referrerPolicy: referrer.policy
        )
    }

    private func fetch(
        _ url: URL,
        blob: BlobURLStore.Blob?,
        kind: ScriptKind,
        moduleType: JSModuleType = .javaScript,
        from parent: URL,
        referrerPolicy: ReferrerPolicy
    )
        async throws -> Response
    {
        let credentials: ScriptCredentials? = if case .module(let mode) = kind { mode } else { nil }
        let response = try await imports.fetch {
            if url.scheme == "blob" {
                guard let response = blob?.response(url: url, range: nil),
                    policy.allowsResolvedBlobScript(response, options: .default, moduleType: moduleType)
                else { throw BrowserSessionError.policyRejected }
                return response
            }
            return try await session.fetchScriptResource(
                url,
                from: client,
                credentials: credentials ?? .sameOrigin,
                referrer: RequestReferrer(parent, policy: referrerPolicy),
                requestPolicy: policy.externalScriptRequestPolicy(
                    for: kind,
                    options: .default,
                    moduleType: moduleType
                ),
                opaqueImport: credentials == nil,
                destination: .script,
                inspector: policy.network?.source(.script, from: parent, policy: "Script policy"),
                clientHints: policy.network?.clientHints
            )
        }
        guard (200..<300).contains(response.status),
            moduleType.accepts(response)
        else {
            throw URLError(.badServerResponse)
        }
        return response
    }
}
