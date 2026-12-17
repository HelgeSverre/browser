import Foundation

/// Decides when a store's write runs. The browser delays writes so a burst of changes makes one write;
/// tests hold them and run them by hand.
public protocol WriteScheduler: Sendable {
    /// Runs `work` later, unless the returned token is cancelled first. A cancel after the work has started
    /// has no effect.
    func schedule(_ work: @escaping @Sendable () -> Void) -> any Cancellable
}
