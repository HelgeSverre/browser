import AppKit

/// Work waiting in a `DelayScheduler`.
@MainActor
public final class DelayedWork {
    private var stop: (@MainActor () -> Void)?

    /// `cancel` stops the work from running.
    public init(cancel: @escaping @MainActor () -> Void) { stop = cancel }

    /// Stops the work from running. It does nothing once the work has run.
    public func cancel() {
        stop?()
        stop = nil
    }
}
