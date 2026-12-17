import Dispatch
import Foundation
import JavaScript
import Networking
import Synchronization

struct WorkerOptions: Sendable {
    let name: String
    let module: Bool
    let credentials: ScriptCredentials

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
    let owner: URL
    let options: WorkerOptions
    let policy: ScriptPolicy
    let loader: WorkerScriptLoader?

    func load(session: BrowserSession, imports: WorkerScriptFetch) async throws -> WorkerScript {
        let response: Response
        let boundary = policy.workerEntryPolicy
        if let loader {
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
                from: owner,
                credentials: options.credentials,
                referrer: RequestReferrer(owner, policy: policy.referrerPolicy),
                requestPolicy: boundary,
                inspector: policy.network?.source(.script, from: owner, policy: "Worker policy")
            )
        }
        guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
        var policy = ScriptPolicy(
            documentURL: response.url,
            headerValues: response.headerValues(for: "Content-Security-Policy"),
            embedderPolicy: response.headerValues(for: "Cross-Origin-Embedder-Policy").first
        )
        policy.network = self.policy.network
        if let referrerPolicy = response.referrerPolicy { policy.referrerPolicy = referrerPolicy }
        return WorkerScript(
            identity: url.absoluteString,
            base: response.url,
            source: String(decoding: response.data, as: UTF8.self),
            options: options,
            session: session,
            policy: policy,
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
        var requests = 95  // The entry consumes the first of 96 requests.
        var bytes = 32 * 1024 * 1024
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

    /// Synchronous imports and asynchronous graph fetches share one budget.
    func fetch(_ operation: @Sendable () async throws -> Response) async throws -> Response {
        try state.withLock { state in
            guard !state.cancelled else { throw CancellationError() }
            guard state.requests > 0, state.bytes > 0 else { throw BrowserSessionError.responseTooLarge }
            state.requests -= 1
        }
        let response = try await operation()
        try state.withLock { state in
            guard !state.cancelled else { throw CancellationError() }
            state.bytes -= response.data.count
            guard state.bytes >= 0 else { throw BrowserSessionError.responseTooLarge }
        }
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
        guard ready.wait(timeout: .now() + 30) == .success else {
            cancel()
            throw URLError(.timedOut)
        }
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
    let imports: WorkerScriptFetch

    func execute(
        in map: ModuleMap,
        mute: @escaping (String) -> Void,
        report: @escaping (JSValue) -> Void
    ) throws -> JSValue {
        let context = map.context
        installLocation(in: context)
        context.globalObject.defineAccessor("name") { [name = options.name] in .string(name) }
        context.setHostFunction("importScripts") { [weak context] arguments in
            guard let context else { throw JSError.host("Worker is closed") }
            let paths = try arguments.map(context.string)
            guard !options.module else {
                throw JSError.type("Cannot import classic scripts into a module worker")
            }
            let urls = try paths.map { path in
                guard path.utf8.count <= 65_536, let url = URL(string: path, relativeTo: base)?.absoluteURL
                else {
                    throw JSHostException("SyntaxError", "Invalid script URL")
                }
                return url
            }
            for url in urls {
                let response: Response
                do {
                    response = try imports.load {
                        try await fetch(
                            url,
                            kind: .classic(.noCORS),
                            from: base,
                            referrerPolicy: policy.referrerPolicy
                        )
                    }
                } catch {
                    throw JSHostException("NetworkError", "Cannot load imported script")
                }
                let opaque = response.crossedOrigin || !matchesCSPOrigin(response.url, base)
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
            credentials: options.credentials,
            policy: policy.referrerPolicy
        )
        try map.loadDependencies(of: identity) { url, parent in
            try imports.load { try await fetchModule(url, from: parent) }
        }
        let graph = try map.moduleGraph()
        try graph.link(identity)
        return try context.reportingExceptions(to: report) { try graph.evaluateScript(identity) }
    }

    private func installLocation(in context: JSContext) {
        let location = context.makeHostObject(prototype: context.installHostInterface("WorkerLocation"))
        let url = base
        let origin = HTTPOrigin(url)
        let path = url.path(percentEncoded: true)
        let fields = [
            "href": url.absoluteString,
            "origin": origin?.serialized ?? "null",
            "protocol": (url.scheme ?? "") + ":",
            "host": origin?.host ?? "",
            "hostname": origin?.hostname ?? "",
            "port": origin?.port.map(String.init) ?? "",
            "pathname": path.isEmpty ? "/" : path,
            "search": url.query(percentEncoded: true).map { $0.isEmpty ? "" : "?" + $0 } ?? "",
            "hash": url.fragment(percentEncoded: true).map { $0.isEmpty ? "" : "#" + $0 } ?? "",
        ]
        for (key, value) in fields { location.defineAccessor(key) { .string(value) } }
        location.defineHostFunction("toString") { _ in .string(url.absoluteString) }
        context.globalObject.defineAccessor("location") { .object(location) }
        context.globalObject.defineAccessor("origin") { .string(origin?.serialized ?? "null") }
    }

    func fetchModule(_ url: URL, from referrer: ModuleMap.Referrer) async throws -> Response {
        try await fetch(
            url,
            kind: .module(referrer.credentials),
            from: referrer.base,
            referrerPolicy: referrer.policy
        )
    }

    private func fetch(_ url: URL, kind: ScriptKind, from parent: URL, referrerPolicy: ReferrerPolicy)
        async throws -> Response
    {
        let credentials: ScriptCredentials? = if case .module(let mode) = kind { mode } else { nil }
        let response = try await imports.fetch {
            try await session.fetchScriptResource(
                url,
                from: base,
                credentials: credentials ?? .sameOrigin,
                referrer: RequestReferrer(parent, policy: referrerPolicy),
                requestPolicy: policy.externalScriptRequestPolicy(for: kind),
                opaqueImport: credentials == nil,
                inspector: policy.network?.source(.script, from: parent, policy: "Script policy")
            )
        }
        guard (200..<300).contains(response.status),
            ScriptPolicy.javaScriptTypes.contains(response.mimeType ?? "")
        else {
            throw URLError(.badServerResponse)
        }
        return response
    }
}
