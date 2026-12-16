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
    package var maximumSourceLength: Int
    package var maximumTokens: Int
    package var maximumSteps: Int
    package var maximumPendingTasks: Int
    package var maximumMicrotaskCheckpointsPerTask: Int

    package init(
        maximumSourceLength: Int = 1_000_000,
        maximumTokens: Int = 100_000,
        maximumSteps: Int = 1_000_000,
        maximumPendingTasks: Int = 64,
        maximumMicrotaskCheckpointsPerTask: Int = 64
    ) {
        self.maximumSourceLength = maximumSourceLength
        self.maximumTokens = maximumTokens
        self.maximumSteps = maximumSteps
        self.maximumPendingTasks = maximumPendingTasks
        self.maximumMicrotaskCheckpointsPerTask = maximumMicrotaskCheckpointsPerTask
    }

    fileprivate var executionLimits: JSExecutionLimits {
        JSExecutionLimits(
            maximumSourceLength: maximumSourceLength,
            maximumTokens: maximumTokens,
            maximumSteps: maximumSteps
        )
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

    private final class Realm: @unchecked Sendable {
        private let limits: DedicatedWorkerLimits
        private var context: JSContext?
        private var closeRequested = false

        init(limits: DedicatedWorkerLimits) {
            self.limits = limits
        }

        func execute(_ source: String) -> DedicatedWorkerTaskResult {
            guard !closeRequested else { return .terminated }
            let context = context ?? makeContext()
            do {
                let value = try context.evaluate(source)
                for _ in 0..<limits.maximumMicrotaskCheckpointsPerTask {
                    guard !closeRequested else { break }
                    let checkpoint = try context.performMicrotaskCheckpoint()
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

        func takeCloseRequest() -> Bool { closeRequested }

        func invalidate() {
            context?.invalidate()
            context = nil
        }

        private func makeContext() -> JSContext {
            let context = JSContext(limits: limits.executionLimits)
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
                queue.async { [weak self] in self?.drain() }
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
        if shouldSchedule { queue.async { [weak self] in self?.drain() } }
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
                let result = realm.execute(work.source)
                if realm.takeCloseRequest() { requestClose() }
                work.finish(result)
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

    private func requestClose() {
        state.withLock { state in
            if state.lifecycle == .active { state.lifecycle = .closing }
        }
    }
}
