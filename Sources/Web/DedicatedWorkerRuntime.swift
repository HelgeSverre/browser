import Dispatch
import Foundation
import JavaScript
import Synchronization

/// The observable result of one task executed in a dedicated worker realm.
///
/// JavaScript values never cross the worker boundary. Structured messages will
/// use the realm-independent representation owned by the structured-clone
/// layer.
package enum DedicatedWorkerTaskResult: Sendable, Equatable {
    case value(String)
    case failure(JSError)
    case terminated
}

/// Resource bounds for an isolated worker realm and its host task queue.
package struct DedicatedWorkerLimits: Sendable, Equatable {
    package var execution: JSExecutionLimits
    package var maximumPendingTasks: Int
    package var maximumMicrotaskCheckpointsPerTask: Int

    package init(
        execution: JSExecutionLimits = .webContent,
        maximumPendingTasks: Int = 64,
        maximumMicrotaskCheckpointsPerTask: Int = 64
    ) {
        self.execution = execution
        self.maximumPendingTasks = maximumPendingTasks
        self.maximumMicrotaskCheckpointsPerTask = maximumMicrotaskCheckpointsPerTask
    }
}

/// A bounded, isolated JavaScript realm with a dedicated host execution path.
///
/// This is the execution and lifetime boundary for dedicated workers. It does
/// not expose browser globals, resource loading, or message serialization.
package final class DedicatedWorkerRuntime: @unchecked Sendable {
    private enum Lifecycle { case active, closing, terminated }

    private struct Work {
        let source: String
        let finish: @Sendable (DedicatedWorkerTaskResult) -> Void
    }

    private struct State {
        var lifecycle: Lifecycle = .active
        var work: [Work] = []
        var draining = false
        var executing = false
    }

    // All access to the context, including teardown, is confined to the serial queue.
    private final class Realm: @unchecked Sendable {
        private let limits: DedicatedWorkerLimits
        private var context: JSContext?
        private var closeRequested = false

        init(limits: DedicatedWorkerLimits) {
            self.limits = limits
        }

        func execute(_ source: String, stopped: @escaping @Sendable () -> Bool) -> DedicatedWorkerTaskResult {
            guard !closeRequested else { return .terminated }
            let context = context ?? makeContext(stopped: stopped)
            do {
                let value = try context.evaluate(source)
                for _ in 0..<max(0, limits.maximumMicrotaskCheckpointsPerTask) {
                    guard !stopped() else { return .terminated }
                    guard !closeRequested else { break }
                    let checkpoint = try context.performMicrotaskCheckpoint()
                    if let error = checkpoint.uncaughtErrors.first { return .failure(error) }
                    if checkpoint.pendingJobs == 0 { return .value(value.description) }
                }
                return closeRequested
                    ? .value(value.description)
                    : .failure(.budgetExceeded("maximum worker microtask checkpoints reached"))
            } catch let error as JSError {
                return .failure(error)
            } catch {
                return .failure(.host(String(describing: error)))
            }
        }

        var didClose: Bool { closeRequested }

        func invalidate() {
            context?.invalidate()
            context = nil
        }

        private func makeContext(stopped: @escaping @Sendable () -> Bool) -> JSContext {
            let context = JSContext(limits: limits.execution)
            context.setInterruptionCheck(stopped)
            context.setGlobal("self", value: .object(context.globalObject))
            context.setHostFunction("close") { [weak self] _ in
                self?.closeRequested = true
                return .undefined
            }
            self.context = context
            return context
        }
    }

    private let limits: DedicatedWorkerLimits
    private let queue = DispatchQueue(label: "browser.dedicated-worker")
    private let state = Mutex(State())
    private let realm: Realm

    package init(limits: DedicatedWorkerLimits = .init()) {
        self.limits = limits
        realm = Realm(limits: limits)
    }

    deinit {
        let retainedRealm = realm
        queue.async { retainedRealm.invalidate() }
    }

    /// Schedules a task without moving JavaScript objects across realms.
    package func run(_ source: String) async -> DedicatedWorkerTaskResult {
        await withCheckedContinuation { continuation in
            let work = Work(source: source) { result in
                continuation.resume(returning: result)
            }
            let disposition = state.withLock { state -> Submission in
                guard state.lifecycle == .active else { return .terminated }
                guard state.work.count < limits.maximumPendingTasks else { return .full }
                state.work.append(work)
                guard !state.draining else { return .accepted }
                state.draining = true
                return .schedule
            }
            switch disposition {
            case .schedule:
                queue.async { self.drain() }
            case .accepted:
                break
            case .full:
                continuation.resume(
                    returning: .failure(.budgetExceeded("maximum pending worker tasks reached"))
                )
            case .terminated:
                continuation.resume(returning: .terminated)
            }
        }
    }

    /// Requests shutdown without waiting for the worker thread.
    package func terminate() {
        let shouldSchedule = state.withLock { state -> Bool in
            guard state.lifecycle == .active else { return false }
            state.lifecycle = .closing
            guard !state.draining else { return false }
            state.draining = true
            return true
        }
        if shouldSchedule { queue.async { self.drain() } }
    }

    package var isExecuting: Bool { state.withLock { $0.executing } }

    package var pendingTaskCount: Int { state.withLock { $0.work.count } }

    private enum Submission { case schedule, accepted, full, terminated }

    private enum Next {
        case work(Work)
        case terminate([Work])
        case idle
    }

    private func drain() {
        while true {
            switch next() {
            case .work(let work):
                let result = realm.execute(work.source) { [weak self] in
                    self?.state.withLock { $0.lifecycle != .active } ?? true
                }
                let interrupted = state.withLock { state in
                    guard state.lifecycle == .active else { return true }
                    if realm.didClose { state.lifecycle = .closing }
                    return false
                }
                work.finish(interrupted ? .terminated : result)
            case .terminate(let abandoned):
                realm.invalidate()
                for work in abandoned { work.finish(.terminated) }
                return
            case .idle:
                return
            }
        }
    }

    private func next() -> Next {
        state.withLock { state in
            if state.lifecycle != .active {
                let abandoned = state.work
                state.work.removeAll(keepingCapacity: false)
                state.lifecycle = .terminated
                state.draining = false
                state.executing = false
                return .terminate(abandoned)
            }
            guard !state.work.isEmpty else {
                state.draining = false
                state.executing = false
                return .idle
            }
            state.executing = true
            return .work(state.work.removeFirst())
        }
    }

}
