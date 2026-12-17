import Dispatch
import Foundation
import JavaScript
import Networking
import Synchronization
import WebAssemblyBindings

/// The observable result of one task executed in a dedicated worker realm.
///
/// JavaScript objects stay in the realm that created them.
package enum DedicatedWorkerTaskResult: Sendable, Equatable {
    case value(String)
    case failure(JSError)
    case terminated
}

package enum DedicatedWorkerEvent: Sendable, Equatable {
    case message(JSStructuredClone)
    case startupError
    case scriptError(ScriptErrorInfo)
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
/// The realm and its module map stay on one serial queue.
package final class DedicatedWorkerRuntime: @unchecked Sendable {
    private enum Lifecycle { case active, closing, terminated }

    private enum WorkKind {
        case evaluate(@Sendable (JSContext) throws -> JSValue)
        case message(JSStructuredClone)
    }

    private enum TaskSource { case host, module }

    private struct Work {
        let kind: WorkKind
        let source: TaskSource?
        let finish: @Sendable (DedicatedWorkerTaskResult) -> Void
    }

    private struct State {
        var lifecycle: Lifecycle = .active
        var work: [Work] = []
        var queuedSources: Set<TaskSource> = []
        var draining = false
        var executing = false
    }

    // All access to the context, including teardown, is confined to the serial queue.
    private final class Realm: @unchecked Sendable {
        private let limits: DedicatedWorkerLimits
        private let isSecureContext: Bool
        private var context: JSContext?
        private var closeRequested = false
        private var reportingError = false
        private var events: WorkerEvents?
        private var textEncoding: TextEncodingInstaller?
        private var webAssembly: WebAssemblyHost?
        private let clock = PerformanceClock()
        private var performance: PerformanceTimeline?
        private let timers = ScriptTimers(now: { .now })
        private let fetches = ScriptFetches()
        private var session: BrowserSession?
        private var alarm: Task<Void, Error>?
        private var alarmDeadline: ContinuousClock.Instant?
        var modules: WorkerModuleLoader?
        private let emit: @Sendable (DedicatedWorkerEvent) throws -> Void

        init(
            limits: DedicatedWorkerLimits,
            isSecureContext: Bool,
            emit: @escaping @Sendable (DedicatedWorkerEvent) throws -> Void
        ) {
            self.isSecureContext = isSecureContext
            self.limits = limits
            self.emit = emit
        }

        func execute(_ evaluate: (JSContext) throws -> JSValue, stopped: @escaping @Sendable () -> Bool)
            -> DedicatedWorkerTaskResult
        {
            guard !closeRequested else { return .terminated }
            let context = context ?? makeContext(stopped: stopped)
            do {
                let value = try evaluate(context)
                return try finish(value.description, in: context, stopped: stopped)
            } catch let error as JSError {
                return .failure(error)
            } catch {
                return .failure(.host(String(describing: error)))
            }
        }

        private func finish(_ result: String, in context: JSContext, stopped: () -> Bool) throws
            -> DedicatedWorkerTaskResult
        {
            for _ in 0..<max(0, limits.maximumMicrotaskCheckpointsPerTask) {
                if stopped() { return .terminated }
                if closeRequested { return .value(result) }
                var failure: JSError?
                let checkpoint = try context.withExceptionCapture { take in
                    try context.performMicrotaskCheckpoint { error in
                        if modules != nil, let value = take() {
                            report(value)
                        } else if failure == nil {
                            failure = error
                        }
                    }
                }
                if let failure { return .failure(failure) }
                if checkpoint.pendingJobs == 0 { return .value(result) }
            }
            return .failure(.budgetExceeded("Maximum worker microtask checkpoints reached"))
        }

        var didClose: Bool { closeRequested }

        func deliver(_ clone: JSStructuredClone, stopped: @escaping @Sendable () -> Bool)
            -> DedicatedWorkerTaskResult
        {
            guard !closeRequested, !stopped(), let context else { return .terminated }
            do {
                try events?.deliver(clone, in: context)
                return try finish("undefined", in: context, stopped: stopped)
            } catch let error as JSError {
                return .failure(error)
            } catch {
                return .failure(.host(String(describing: error)))
            }
        }

        /// Error listeners run synchronously in the worker, before the next
        /// listener or microtask. Only the uncanceled report leaves this realm.
        func report(_ value: JSValue) {
            guard !reportingError, let events else { return }
            reportingError = true
            defer { reportingError = false }
            let position = context?.takeExceptionDetails()?.frames.lazy.compactMap(\.position).first
            let source = if let modules { modules.errorSource(position) } else { position?.address ?? "" }
            let info: ScriptErrorInfo
            let error: JSValue
            if let filename = source {
                let message: String
                switch value.inspection {
                case .error(let name, let text):
                    message = text.map { name + ": " + jsDisplayText($0) } ?? name
                case .string(let text): message = jsDisplayText(text)
                case .object, .array, .function, .proxy: message = "Uncaught exception"
                default: message = jsDisplayText(value.description)
                }
                info = ScriptErrorInfo(
                    message: message,
                    filename: filename,
                    line: UInt32(clamping: position?.line ?? 0),
                    column: UInt32(clamping: position?.column ?? 0)
                )
                error = value
            } else {
                info = ScriptErrorInfo(message: "Script error.", filename: "", line: 0, column: 0)
                error = .null
            }
            if (try? events.dispatchError(info, error: error)) == true {
                try? emit(.scriptError(info))
            }
        }

        func reportFailure(_ error: JSError) {
            try? emit(
                .scriptError(ScriptErrorInfo(message: error.description, filename: "", line: 0, column: 0))
            )
        }

        func installFetch(for script: WorkerScript, in context: JSContext) {
            session = script.session
            fetches.install(in: context, referrerPolicy: script.policy.referrerPolicy) {
                [base = script.base, policy = script.policy] in
                (base, { URLRecord.parse(base.absoluteString) }, policy)
            }
        }

        /// Recheck after every task, including its microtask checkpoint. Only
        /// the wake signal leaves the realm, never the callback or promise.
        func schedule(_ wake: @escaping @Sendable () -> Void) {
            if let session, fetches.hasPending {
                fetches.observe(wake)
                fetches.startPending(session: session, now: timers.now)
            }
            let deadline = timers.nextDeadline
            if alarmDeadline != deadline {
                alarm?.cancel()
                alarmDeadline = deadline
                if let deadline, deadline > .now {
                    alarm = Task {
                        try await Task.sleep(until: deadline, clock: .continuous)
                        wake()
                    }
                }
            }
            if timers.isDue || fetches.nextDeadline != nil { wake() }
        }

        func runReadyTask(in context: JSContext) throws {
            if try !fetches.deliver(before: timers.nextDeadline, in: context) {
                _ = try context.reportingExceptions(to: report) {
                    try timers.runNext(in: context)
                    return .undefined
                }
            }
        }

        func invalidate() {
            alarm?.cancel()
            alarm = nil
            timers.cancelAll()
            fetches.cancelAll()
            session = nil
            modules = nil
            events = nil
            textEncoding = nil
            webAssembly = nil
            performance = nil
            context?.invalidate()
            context = nil
        }

        private func makeContext(stopped: @escaping @Sendable () -> Bool) -> JSContext {
            let context = JSContext(limits: limits.execution, redactThrownValues: true)
            context.enableSourceTracking()
            context.setInterruptionCheck(stopped)
            DOMException.install(in: context)
            textEncoding = TextEncodingInstaller(context: context)
            webAssembly = WebAssemblyHost(
                context: context,
                consumeResponse: ScriptResponse.consumeWebAssembly
            )
            let interfaces = EventInterfaces(context: context, clock: clock, isWindow: false)
            interfaces.reportThrownValue = { [weak self] in self?.report($0) }
            interfaces.reportException = { [weak self] error in
                if let error = error as? JSError { self?.reportFailure(error) }
            }
            performance = PerformanceTimeline(
                context: context,
                events: interfaces,
                clock: clock,
                isWindow: false
            )
            let scope = context.installHostInterface(
                "WorkerGlobalScope",
                inheriting: interfaces.targetPrototype
            )
            context.installGlobalInterface("DedicatedWorkerGlobalScope", inheriting: scope)
            WebGlobals.install(in: context, isSecureContext: isSecureContext)
            Navigator.worker.install(in: context)
            URLBindings.install(in: context)
            fetches.installStreams(in: context, events: interfaces)
            timers.install(in: context)
            events = WorkerEvents(object: context.globalObject, events: interfaces)
            context.setGlobal("self", value: .object(context.globalObject))
            context.setHostFunction("close") { [weak self] _ in
                self?.closeRequested = true
                return .undefined
            }
            context.installStructuredClone()
            context.setHostFunction("postMessage") { [weak self] arguments in
                guard let self, let context = self.context else {
                    throw JSError.host("worker context is closed")
                }
                try context.cloneMessage(arguments) { clone in try self.emit(.message(clone)) }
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
    private let onClose: @Sendable () -> Void

    package init(
        limits: DedicatedWorkerLimits = .init(),
        isSecureContext: Bool = false,
        onClose: @escaping @Sendable () -> Void = {},
        emit: @escaping @Sendable (DedicatedWorkerEvent) throws -> Void = { _ in }
    ) {
        self.limits = limits
        self.onClose = onClose
        realm = Realm(limits: limits, isSecureContext: isSecureContext, emit: emit)
    }

    deinit {
        let retainedRealm = realm
        queue.async { retainedRealm.invalidate() }
    }

    /// Schedules a task without moving JavaScript objects across realms.
    package func run(_ source: String) async -> DedicatedWorkerTaskResult {
        await evaluate { try $0.evaluate(source) }
    }

    func run(_ script: WorkerScript) async -> DedicatedWorkerTaskResult {
        await evaluate { [weak self, realm, limits] context in
            realm.installFetch(for: script, in: context)
            let modules = WorkerModuleLoader(
                context: context,
                script: script,
                capacity: limits.maximumPendingTasks
            ) { [weak self] reply in
                self?.resumeImport(reply)
            }
            realm.modules = modules
            return try modules.execute(report: realm.report)
        }
    }

    private func evaluate(_ operation: @escaping @Sendable (JSContext) throws -> JSValue) async
        -> DedicatedWorkerTaskResult
    {
        await withCheckedContinuation { continuation in
            let work = Work(kind: .evaluate(operation), source: nil) { result in
                continuation.resume(returning: result)
            }
            switch submit(work) {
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

    package func post(_ clone: JSStructuredClone) throws {
        if case .full = submit(event(.message(clone))) {
            throw JSError.budgetExceeded("Maximum pending worker tasks reached")
        }
    }

    private func wake() {
        _ = submit(
            event(
                .evaluate { [realm] context in
                    try realm.runReadyTask(in: context)
                    return .undefined
                },
                source: .host
            )
        )
    }

    private func resumeImport(_ reply: WorkerModuleLoader.Reply?) {
        let work = event(
            .evaluate { [realm] _ in
                try realm.modules?.advance(reply)
                return .undefined
            },
            source: .module
        )
        _ = submit(work)
    }

    private func event(_ kind: WorkKind, source: TaskSource? = nil) -> Work {
        Work(kind: kind, source: source) { [realm] result in
            if case .failure(let error) = result { realm.reportFailure(error) }
        }
    }

    private func submit(_ work: Work) -> Submission {
        state.withLock { state -> Submission in
            guard state.lifecycle == .active else { return .terminated }
            // Reserve one slot for the sole module reply and one for a
            // coalesced timer/fetch wake. Owner messages cannot starve either.
            if let source = work.source {
                guard state.queuedSources.insert(source).inserted else { return .accepted }
            } else if state.work.count - state.queuedSources.count >= limits.maximumPendingTasks {
                return .full
            }
            state.work.append(work)
            guard !state.draining else { return .accepted }
            state.draining = true
            queue.async { self.drain() }
            return .accepted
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

    private enum Submission { case accepted, full, terminated }

    private enum Next {
        case work(Work)
        case terminate([Work])
        case idle
    }

    private func drain() {
        while true {
            switch next() {
            case .work(let work):
                let result: DedicatedWorkerTaskResult
                switch work.kind {
                case .evaluate(let operation):
                    result = realm.execute(operation) { [weak self] in
                        self?.state.withLock { $0.lifecycle != .active } ?? true
                    }
                case .message(let clone):
                    result = realm.deliver(clone) { [weak self] in
                        self?.state.withLock { $0.lifecycle != .active } ?? true
                    }
                }
                let interrupted = state.withLock { state in
                    guard state.lifecycle == .active else { return true }
                    if realm.didClose { state.lifecycle = .closing }
                    return false
                }
                if !interrupted && !realm.didClose {
                    realm.schedule { [weak self] in self?.wake() }
                }
                work.finish(interrupted ? .terminated : result)
            case .terminate(let abandoned):
                realm.invalidate()
                onClose()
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
            let work = state.work.removeFirst()
            if let source = work.source { state.queuedSources.remove(source) }
            return .work(work)
        }
    }

}
