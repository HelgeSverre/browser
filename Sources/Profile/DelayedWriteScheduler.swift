import Foundation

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
