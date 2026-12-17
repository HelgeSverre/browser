import Foundation
import Synchronization

/// Work that runs at most once. Cancelling drops the closure, and with it whatever the closure keeps alive.
final class ScheduledWork: Cancellable, Sendable {
    private let work: Mutex<(@Sendable () -> Void)?>

    init(_ work: @escaping @Sendable () -> Void) {
        self.work = Mutex(work)
    }

    var isPending: Bool {
        work.withLock { $0 != nil }
    }

    func cancel() {
        work.withLock { $0 = nil }
    }

    /// The work, unless it was cancelled or taken before.
    func take() -> (@Sendable () -> Void)? {
        work.withLock { work in
            defer { work = nil }
            return work
        }
    }
}
