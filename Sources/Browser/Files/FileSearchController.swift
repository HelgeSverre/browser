import Foundation
import Networking

/// Manages the lifecycle and cancellation of a single recursive folder search task.
@MainActor
final class FileSearchController {
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    var isRunning: Bool { task != nil }

    deinit {
        task?.cancel()
    }

    /// Cancels any previous search and starts streaming events from `stream`.
    /// Stale events from cancelled runs are discarded using a monotonic generation counter.
    func start(
        stream: AsyncStream<FileSearchEvent>,
        onEvent: @escaping @MainActor (FileSearchEvent) -> Void
    ) {
        task?.cancel()
        generation &+= 1
        let activeGeneration = generation

        task = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, self.generation == activeGeneration, !Task.isCancelled else { break }
                onEvent(event)
                if case .finished = event {
                    self.task = nil
                    return
                }
            }
            guard let self, self.generation == activeGeneration else { return }
            self.task = nil
        }
    }

    /// Stops the active search task immediately. Any results already delivered remain in place.
    func stop() {
        generation &+= 1
        task?.cancel()
        task = nil
    }

    /// Cancels the active search task and discards its generation so nothing further is delivered.
    func cancelAndClear() {
        generation &+= 1
        task?.cancel()
        task = nil
    }
}
