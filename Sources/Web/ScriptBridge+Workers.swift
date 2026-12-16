import Foundation

extension ScriptBridge {
    func installWorkers(loader: @escaping WorkerScriptLoader, base: URL) {
        let workers = WorkerHost(context: context, base: base, loader: loader)
        do {
            try workers.install(on: window)
            self.workers = workers
        } catch {
            reportException()
        }
    }

    func observeTasks(_ wake: AsyncStream<Void>.Continuation) -> Bool {
        fetches.observe(wake)
        workers?.observe(wake)
        return fetches.hasPending || workers?.hasEvents == true
    }
}
