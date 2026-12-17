import JavaScript
import Networking

/// Graphs, promises and their shared module map belong to the worker queue.
/// Only a single fetch is active, so overlapping imports can reuse its record.
final class WorkerModuleLoader {
    struct Reply: Sendable {
        let request: ModuleMap.Request
        let response: Result<Response, Error>
    }

    private let map: ModuleMap
    private let script: WorkerScript
    private let schedule: @Sendable (Reply?) -> Void
    private var pending: [(ModuleMap.Graph, JSHostPromise)] = []
    private var active: Task<Void, Never>?
    private var mutedScripts: Set<String> = []

    init(
        context: JSContext,
        script: WorkerScript,
        capacity: Int,
        schedule: @escaping @Sendable (Reply?) -> Void
    ) {
        map = ModuleMap(context: context)
        self.script = script
        self.schedule = schedule
        context.setDynamicImportHandler { [weak self] request in
            guard let self, pending.count < capacity else {
                throw JSError.type("Worker import queue is unavailable")
            }
            let graph = try map.graph(for: request, policy: script.policy.referrerPolicy)
            let promise = try map.context.makePromise()
            pending.append((graph, promise))
            if pending.count == 1 { schedule(nil) }
            return promise.value
        }
    }

    deinit { active?.cancel() }

    func execute(report: @escaping (JSValue) -> Void) throws -> JSValue {
        try script.execute(
            in: map,
            mute: { [weak self] in self?.mutedScripts.insert($0) },
            report: report
        )
    }

    func errorSource(_ position: JSSourcePosition?) -> String? {
        guard let address = position?.address else {
            return mutedScripts.isEmpty ? script.base.absoluteString : nil
        }
        guard !mutedScripts.contains(address) else { return nil }
        return address == script.identity ? script.base.absoluteString : address
    }

    /// Each network reply resumes the walk as a new task. A cache hit also
    /// runs here, after the initiating task and its microtask checkpoint.
    func advance(_ reply: Reply?) throws {
        guard let (graph, promise) = pending.first else { return }
        active = nil
        defer {
            if active == nil {
                pending.removeFirst()
                if !pending.isEmpty { schedule(nil) }
            }
        }
        do {
            if let reply { try map.register(reply.response, for: reply.request) }
            if let request = try map.nextRequest(in: graph) {
                active = Task { [script, schedule] in
                    let response: Result<Response, Error>
                    do {
                        response = .success(try await script.fetchModule(request.url, from: request.referrer))
                    } catch {
                        response = .failure(error)
                    }
                    guard !Task.isCancelled else { return }
                    schedule(Reply(request: request, response: response))
                }
                return
            }
            try map.moduleGraph().evaluate(graph.entry, resolving: promise)
        } catch {
            let reason: JSError
            switch error {
            case let diagnostic as JSSyntaxDiagnostic: reason = .syntax(diagnostic.message)
            case let failure as JSError: reason = failure
            default: reason = .type("Failed to fetch module")
            }
            try map.context.reject(promise, because: reason)
        }
    }
}
