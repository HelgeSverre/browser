import AppKit

/// Runs work after a delay. Tooltips wait on the main run loop; tests move a clock of their own.
@MainActor
public protocol DelayScheduler: AnyObject {
    /// Runs `work` once after `delay` seconds, unless the returned work is cancelled first.
    func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> DelayedWork
}
