import Foundation

/// Scheduled work that can be called off before it starts.
public protocol Cancellable: Sendable {
    func cancel()
}

/// Decides when a store's write runs. The browser delays writes so a burst of changes makes one write;
/// tests hold them and run them by hand.
public protocol WriteScheduler: Sendable {
    /// Runs `work` later, unless the returned token is cancelled first. A cancel after the work has started
    /// has no effect.
    func schedule(_ work: @escaping @Sendable () -> Void) -> any Cancellable
}

/// Runs work on a private serial queue after a fixed delay.
public struct DelayedWriteScheduler: WriteScheduler {
    public let milliseconds: Int
    private let queue: DispatchQueue

    public init(milliseconds: Int) {
        self.init(milliseconds: milliseconds, queue: DispatchQueue(label: "Profile.writes", qos: .utility))
    }

    init(milliseconds: Int, queue: DispatchQueue) {
        self.milliseconds = milliseconds
        self.queue = queue
    }

    public func schedule(_ work: @escaping @Sendable () -> Void) -> any Cancellable {
        let scheduled = ScheduledWork(work)
        queue.asyncAfter(deadline: .now() + .milliseconds(milliseconds)) {
            scheduled.take()?()
        }
        return scheduled
    }
}

extension WriteScheduler where Self == DelayedWriteScheduler {
    /// Writes `milliseconds` after the last change.
    public static func delayed(milliseconds: Int) -> Self {
        DelayedWriteScheduler(milliseconds: milliseconds)
    }
}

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

/// Work that runs at most once. Cancelling drops the closure, and with it whatever the closure keeps alive.
final class ScheduledWork: Cancellable, @unchecked Sendable {
    private let lock = NSLock()
    private var work: (@Sendable () -> Void)?

    init(_ work: @escaping @Sendable () -> Void) {
        self.work = work
    }

    var isPending: Bool {
        lock.withLock { work != nil }
    }

    func cancel() {
        lock.withLock { work = nil }
    }

    /// The work, unless it was cancelled or taken before.
    func take() -> (@Sendable () -> Void)? {
        lock.withLock {
            defer { work = nil }
            return work
        }
    }
}
