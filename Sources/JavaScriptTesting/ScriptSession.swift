import JavaScript

/// Standalone scripts have no browser event loop. A complete job checkpoint
/// ends each turn and reports any rejection that still has no handler.
package final class ScriptSession {
    package let context: JSContext
    private var rejections: [(promise: JSObject, reason: JSValue)] = []
    private var overflowed = false

    package init(limits: JSExecutionLimits = .init()) {
        context = JSContext(limits: limits)
        context.promiseRejectionTracker = { [weak self] event in
            guard let self else { return }
            switch event {
            case .rejected(let promise, let reason):
                guard rejections.count < limits.maximumQueuedJobs else {
                    overflowed = true
                    return
                }
                rejections.append((promise, reason))
            case .handled(let promise):
                rejections.removeAll { $0.promise === promise }
            }
        }
    }

    deinit { context.invalidate() }

    package func drainJobs() throws {
        let jobs = try context.performMicrotaskCheckpoint()
        guard jobs.pendingJobs == 0 else {
            throw JSError.budgetExceeded("microtask checkpoint limit reached")
        }
        defer {
            rejections.removeAll(keepingCapacity: true)
            overflowed = false
        }
        guard !overflowed else { throw JSError.budgetExceeded("too many pending Promise rejections") }
        if let error = jobs.uncaughtErrors.first { throw error }
        if let first = rejections.first {
            throw JSError.host("Unhandled Promise rejection: \(first.reason.inspectedDescription)")
        }
    }
}
