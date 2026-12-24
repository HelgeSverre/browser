import Synchronization

/// The time that documents get for their last scripts.
///
/// Nobody waits for these scripts and no one can cancel them: the user has closed the tab or left the
/// page. HTML §7.4.2.4 therefore lets the user agent end them. Every script of the turn reads the
/// same budget, whichever realm of the frame tree it runs in.
final class UnloadBudget: Sendable {
    @TaskLocal private static var current: UnloadBudget?

    /// Nil when the turn is over. A task that started in it inherits the budget, but runs on.
    private let deadline: Mutex<ContinuousClock.Instant?>

    private init(_ limit: Duration) { deadline = Mutex(ContinuousClock.now + limit) }

    /// Whether the scripts that run now have used up their time.
    static var isSpent: Bool {
        current?.deadline.withLock { deadline in deadline.map { ContinuousClock.now >= $0 } } == true
    }

    static func run<Result>(_ limit: Duration, _ operation: (UnloadBudget) -> Result) -> Result {
        let budget = UnloadBudget(limit)
        defer { budget.deadline.withLock { $0 = nil } }
        return $current.withValue(budget) { operation(budget) }
    }

    /// Leaves out the time the user takes for an answer.
    func pause<Result>(during operation: () -> Result) -> Result {
        let start = ContinuousClock.now
        defer { deadline.withLock { $0? += ContinuousClock.now - start } }
        return operation()
    }
}
