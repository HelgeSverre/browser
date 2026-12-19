import DOM
import Foundation
import JavaScript
import Networking

/// A single document queue shares network slots between images, styles and
/// scripts. Loading a responsive image does not require a JavaScript realm.
final class DocumentLoader {
    let images = DocumentImages()
    private struct Pending {
        let id: ObjectIdentifier
        let fetch: @Sendable (Resources) async throws -> Response
    }

    private struct Reply: Sendable {
        let id: ObjectIdentifier
        let module: ModuleMap.Request?
        let response: Result<Response, Error>
    }

    private weak var map: ModuleMap?
    private var dynamicImports: [ModuleMap.DynamicImport] = []
    private var importReady: ContinuousClock.Instant?
    private var inbox = DocumentInbox<Reply>()
    private var active: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var elements: [ObjectIdentifier: Node] = [:]
    private var highPriority: [Pending] = []
    private var pending: [Pending] = []
    private var ordered: [ObjectIdentifier] = []
    private var waiting: [ObjectIdentifier: DocumentInbox<Reply>.Entry] = [:]
    var resources: Resources?

    func installModules(_ modules: DocumentModules, referrerPolicy: @escaping () -> ReferrerPolicy) {
        map = modules.map
        modules.map.context.setDynamicImportHandler { [weak self] request in
            guard let self, let map = self.map else { throw JSError.type("Document module loader is closed") }
            let job = try map.beginImport(request, policy: referrerPolicy())
            self.dynamicImports.append(job)
            return job.value
        }
    }

    func enqueue(_ script: DocumentScript, element: Node, address: String, base: URL, policy: ScriptPolicy) {
        let id = ObjectIdentifier(element)
        elements[id] = element
        let blob: BlobURLStore.Blob? =
            if let url = URL(string: address, relativeTo: base)?.absoluteURL,
                url.scheme?.lowercased() == "blob"
            {
                policy.blobURLs.resolve(url.absoluteString)
            } else {
                nil
            }
        highPriority.append(
            Pending(id: id) { resources in
                var client = resources
                client.base = base
                return try await client.script(address, script: script, policy: policy, blob: blob)
            }
        )
        if !element.forceAsync && element["async"] == nil { ordered.append(id) }
    }

    func enqueueResource(
        _ node: Node,
        highPriority priority: Bool = false,
        fetch: @escaping @Sendable (Resources) async throws -> Response
    ) {
        let id = ObjectIdentifier(node)
        elements[id] = node
        let item = Pending(id: id, fetch: fetch)
        if priority {
            highPriority.append(item)
        } else {
            pending.append(item)
        }
    }

    func cancelResource(_ id: ObjectIdentifier) {
        guard elements.removeValue(forKey: id) != nil else { return }
        highPriority.removeAll { $0.id == id }
        pending.removeAll { $0.id == id }
        active.removeValue(forKey: id)?.cancel()
        // The producer checks cancellation under this same lock before publishing.
        inbox.removeAll { $0.id == id }
    }

    func visitPendingNodes(_ visit: (Node) -> Void) {
        elements.values.forEach(visit)
    }

    var delaysLoad: Bool { !elements.isEmpty }
    var hasPending: Bool { delaysLoad || !dynamicImports.isEmpty }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        if hasPending { inbox.observe { wake.yield() } }
    }

    func nextDeadline(now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard hasPending, let resources else { return nil }
        let response = ordered.first.flatMap { waiting[$0]?.ready } ?? inbox.nextDeadline
        if let importReady { return min(importReady, response ?? importReady) }
        if let response { return response }
        if active.count < resources.session.requestConcurrency {
            // Host callbacks (for example a resize) may enqueue work outside a task.
            if !highPriority.isEmpty || !pending.isEmpty { return now }
            if let graph = dynamicImports.first?.graph, active[ObjectIdentifier(graph)] == nil { return now }
        }
        return nil
    }

    func startPending(policy: ScriptPolicy, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        guard let resources else { return }
        // One graph at a time populates the shared module map.
        if let map, importReady == nil, let graph = dynamicImports.first?.graph,
            active[ObjectIdentifier(graph)] == nil
        {
            if let request = map.pendingFetch(in: graph) {
                guard active.count < resources.session.requestConcurrency else { return }
                let integrity = map.resolver.integrityMetadata(for: request.url)
                start(ObjectIdentifier(graph), module: request, now: now) {
                    try await resources.module(request, policy: policy, integrity: integrity)
                }
            } else {
                // A cached module has no network reply to timestamp. Keep its
                // place even if a timer becomes overdue before the next poll.
                importReady = now()
            }
        }
        while active.count < resources.session.requestConcurrency {
            let request: Pending
            if !highPriority.isEmpty {
                request = highPriority.removeFirst()
            } else if !pending.isEmpty {
                request = pending.removeFirst()
            } else {
                break
            }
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
        let moduleReply: ModuleMap.Reply?
        if let entry {
            let reply = entry.message
            active.removeValue(forKey: reply.id)
            if let module = reply.module {
                moduleReply = ModuleMap.Reply(request: module, response: reply.response)
            } else {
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
        } else {
            moduleReply = nil
        }
        guard let map, let job = dynamicImports.first else { return false }
        var completed = true
        defer { if completed { dynamicImports.removeFirst() } }
        completed = try map.advance(job, with: moduleReply) == nil
        return true
    }

    func cancelAll() {
        map = nil
        images.close()
        for task in active.values { task.cancel() }
        active.removeAll()
        highPriority.removeAll()
        pending.removeAll()
        elements.removeAll()
        ordered.removeAll()
        waiting.removeAll()
        resources = nil
        inbox = DocumentInbox()
        dynamicImports.removeAll()
        importReady = nil
    }

}

/// A script realm owns its module map. Resource requests can predate its creation.
final class DocumentModules {
    fileprivate let map: ModuleMap
    private var nextInlineIdentity = 0

    init(context: JSContext) {
        map = ModuleMap(context: context, resolver: ModuleResolver(document: true))
    }

    func registerImportMap(_ source: String, base: URLRecord) throws {
        try map.resolver.merge(map.context.parseJSON(source), base: base)
    }

    func prepareEntry(
        _ script: DocumentScript,
        at base: URL,
        credentials: ScriptCredentials,
        policy: ScriptPolicy
    ) throws -> String {
        let source: String
        switch script.source {
        case .external(let path):
            guard !path.isEmpty, let url = URLRecord.resolve(path, relativeTo: base) else {
                throw URLError(.badURL)
            }
            return url.absoluteString
        case .inline(let text):
            source = text
        }
        guard policy.allowsInlineScript(nonce: script.nonce, source: source) else {
            throw BrowserSessionError.policyRejected
        }
        defer { nextInlineIdentity += 1 }
        let identity = "inline-module:\(nextInlineIdentity)"
        try map.register(
            source,
            identity: identity,
            base: base,
            sourceStart: script.sourceStart.map {
                JSSourcePosition(address: base.absoluteString, line: $0.line, column: $0.column)
            },
            credentials: credentials,
            policy: policy.referrerPolicy,
            nonce: script.nonce
        )
        return identity
    }

    func prepareDependencies(
        of identity: String,
        integrity: String = "",
        nonce: String? = nil,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws {
        let parent = ModuleMap.Referrer(
            base: resources.base,
            credentials: credentials,
            policy: policy.referrerPolicy,
            nonce: nonce
        )
        let graph = ModuleMap.Graph(identity, from: parent)
        try await withThrowingTaskGroup(of: ModuleMap.Reply.self) { group in
            var available = resources.session.requestConcurrency
            while true {
                try Task.checkCancellation()
                while available > 0, let request = try map.takeRequest(in: graph) {
                    let metadata =
                        request.url.absoluteString == graph.entry && !integrity.isEmpty
                        ? integrity : map.resolver.integrityMetadata(for: request.url)
                    group.addTask { [resources] in
                        let result: Result<Response, Error>
                        do {
                            try Task.checkCancellation()
                            result = .success(
                                try await resources.module(request, policy: policy, integrity: metadata)
                            )
                        } catch {
                            result = .failure(error)
                        }
                        return ModuleMap.Reply(request: request, response: result)
                    }
                    available -= 1
                }
                guard let reply = try await group.next() else { break }
                try Task.checkCancellation()
                available += 1
                try map.register(reply, in: graph)
            }
        }
    }

    func evaluate(_ entry: String) throws {
        try map.moduleGraph().evaluateScript(entry)
    }
}
