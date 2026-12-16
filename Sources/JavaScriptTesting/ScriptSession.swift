import JavaScript

/// Standalone scripts have no browser event loop. A complete job checkpoint
/// ends each turn and reports any rejection that still has no handler.
package final class ScriptSession {
    package let context: JSContext
    private var rejections: JSPendingRejections<JSValue>

    package init(limits: JSExecutionLimits = .init()) {
        context = JSContext(limits: limits)
        rejections = JSPendingRejections(limit: limits.maximumQueuedJobs)
        context.promiseRejectionTracker = { [weak self] event in
            self?.rejections.track(event) { $0 }
        }
    }

    deinit { context.invalidate() }

    package func drainJobs() throws {
        let jobs = try context.performMicrotaskCheckpoint()
        guard jobs.pendingJobs == 0 else {
            throw JSError.budgetExceeded("microtask checkpoint limit reached")
        }
        let overflowed = rejections.overflowed
        let pending = rejections.drain()
        guard !overflowed else { throw JSError.budgetExceeded("too many pending Promise rejections") }
        if let error = jobs.uncaughtErrors.first { throw error }
        if let first = pending.first {
            throw JSError.host("Unhandled Promise rejection: \(first.inspectedDescription)")
        }
    }
}
