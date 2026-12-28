import Foundation
import Synchronization

/// Runs one worker realm on its own interpreter-sized stack. A worker may
/// synchronously wait for its script fetches, so it must not occupy a document
/// executor thread while doing so.
final class WorkerExecutor: Sendable {
    private struct State: Sendable {
        var work = TaskQueue<@Sendable () -> Void>()
        var running = false
    }

    private let state = Mutex(State())

    func submit(_ operation: @escaping @Sendable () -> Void) {
        let startsThread = state.withLock { state in
            state.work.append(operation)
            guard !state.running else { return false }
            state.running = true
            return true
        }
        guard startsThread else { return }
        let thread = Thread { [self] in run() }
        thread.name = "Worker execution"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
    }

    var isRunning: Bool { state.withLock(\.running) }

    private func run() {
        while let operation = state.withLock({ state -> (@Sendable () -> Void)? in
            guard !state.work.isEmpty else {
                state.running = false
                return nil
            }
            return state.work.take()
        }) {
            autoreleasepool(invoking: operation)
        }
    }
}
