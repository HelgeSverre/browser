import Foundation

/// Holds scheduled work until the caller runs it, for tests that must not wait.
public final class ManualWriteScheduler: WriteScheduler, @unchecked Sendable {
    private let lock = NSLock()
    private var scheduled: [ScheduledWork] = []

    public init() {}

    /// Work scheduled and neither cancelled nor run.
    public var pendingCount: Int {
        lock.withLock { scheduled.count { $0.isPending } }
    }

    public func schedule(_ work: @escaping @Sendable () -> Void) -> any Cancellable {
        let item = ScheduledWork(work)
        lock.withLock { scheduled.append(item) }
        return item
    }

    /// Runs the pending work in scheduling order on the caller's thread and returns how much ran.
    @discardableResult public func runPending() -> Int {
        let work = takePending()
        for item in work {
            item()
        }
        return work.count
    }

    /// Removes the pending work without running it, as a queue does when it starts an item, so a cancel
    /// afterwards has no effect. Running the result later models a write that was already under way.
    public func takePending() -> [@Sendable () -> Void] {
        lock.withLock {
            defer { scheduled.removeAll() }
            return scheduled.compactMap { $0.take() }
        }
    }
}
