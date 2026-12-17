import Foundation

/// Keeps an observer registered. The handler stops when this is cancelled or released.
@MainActor public final class Observation {
    private(set) var isCancelled = false

    init() {}

    public func cancel() {
        isCancelled = true
    }
}
