import Foundation
import JavaScript
import Networking
import Synchronization

/// Request URLs identify external modules. A response's final URL instead
/// provides the base for its import specifiers and `import.meta.url`.
final class DocumentModuleLoader {
    private struct Reply: Sendable {
        let request: ModuleMap.Request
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

    private let map: ModuleMap
    private let referrerPolicy: () -> ReferrerPolicy
    private var nextInlineIdentity = 0
    private var dynamicImports: [(promise: JSHostPromise, graph: ModuleMap.Graph)] = []
    private let inbox = Inbox()
    private var active: Task<Void, Never>?
    var resources: Resources?

    init(context: JSContext, referrerPolicy: @escaping () -> ReferrerPolicy) {
        map = ModuleMap(context: context)
        self.referrerPolicy = referrerPolicy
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
            let request = map.pendingFetch(in: graph)
        else { return }
        active = Task { [inbox] in
            var budget = resources
            let result: Result<Response, Error>
            do {
                result = .success(try await budget.module(request, policy: policy))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            let reply = Reply(request: request, response: result, resources: budget, ready: now())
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
                try map.register(reply.response, for: reply.request)
            }
            if try map.nextRequest(in: graph) != nil {
                completed = false
                return true
            }
            try map.moduleGraph().evaluate(graph.entry, resolving: request.promise)
        } catch {
            let reason: JSError
            switch error {
            case let diagnostic as JSSyntaxDiagnostic: reason = .syntax(diagnostic.message)
            case let failure as JSError: reason = failure
            default: reason = .type("Failed to fetch module")
            }
            try map.context.reject(request.promise, because: reason)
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
        let graph = try map.graph(for: request, policy: referrerPolicy())
        let promise = try map.context.makePromise()
        dynamicImports.append((promise, graph))
        return promise.value
    }

    func prepareInline(
        _ source: String,
        at base: URL,
        sourceStart: (line: Int, column: Int)? = nil,
        credentials: ScriptCredentials,
        policy: ScriptPolicy
    ) throws -> String {
        guard policy.allowsInlineScript else { throw BrowserSessionError.policyRejected }
        defer { nextInlineIdentity += 1 }
        let identity = "inline-module:\(nextInlineIdentity)"
        try map.register(
            source,
            identity: identity,
            base: base,
            sourceStart: sourceStart.map {
                JSSourcePosition(address: base.absoluteString, line: $0.line, column: $0.column)
            },
            credentials: credentials,
            policy: policy.referrerPolicy
        )
        return identity
    }

    func prepareExternal(
        _ source: String,
        relativeTo base: URL,
        integrity: String,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws -> String {
        guard !source.isEmpty, let url = URL(string: source, relativeTo: base)?.absoluteURL else {
            throw URLError(.badURL)
        }
        try await prepareDependencies(
            of: url.absoluteString,
            integrity: integrity,
            credentials: credentials,
            policy: policy,
            resources: &resources
        )
        return url.absoluteString
    }

    func prepareDependencies(
        of identity: String,
        integrity: String = "",
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws {
        let parent = ModuleMap.Referrer(
            base: resources.base,
            credentials: credentials,
            policy: policy.referrerPolicy
        )
        let graph = ModuleMap.Graph(identity, from: parent)
        while let request = try map.nextRequest(in: graph) {
            let result: Result<Response, Error>
            do {
                result = .success(try await resources.module(request, policy: policy))
            } catch {
                try Task.checkCancellation()
                result = .failure(error)
            }
            // Only the external entry inherits the element's integrity metadata.
            if request.url.absoluteString == graph.entry, case .success(let response) = result {
                try response.verifyScriptIntegrity(integrity, from: resources.base)
            }
            try map.register(result, for: request)
        }
    }

    func evaluate(_ entry: String) throws {
        try map.moduleGraph().evaluate(entry)
    }
}
