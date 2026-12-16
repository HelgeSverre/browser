import Foundation
import JavaScript
import Networking
import Synchronization

/// Request URLs identify external modules. A response's final URL instead
/// provides the base for its import specifiers and `import.meta.url`.
final class DocumentModuleLoader {
    private struct Referrer {
        let base: URL
        let credentials: ScriptCredentials
    }

    /// Resume the same depth-first walk after each static or dynamic fetch.
    private final class Graph {
        let entry: String
        let credentials: ScriptCredentials
        var pending: [String]
        var visited: Set<String> = []

        init(_ entry: String, credentials: ScriptCredentials) {
            self.entry = entry
            self.credentials = credentials
            pending = [entry]
        }
    }

    private struct Reply: Sendable {
        let url: URL
        let response: Result<Response, Error>
        let resources: Resources
        let ready: ContinuousClock.Instant
    }

    private final class Inbox: Sendable {
        struct State {
            var reply: Reply?
            var wake: AsyncStream<Void>.Continuation?
        }
        let state = Mutex(State())
    }

    let context: JSContext
    private var failures: [String: Error] = [:]
    private var records: [String: JSModuleRecord] = [:]
    private var referrers: [String: Referrer] = [:]
    private var nextInlineIdentity = 0
    private var dynamicImports: [(promise: JSHostPromise, graph: Graph)] = []
    private let inbox = Inbox()
    private var active: Task<Void, Never>?
    var resources: Resources?

    init(context: JSContext) {
        self.context = context
        context.setDynamicImportHandler { [weak self] request in
            guard let self else { throw JSError.type("Document module loader is closed") }
            return try self.enqueueDynamicImport(request)
        }
    }

    var hasPendingDynamicImport: Bool { !dynamicImports.isEmpty }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        if hasPendingDynamicImport { inbox.state.withLock { $0.wake = wake } }
    }

    func nextDeadline(now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard hasPendingDynamicImport, resources != nil else { return nil }
        return active == nil ? now : inbox.state.withLock { $0.reply?.ready }
    }

    /// Only the network request crosses executors. One graph at a time owns
    /// the remaining document budget and populates the shared module map.
    func startPending(policy: ScriptPolicy, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        guard active == nil, let graph = dynamicImports.first?.graph, let resources,
            let identity = graph.pending.last, records[identity] == nil, failures[identity] == nil,
            let url = URL(string: identity)
        else { return }
        let credentials = graph.credentials
        active = Task { [inbox] in
            var budget = resources
            let result: Result<Response, Error>
            do {
                result = .success(try await budget.module(url, credentials: credentials, policy: policy))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            let reply = Reply(url: url, response: result, resources: budget, ready: now())
            let wake = inbox.state.withLock {
                $0.reply = reply
                return $0.wake
            }
            wake?.yield()
        }
    }

    func deliver(before timer: ContinuousClock.Instant?, now: ContinuousClock.Instant) throws -> Bool {
        guard let request = dynamicImports.first, let ready = nextDeadline(now: now) else { return false }
        if let timer, timer < ready { return false }
        let graph = request.graph
        var completed = true
        defer { if completed { dynamicImports.removeFirst() } }
        do {
            if let reply = inbox.state.withLock({ state in
                defer { state.reply = nil }
                return state.reply
            }) {
                active = nil
                resources = reply.resources
                try register(reply.response, at: reply.url, credentials: graph.credentials)
            }
            if try nextRequest(in: graph) != nil {
                completed = false
                return true
            }
            try moduleGraph().evaluate(graph.entry, resolving: request.promise)
        } catch {
            let reason: JSError
            switch error {
            case let diagnostic as JSSyntaxDiagnostic: reason = .syntax(diagnostic.message)
            case let failure as JSError: reason = failure
            default: reason = .type("Failed to fetch module")
            }
            try context.reject(request.promise, because: reason)
        }
        return true
    }

    func cancelDynamicImports() {
        active?.cancel()
        active = nil
        resources = nil
        inbox.state.withLock { $0 = Inbox.State() }
        dynamicImports.removeAll()
    }

    private func enqueueDynamicImport(_ request: JSDynamicImportRequest) throws -> JSValue {
        let referrer: Referrer
        switch request.referrer {
        case .script(let name):
            guard let name, let base = URL(string: name) else {
                throw JSError.type("Dynamic import has no source URL")
            }
            referrer = Referrer(base: base, credentials: .sameOrigin)
        case .module(let identity):
            guard let identity, let source = referrers[identity] else {
                throw JSError.type("Dynamic import has no referring module")
            }
            referrer = source
        }
        let url = try resolveModuleSpecifier(request.specifier, relativeTo: referrer.base)
        let promise = try context.makePromise()
        dynamicImports.append((promise, Graph(url.absoluteString, credentials: referrer.credentials)))
        return promise.value
    }

    func prepareInline(
        _ source: String,
        at base: URL,
        credentials: ScriptCredentials,
        policy: ScriptPolicy
    ) throws -> String {
        guard policy.allowsInlineScript else { throw BrowserSessionError.policyRejected }
        defer { nextInlineIdentity += 1 }
        let identity = "inline-module:\(nextInlineIdentity)"
        try register(source, identity: identity, base: base, credentials: credentials)
        return identity
    }

    func prepareExternal(
        _ source: String,
        relativeTo base: URL,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws -> String {
        guard !source.isEmpty, let url = URL(string: source, relativeTo: base)?.absoluteURL else {
            throw URLError(.badURL)
        }
        try await prepareDependencies(
            of: url.absoluteString,
            credentials: credentials,
            policy: policy,
            resources: &resources
        )
        return url.absoluteString
    }

    func prepareDependencies(
        of identity: String,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws {
        let graph = Graph(identity, credentials: credentials)
        while let url = try nextRequest(in: graph) {
            let result: Result<Response, Error>
            do {
                result = .success(try await resources.module(url, credentials: credentials, policy: policy))
            } catch {
                try Task.checkCancellation()
                result = .failure(error)
            }
            try register(result, at: url, credentials: credentials)
        }
    }

    private func nextRequest(in graph: Graph) throws -> URL? {
        while let identity = graph.pending.last {
            if let failure = failures[identity] { throw failure }
            guard let record = records[identity], let referrer = referrers[identity] else {
                guard let url = URL(string: identity) else { throw URLError(.badURL) }
                return url
            }
            graph.pending.removeLast()
            guard graph.visited.insert(identity).inserted else { continue }
            for specifier in record.requestedSpecifiers.reversed() {
                let url = try resolveModuleSpecifier(specifier, relativeTo: referrer.base)
                graph.pending.append(url.absoluteString)
            }
        }
        return nil
    }

    func evaluate(_ entry: String) throws {
        try moduleGraph().evaluate(entry)
    }

    private func moduleGraph() throws -> JSModuleGraph {
        try context.makeModuleGraph(records: records) { [referrers] identity, specifier in
            guard let source = referrers[identity] else {
                throw JSError.reference("module record is unavailable")
            }
            return try resolveModuleSpecifier(specifier, relativeTo: source.base).absoluteString
        }
    }

    private func register(
        _ result: Result<Response, Error>,
        at url: URL,
        credentials: ScriptCredentials
    ) throws {
        do {
            let response = try result.get()
            try register(
                String(decoding: response.data, as: UTF8.self),
                identity: url.absoluteString,
                base: response.url,
                credentials: credentials
            )
        } catch {
            failures[url.absoluteString] = error
            throw error
        }
    }

    private func register(
        _ source: String,
        identity: String,
        base: URL,
        credentials: ScriptCredentials
    ) throws {
        records[identity] = try context.parseModule(
            source,
            sourceName: identity,
            importMeta: moduleMetadata(base: base)
        )
        referrers[identity] = Referrer(base: base, credentials: credentials)
    }
}
