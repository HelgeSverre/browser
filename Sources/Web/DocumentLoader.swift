import DOM
import Foundation
import JavaScript
import Networking

/// A single document queue shares network slots between images, styles and
/// scripts. Loading a responsive image does not require a JavaScript realm.
final class DocumentLoader {
    let images = DocumentImages()
    private enum RequestKey: Hashable, Sendable {
        case node(ObjectIdentifier)
        case cssImage(URL)
    }

    private struct Pending {
        let key: RequestKey
        let fetch: @Sendable (Resources) async throws -> Response
    }

    private struct Reply: Sendable {
        enum Content: Sendable {
            case resource(Result<Response, Error>)
            case module(ModuleMap.Reply)
            /// The graph of an inserted module script is complete or failed.
            case moduleScript(Result<String, Error>)
        }

        let id: ObjectIdentifier
        let content: Content
    }

    /// What a delivery needs of an inserted script, fixed when it was prepared.
    struct InsertedScript {
        let script: DocumentScript
        let policy: ScriptPolicy
        /// The absolute address, or nil for an inline script and an invalid address.
        let url: URL?
    }

    enum Delivery {
        case resource(Result<Response, Error>)
        case module(Result<String, Error>)
    }

    private enum GraphJob {
        case dynamicImport(ModuleMap.DynamicImport)
        case script(id: ObjectIdentifier, graph: ModuleMap.Graph, integrity: String, policy: ScriptPolicy)

        var graph: ModuleMap.Graph {
            switch self {
            case .dynamicImport(let job): job.graph
            case .script(_, let graph, _, _): graph
            }
        }
    }

    private struct CSSImageReply: Sendable {
        let url: URL
        let response: Result<Response, Error>
    }

    private weak var map: ModuleMap?
    private var graphs: [GraphJob] = []
    private var importReady: ContinuousClock.Instant?
    private var inbox = DocumentInbox<Reply>()
    private var cssImageInbox = DocumentInbox<CSSImageReply>()
    private var active: [RequestKey: Task<Void, Never>] = [:]
    private var elements: [ObjectIdentifier: Node] = [:]
    private var insertedScripts: [ObjectIdentifier: InsertedScript] = [:]
    private var cssImageTargets: [URL: [String]] = [:]
    private var highPriority: [Pending] = []
    private var pending: [Pending] = []
    private var ordered: [ObjectIdentifier] = []
    private var waiting: [ObjectIdentifier: DocumentInbox<Reply>.Entry] = [:]
    var resources: Resources?

    func installModules(
        _ modules: DocumentModules,
        baseURL: @escaping () -> URL?,
        referrerPolicy: @escaping () -> ReferrerPolicy,
        didReject: @escaping (ModuleMap.Request) -> Void
    ) {
        map = modules.map
        modules.map.didReject = didReject
        modules.map.context.setDynamicImportHandler { [weak self] request in
            guard let self, let map = self.map else { throw JSError.type("Document module loader is closed") }
            let job = try map.beginImport(request, clientBase: baseURL(), policy: referrerPolicy())
            self.graphs.append(.dynamicImport(job))
            return job.value
        }
    }

    func enqueue(_ script: DocumentScript, element: Node, address: String, base: URL, policy: ScriptPolicy) {
        let id = ObjectIdentifier(element)
        let url = address.isEmpty ? nil : URL(string: address, relativeTo: base)?.absoluteURL
        elements[id] = element
        insertedScripts[id] = InsertedScript(script: script, policy: policy, url: url)
        let blob: BlobURLStore.Blob? =
            if let url, url.scheme?.lowercased() == "blob" {
                policy.blobURLs.resolve(url.absoluteString)
            } else {
                nil
            }
        highPriority.append(
            Pending(key: .node(id)) { resources in
                var client = resources
                client.base = base
                return try await client.script(address, script: script, policy: policy, blob: blob)
            }
        )
        if !element.forceAsync && element["async"] == nil { ordered.append(id) }
    }

    /// Load the graph of an inserted module script. `entry` is its identity in the module map.
    func enqueueModule(
        _ script: DocumentScript,
        entry: Result<String, Error>,
        element: Node,
        base: URL,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        now: ContinuousClock.Instant
    ) {
        let id = ObjectIdentifier(element)
        elements[id] = element
        insertedScripts[id] = InsertedScript(script: script, policy: policy, url: nil)
        if !element.forceAsync && element["async"] == nil { ordered.append(id) }
        switch entry {
        case .success(let identity):
            let referrer = ModuleMap.Referrer(
                base: base,
                credentials: credentials,
                policy: policy.referrerPolicy,
                options: script.options.descendant()
            )
            graphs.append(
                .script(
                    id: id,
                    graph: ModuleMap.Graph(identity, from: referrer),
                    integrity: script.options.integrity,
                    policy: policy
                )
            )
        case .failure:
            inbox.post(Reply(id: id, content: .moduleScript(entry)), at: now)
        }
    }

    func takeInsertedScript(for element: Node) -> InsertedScript? {
        insertedScripts.removeValue(forKey: ObjectIdentifier(element))
    }

    func enqueueResource(
        _ node: Node,
        highPriority priority: Bool = false,
        fetch: @escaping @Sendable (Resources) async throws -> Response
    ) {
        let id = ObjectIdentifier(node)
        elements[id] = node
        let item = Pending(key: .node(id), fetch: fetch)
        if priority {
            highPriority.append(item)
        } else {
            pending.append(item)
        }
    }

    func enqueueCSSImage(
        _ source: String,
        url: URL,
        fetch: @escaping @Sendable (Resources) async throws -> Response
    ) {
        if var existing = cssImageTargets[url] {
            if !existing.contains(source) {
                existing.append(source)
                cssImageTargets[url] = existing
            }
            return
        }
        cssImageTargets[url] = [source]
        pending.append(Pending(key: .cssImage(url), fetch: fetch))
    }

    func cancelResource(_ id: ObjectIdentifier) {
        guard elements.removeValue(forKey: id) != nil else { return }
        let key = RequestKey.node(id)
        highPriority.removeAll { $0.key == key }
        pending.removeAll { $0.key == key }
        active.removeValue(forKey: key)?.cancel()
        // The producer checks cancellation under this same lock before publishing.
        inbox.removeAll { $0.id == id }
    }

    func visitPendingNodes(_ visit: (Node) -> Void) {
        elements.values.forEach(visit)
    }

    var delaysLoad: Bool { !elements.isEmpty || !cssImageTargets.isEmpty }
    var hasPending: Bool { delaysLoad || !graphs.isEmpty }
    var nextCSSImageDeadline: ContinuousClock.Instant? { cssImageInbox.nextDeadline }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        if hasPending {
            inbox.observe { wake.yield() }
            cssImageInbox.observe { wake.yield() }
        }
    }

    func nextDeadline(now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard hasPending, let resources else { return nil }
        let response = ordered.first.flatMap { waiting[$0]?.ready } ?? inbox.nextDeadline
        if let importReady { return min(importReady, response ?? importReady) }
        if let response { return response }
        if active.count < resources.session.requestConcurrency {
            // Host callbacks (for example a resize) may enqueue work outside a task.
            if !highPriority.isEmpty || !pending.isEmpty { return now }
            if let graph = graphs.first?.graph, active[.node(ObjectIdentifier(graph))] == nil {
                return now
            }
        }
        return nil
    }

    func startPending(policy: ScriptPolicy, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        guard let resources else { return }
        // One graph at a time populates the shared module map.
        if let map, importReady == nil, let job = graphs.first, case let graph = job.graph,
            active[.node(ObjectIdentifier(graph))] == nil
        {
            if let request = map.pendingFetch(in: graph) {
                guard active.count < resources.session.requestConcurrency else { return }
                var integrity = map.resolver.integrityMetadata(for: request.url)
                var requestPolicy = policy
                if case .script(_, _, let metadata, let policy) = job {
                    requestPolicy = policy
                    if !metadata.isEmpty, request.url.absoluteString == graph.entry { integrity = metadata }
                }
                start(ObjectIdentifier(graph), module: request, now: now) {
                    [integrity, requestPolicy] in
                    try await resources.module(request, policy: requestPolicy, integrity: integrity)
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
            switch request.key {
            case .node(let id):
                start(id, now: now) { try await request.fetch(resources) }
            case .cssImage(let url):
                startCSSImage(url, now: now) { try await request.fetch(resources) }
            }
        }
    }

    private func start(
        _ id: ObjectIdentifier,
        module: ModuleMap.Request? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        fetch: @escaping @Sendable () async throws -> Response
    ) {
        active[.node(id)] = Task { [inbox] in
            let result: Result<Response, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await fetch())
            } catch {
                result = .failure(error)
            }
            let content: Reply.Content =
                if let module { .module(ModuleMap.Reply(request: module, response: result)) } else {
                    .resource(result)
                }
            inbox.post(Reply(id: id, content: content), at: now())
        }
    }

    private func startCSSImage(
        _ url: URL,
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        fetch: @escaping @Sendable () async throws -> Response
    ) {
        active[.cssImage(url)] = Task { [cssImageInbox] in
            let result: Result<Response, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await fetch())
            } catch {
                result = .failure(error)
            }
            cssImageInbox.post(CSSImageReply(url: url, response: result), at: now())
        }
    }

    func takeCSSImage() -> (sources: [String], response: Result<Response, Error>)? {
        guard let reply = cssImageInbox.take(before: nil)?.message else { return nil }
        active.removeValue(forKey: .cssImage(reply.url))
        guard let sources = cssImageTargets.removeValue(forKey: reply.url) else { return nil }
        return (sources, reply.response)
    }

    func deliver(
        before timer: ContinuousClock.Instant?,
        now: ContinuousClock.Instant,
        execute: (Node, Delivery) throws -> Void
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
            active.removeValue(forKey: .node(reply.id))
            let delivery: Delivery
            switch reply.content {
            case .module(let reply): return try advanceGraph(with: reply, now: now)
            case .resource(let response): delivery = .resource(response)
            case .moduleScript(let entry): delivery = .module(entry)
            }
            if ordered.first == reply.id {
                ordered.removeFirst()
            } else if ordered.contains(reply.id) {
                // Release the network slot even if an earlier script is outstanding.
                waiting[reply.id] = entry
                return true
            }
            if let node = elements.removeValue(forKey: reply.id) { try execute(node, delivery) }
            return true
        }
        return try advanceGraph(with: nil, now: now)
    }

    private func advanceGraph(with reply: ModuleMap.Reply?, now: ContinuousClock.Instant) throws -> Bool {
        guard let map, let job = graphs.first else { return false }
        var completed = true
        defer { if completed { graphs.removeFirst() } }
        switch job {
        case .dynamicImport(let job):
            completed = try map.advance(job, with: reply) == nil
        case .script(let id, let graph, _, _):
            let result = Result { try map.advance(graph, with: reply) }
            if case .success(.some) = result {
                completed = false
            } else {
                inbox.post(Reply(id: id, content: .moduleScript(result.map { _ in graph.entry })), at: now)
            }
        }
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
        insertedScripts.removeAll()
        cssImageTargets.removeAll()
        ordered.removeAll()
        waiting.removeAll()
        resources = nil
        inbox = DocumentInbox()
        cssImageInbox = DocumentInbox()
        graphs.removeAll()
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

    func hostDefined(for options: ScriptFetchOptions) -> Int { map.hostDefined(for: options) }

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
        guard policy.allowsInlineScript(source, options: script.options) else {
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
            options: script.options.descendant()
        )
        return identity
    }

    func prepareDependencies(
        of identity: String,
        options: ScriptFetchOptions,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources
    ) async throws {
        let parent = ModuleMap.Referrer(
            base: resources.base,
            credentials: credentials,
            policy: policy.referrerPolicy,
            options: options.descendant()
        )
        let graph = ModuleMap.Graph(identity, from: parent)
        try await withThrowingTaskGroup(of: ModuleMap.Reply.self) { group in
            var available = resources.session.requestConcurrency
            while true {
                try Task.checkCancellation()
                while available > 0, let request = try map.takeRequest(in: graph) {
                    let metadata =
                        request.url.absoluteString == graph.entry && !options.integrity.isEmpty
                        ? options.integrity : map.resolver.integrityMetadata(for: request.url)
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
