import Foundation
import Synchronization

/// Holds scheduled work until the caller runs it, for tests that must not wait.
public final class ManualWriteScheduler: WriteScheduler, Sendable {
    private let scheduled = Mutex<[ScheduledWork]>([])

    public init() {}

    /// Work scheduled and neither cancelled nor run.
    public var pendingCount: Int {
        scheduled.withLock { $0.count { $0.isPending } }
    }

    public func schedule(_ work: @escaping @Sendable () -> Void) -> any Cancellable {
        let item = ScheduledWork(work)
        scheduled.withLock { $0.append(item) }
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
        scheduled.withLock { scheduled in
            defer { scheduled.removeAll() }
            return scheduled.compactMap { $0.take() }
        }
    }
}
