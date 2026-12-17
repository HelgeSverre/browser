import Foundation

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
