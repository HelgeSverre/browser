import AppKit

/// Waits on the main run loop in every mode, so a delay also ends while the pointer is tracked.
@MainActor
public final class RunLoopScheduler: DelayScheduler {
    public init() {}

    public func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> DelayedWork {
        let pending = Pending(work)
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { pending.run() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return DelayedWork {
            timer.invalidate()
            pending.work = nil
        }
    }

    @MainActor
    private final class Pending {
        var work: (@MainActor () -> Void)?

        init(_ work: @escaping @MainActor () -> Void) { self.work = work }

        func run() {
            let work = work
            self.work = nil
            work?()
        }
    }
}
