import AppKit

@testable import Interface

/// Moves time by hand for the delays of tooltips and menus, so no test waits.
@MainActor
final class ManualScheduler: DelayScheduler {
    private(set) var now: TimeInterval = 0
    private var queue: [(id: Int, due: TimeInterval, work: @MainActor () -> Void)] = []
    private var nextID = 0

    /// How many pieces of work wait.
    var waiting: Int { queue.count }

    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> DelayedWork {
        let id = nextID
        nextID += 1
        queue.append((id, now + delay, work))
        return DelayedWork { [weak self] in self?.queue.removeAll { $0.id == id } }
    }

    /// Moves time on, running each piece of work that falls due, in order.
    func advance(by seconds: TimeInterval) {
        let end = now + seconds
        // Sums such as 0.59 + 0.01 are not exact.
        while let next = queue.filter({ $0.due <= end + 1e-9 }).min(by: { ($0.due, $0.id) < ($1.due, $1.id) })
        {
            queue.removeAll { $0.id == next.id }
            now = next.due
            next.work()
        }
        now = end
    }
}
