import JavaScript
import Networking

/// Graphs, promises and their shared module map belong to the worker queue.
/// Only a single fetch is active, so overlapping imports can reuse its record.
final class WorkerModuleLoader {
    private let map: ModuleMap
    private let script: WorkerScript
    private let schedule: @Sendable (ModuleMap.Reply?) -> Void
    private var pending: [ModuleMap.DynamicImport] = []
    private var active: Task<Void, Never>?
    private var mutedScripts: Set<String> = []

    init(
        context: JSContext,
        script: WorkerScript,
        schedule: @escaping @Sendable (ModuleMap.Reply?) -> Void
    ) {
        map = ModuleMap(context: context)
        self.script = script
        self.schedule = schedule
        context.setDynamicImportHandler { [weak self] request in
            guard let self else {
                throw JSError.type("Worker import queue is unavailable")
            }
            let job = try map.beginImport(
                request,
                clientBase: script.base,
                policy: script.policy.referrerPolicy
            )
            pending.append(job)
            if pending.count == 1 { schedule(nil) }
            return job.value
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

    var baseAddress: String { script.base.absoluteString }

    func errorSource(_ position: JSSourcePosition?) -> String? {
        guard let address = position?.address else {
            return mutedScripts.isEmpty ? script.base.absoluteString : nil
        }
        guard !mutedScripts.contains(address) else { return nil }
        return address == script.identity ? script.base.absoluteString : address
    }

    /// Each network reply resumes the walk as a new task. A cache hit also
    /// runs here, after the initiating task and its microtask checkpoint.
    func advance(_ reply: ModuleMap.Reply?) throws {
        guard let job = pending.first else { return }
        active = nil
        defer {
            if active == nil {
                pending.removeFirst()
                if !pending.isEmpty { schedule(nil) }
            }
        }
        guard let request = try map.advance(job, with: reply) else { return }
        active = Task { [script, schedule] in
            let response: Result<Response, Error>
            do {
                response = .success(try await script.fetchModule(request.url, from: request.referrer))
            } catch {
                response = .failure(error)
            }
            guard !Task.isCancelled else { return }
            schedule(ModuleMap.Reply(request: request, response: response))
        }
    }
}
