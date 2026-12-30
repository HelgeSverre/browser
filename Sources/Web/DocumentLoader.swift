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

    enum LoadedStyleSheet: Sendable {
        case link(StyleSheetLoader.Loaded)
        case style(source: String, loaded: StyleSheetLoader.Loaded)
    }

    private enum PendingFetch: Sendable {
        case response(@Sendable (Resources) async throws -> Response)
        case styleSheet(@Sendable (Resources) async throws -> LoadedStyleSheet)
    }

    private struct Pending {
        let key: RequestKey
        let fetch: PendingFetch
    }

    private struct Reply: Sendable {
        enum Content: Sendable {
            case resource(Result<Response, Error>)
            case module(ModuleMap.Reply)
            /// The graph of an inserted module script is complete or failed.
            case moduleScript(Result<String, Error>)
            case styleSheet(Result<LoadedStyleSheet, Error>)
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

    /// Each graph requests one module at a time, beside the other graphs.
    private struct GraphJob {
        enum Owner {
            case dynamicImport(ModuleMap.DynamicImport)
            case script(ObjectIdentifier, integrity: String, policy: ScriptPolicy)
        }

        let owner: Owner
        let graph: ModuleMap.Graph
        /// Set while the next step has every module it needs.
        var ready: ContinuousClock.Instant?
    }

    private struct CSSImageReply: Sendable {
        let url: URL
        let response: Result<Response, Error>
    }

    private weak var map: ModuleMap?
    private var graphs: [GraphJob] = []
    private var fetchingModules: Set<JSModuleKey> = []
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
        didReject: @escaping (ModuleMap.Request, URL) -> Void
    ) {
        map = modules.map
        modules.map.didReject = didReject
        modules.map.context.setDynamicImportHandler { [weak self] request in
            guard let self, let map = self.map else { throw JSError.type("Document module loader is closed") }
            let job = try map.beginImport(request, clientBase: baseURL(), policy: referrerPolicy())
            self.graphs.append(GraphJob(owner: .dynamicImport(job), graph: job.graph))
            return job.value
        }
    }

    func enqueue(_ script: DocumentScript, element: Node, address: String, base: URL, policy: ScriptPolicy) {
        let id = ObjectIdentifier(element)
        let url = address.isEmpty ? nil : URL(string: address, relativeTo: base)?.absoluteURL
        elements[id] = element
        insertedScripts[id] = InsertedScript(script: script, policy: policy, url: url)
        let blob: BlobURLStore.Blob? =
            if let url, url.hasScheme(.blob) {
                policy.blobURLs.resolve(url.absoluteString)
            } else {
                nil
            }
        highPriority.append(
            Pending(
                key: .node(id),
                fetch: .response { resources in
                    var client = resources
                    client.base = base
                    return try await client.script(address, script: script, policy: policy, blob: blob)
                }
            )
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
                policy: script.referrerPolicy ?? policy.referrerPolicy,
                options: script.options.descendant()
            )
            graphs.append(
                GraphJob(
                    owner: .script(id, integrity: script.options.integrity, policy: policy),
                    graph: ModuleMap.Graph(identity, from: referrer)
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
        let item = Pending(key: .node(id), fetch: .response(fetch))
        if priority {
            highPriority.append(item)
        } else {
            pending.append(item)
        }
    }

    func enqueueStyleSheet(
        _ node: Node,
        fetch: @escaping @Sendable (Resources) async throws -> LoadedStyleSheet
    ) {
        let id = ObjectIdentifier(node)
        elements[id] = node
        highPriority.append(Pending(key: .node(id), fetch: .styleSheet(fetch)))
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
        pending.append(Pending(key: .cssImage(url), fetch: .response(fetch)))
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
        if let ready = graphs.compactMap(\.ready).min() { return min(ready, response ?? ready) }
        if let response { return response }
        if active.count < resources.session.requestConcurrency {
            // Host callbacks (for example a resize) may enqueue work outside a task.
            if !highPriority.isEmpty || !pending.isEmpty { return now }
            if graphs.contains(where: canStart) { return now }
        }
        return nil
    }

    /// A graph waits for a module that another graph is fetching.
    private func canStart(_ job: GraphJob) -> Bool {
        guard let map, job.ready == nil, active[.node(ObjectIdentifier(job.graph))] == nil else {
            return false
        }
        return map.pendingFetch(in: job.graph).map { !fetchingModules.contains($0.key) } ?? true
    }

    func startPending(policy: ScriptPolicy, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        guard let resources else { return }
        for index in graphs.indices where canStart(graphs[index]) {
            let job = graphs[index]
            guard let map, var request = map.pendingFetch(in: job.graph) else {
                // A cached module has no network reply to timestamp. Keep its
                // place even if a timer becomes overdue before the next poll.
                graphs[index].ready = now()
                continue
            }
            guard active.count < resources.session.requestConcurrency else { continue }
            request.integrity = map.resolver.integrityMetadata(for: request.url)
            var requestPolicy = policy
            if case .script(_, let integrity, let policy) = job.owner {
                requestPolicy = policy
                if !integrity.isEmpty, request.key == job.graph.entry {
                    request.integrity = integrity
                }
            }
            fetchingModules.insert(request.key)
            start(ObjectIdentifier(job.graph), module: request, now: now) { [request, requestPolicy] in
                try await resources.module(request, policy: requestPolicy)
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
            switch (request.key, request.fetch) {
            case (.node(let id), .response(let fetch)):
                start(id, now: now) { try await fetch(resources) }
            case (.node(let id), .styleSheet(let fetch)):
                startStyleSheet(id, now: now) { try await fetch(resources) }
            case (.cssImage(let url), .response(let fetch)):
                startCSSImage(url, now: now) { try await fetch(resources) }
            case (.cssImage, .styleSheet):
                preconditionFailure("Style sheets must be keyed by node")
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

    private func startStyleSheet(
        _ id: ObjectIdentifier,
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        fetch: @escaping @Sendable () async throws -> LoadedStyleSheet
    ) {
        active[.node(id)] = Task { [inbox] in
            let result: Result<LoadedStyleSheet, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await fetch())
            } catch {
                result = .failure(error)
            }
            inbox.post(Reply(id: id, content: .styleSheet(result)), at: now())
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
        execute: (Node, Delivery) throws -> Void,
        styleSheet: ((Node, Result<LoadedStyleSheet, Error>) throws -> Void)? = nil
    ) throws -> Bool {
        guard let ready = nextDeadline(now: now), timer.map({ ready <= $0 }) ?? true else { return false }
        if let index = graphs.firstIndex(where: { $0.ready == ready }) {
            graphs[index].ready = nil
            try advance(graphs[index], with: nil, now: now)
            return true
        }
        guard
            let entry = ordered.first.flatMap({ waiting.removeValue(forKey: $0) })
                ?? inbox.take(before: timer)
        else { return false }
        let reply = entry.message
        active.removeValue(forKey: .node(reply.id))
        let delivery: Delivery
        switch reply.content {
        case .module(let module):
            fetchingModules.remove(module.request.key)
            if let job = graphs.first(where: { ObjectIdentifier($0.graph) == reply.id }) {
                try advance(job, with: module, now: now)
            }
            return true
        case .styleSheet(let loaded):
            if let node = elements.removeValue(forKey: reply.id) {
                try styleSheet?(node, loaded)
            }
            return true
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

    private func advance(_ job: GraphJob, with reply: ModuleMap.Reply?, now: ContinuousClock.Instant) throws {
        guard let map else { return }
        var completed = true
        // An evaluated module can start imports of its own.
        defer { if completed { graphs.removeAll { $0.graph === job.graph } } }
        switch job.owner {
        case .dynamicImport(let pending):
            completed = try map.advance(pending, with: reply) == nil
        case .script(let id, _, _):
            let result = Result { try map.advance(job.graph, with: reply) }
            if case .success(.some) = result {
                completed = false
            } else {
                inbox.post(
                    Reply(id: id, content: .moduleScript(result.map { _ in job.graph.entry.identity })),
                    at: now
                )
            }
        }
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
        fetchingModules.removeAll()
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

    func preparse(_ response: Response, identity: String) {
        map.preparse(response, identity: identity)
    }

    func clearPreparsed() {
        map.clearPreparsed()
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
            policy: script.referrerPolicy ?? policy.referrerPolicy,
            options: script.options.descendant()
        )
        return identity
    }

    /// A completed entry fetch does not make an async module ready if
    /// evaluating its graph would still wait on another network request.
    func needsImports(
        for script: DocumentScript,
        response: Result<Response, Error>?,
        policy: ScriptPolicy,
        base: URL
    ) -> Bool {
        guard case .module(let credentials) = script.kind,
            case .success(let identity) = script.moduleEntry
        else { return false }
        let parent = ModuleMap.Referrer(
            base: base,
            credentials: credentials,
            policy: script.referrerPolicy ?? policy.referrerPolicy,
            options: script.options.descendant()
        )
        let graph = ModuleMap.Graph(identity, from: parent)
        do {
            if let response, let entry = map.pendingFetch(in: graph) {
                try map.register(response, for: entry)
            }
            return try map.takeRequest(in: graph) != nil
        } catch {
            // The map remembers the failure. Normal script execution reports it.
            return false
        }
    }

    func prepareDependencies(
        of identity: String,
        for script: DocumentScript,
        credentials: ScriptCredentials,
        policy: ScriptPolicy,
        resources: inout Resources,
        preloaded: (URL) -> Task<Result<Response, Error>, Never>? = { _ in nil }
    ) async throws {
        let parent = ModuleMap.Referrer(
            base: resources.base,
            credentials: credentials,
            policy: script.referrerPolicy ?? policy.referrerPolicy,
            options: script.options.descendant()
        )
        let integrity = script.options.integrity
        let graph = ModuleMap.Graph(identity, from: parent)
        try await withThrowingTaskGroup(of: ModuleMap.Reply.self) { group in
            var available = resources.session.requestConcurrency
            while true {
                try Task.checkCancellation()
                while available > 0, var request = try map.takeRequest(in: graph) {
                    request.integrity =
                        request.key == graph.entry && !integrity.isEmpty
                        ? integrity : map.resolver.integrityMetadata(for: request.url)
                    // The preload scanner fetches JavaScript modules only.
                    let preloadedTask = request.type == .javaScript ? preloaded(request.url) : nil
                    group.addTask { [resources, request, preloadedTask] in
                        let result: Result<Response, Error>
                        do {
                            try Task.checkCancellation()
                            if let preloadedTask {
                                result = await withTaskCancellationHandler {
                                    await preloadedTask.value
                                } onCancel: {
                                    preloadedTask.cancel()
                                }
                            } else {
                                result = .success(try await resources.module(request, policy: policy))
                            }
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
