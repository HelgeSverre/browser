import Foundation

/// Scheduled work that can be called off before it starts.
public protocol Cancellable: Sendable {
    func cancel()
}
