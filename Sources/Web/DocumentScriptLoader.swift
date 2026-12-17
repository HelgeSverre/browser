import DOM
import Foundation
import JavaScript
import Networking

/// One network inbox for script-created resources and dynamic imports. Only request
/// snapshots cross executors. Nodes, promises and execution stay in the realm.
final class DocumentScriptLoader {
    private struct Pending {
        let id: ObjectIdentifier
        let fetch: @Sendable (Resources) async throws -> Response
    }

    private struct Reply: Sendable {
        let id: ObjectIdentifier
        let module: ModuleMap.Request?
        let response: Result<Response, Error>
    }

    private let map: ModuleMap
    private let referrerPolicy: () -> ReferrerPolicy
    private var nextInlineIdentity = 0
    private var dynamicImports: [(promise: JSHostPromise, graph: ModuleMap.Graph)] = []
    private var importReady: ContinuousClock.Instant?
    private var inbox = DocumentInbox<Reply>()
    private var active: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var elements: [ObjectIdentifier: Node] = [:]
    private var pending: [Pending] = []
    private var ordered: [ObjectIdentifier] = []
    private var waiting: [ObjectIdentifier: DocumentInbox<Reply>.Entry] = [:]
    var resources: Resources?

    init(context: JSContext, referrerPolicy: @escaping () -> ReferrerPolicy) {
        map = ModuleMap(context: context)
        self.referrerPolicy = referrerPolicy
        context.setDynamicImportHandler { [weak self] request in
            guard let self else { throw JSError.type("Document module loader is closed") }
            return try self.enqueueDynamicImport(request)
        }
    }

    func enqueue(_ script: DocumentScript, element: Node, address: String, base: URL, policy: ScriptPolicy) {
        let id = ObjectIdentifier(element)
        elements[id] = element
        pending.append(
            Pending(id: id) { resources in
                var client = resources
                client.base = base
                return try await client.script(address, script: script, policy: policy)
            }
        )
        if !element.forceAsync && element["async"] == nil { ordered.append(id) }
    }

    func enqueueStyleSheet(_ node: Node, fetch: @escaping @Sendable (Resources) async throws -> Response) {
        let id = ObjectIdentifier(node)
        elements[id] = node
        pending.append(Pending(id: id, fetch: fetch))
    }

    func cancelStyleSheet(_ id: ObjectIdentifier) {
        guard elements.removeValue(forKey: id) != nil else { return }
        pending.removeAll { $0.id == id }
        active.removeValue(forKey: id)?.cancel()
        // The producer checks cancellation under this same lock before publishing.
        inbox.removeAll { $0.id == id }
    }

    var delaysLoad: Bool { !elements.isEmpty }
    var hasPending: Bool { delaysLoad || !dynamicImports.isEmpty }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        if hasPending { inbox.observe { wake.yield() } }
    }

    func nextDeadline(now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard hasPending, resources != nil else { return nil }
        let response = ordered.first.flatMap { waiting[$0]?.ready } ?? inbox.nextDeadline
        if let importReady { return min(importReady, response ?? importReady) }
        if let response { return response }
        if active.count < Resources.maximumConcurrentRequests {
            // Host callbacks (for example a resize) may enqueue work outside a task.
            if !pending.isEmpty { return now }
            if let graph = dynamicImports.first?.graph, active[ObjectIdentifier(graph)] == nil { return now }
        }
        return nil
    }

    func startPending(policy: ScriptPolicy, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        guard let resources else { return }
        // One graph at a time populates the shared module map.
        if importReady == nil, let graph = dynamicImports.first?.graph, active[ObjectIdentifier(graph)] == nil
        {
            if let request = map.pendingFetch(in: graph) {
                guard active.count < Resources.maximumConcurrentRequests else { return }
                start(ObjectIdentifier(graph), module: request, now: now) {
                    try await resources.module(request, policy: policy)
                }
            } else {
                // A cached module has no network reply to timestamp. Keep its
                // place even if a timer becomes overdue before the next poll.
                importReady = now()
            }
        }
        while active.count < Resources.maximumConcurrentRequests, !pending.isEmpty {
            let request = pending.removeFirst()
            start(request.id, now: now) { try await request.fetch(resources) }
        }
    }

    private func start(
        _ id: ObjectIdentifier,
        module: ModuleMap.Request? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        fetch: @escaping @Sendable () async throws -> Response
    ) {
        active[id] = Task { [inbox] in
            let result: Result<Response, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await fetch())
            } catch {
                result = .failure(error)
            }
            inbox.post(Reply(id: id, module: module, response: result), at: now())
        }
    }

    func deliver(
        before timer: ContinuousClock.Instant?,
        now: ContinuousClock.Instant,
        execute: (Node, Result<Response, Error>) throws -> Void
    ) throws -> Bool {
        guard let ready = nextDeadline(now: now), timer.map({ ready <= $0 }) ?? true else { return false }
        let entry: DocumentInbox<Reply>.Entry?
        if ready == importReady {
            importReady = nil
            entry = nil
        } else {
            entry = ordered.first.flatMap { waiting.removeValue(forKey: $0) } ?? inbox.take(before: timer)
        }
        if let entry {
            let reply = entry.message
            active.removeValue(forKey: reply.id)
            if reply.module == nil {
                if ordered.first == reply.id {
                    ordered.removeFirst()
                } else if ordered.contains(reply.id) {
                    // Release the network slot even if an earlier script is outstanding.
                    waiting[reply.id] = entry
                    return true
                }
                if let node = elements.removeValue(forKey: reply.id) { try execute(node, reply.response) }
                return true
            }
        }
        guard let request = dynamicImports.first else { return false }
        let graph = request.graph
        var completed = true
        defer { if completed { dynamicImports.removeFirst() } }
        do {
            if let reply = entry?.message, let module = reply.module {
                try map.register(reply.response, for: module)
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

    func cancelAll() {
        for task in active.values { task.cancel() }
        active.removeAll()
        pending.removeAll()
        elements.removeAll()
        ordered.removeAll()
        waiting.removeAll()
        resources = nil
        inbox = DocumentInbox()
        dynamicImports.removeAll()
        importReady = nil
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
