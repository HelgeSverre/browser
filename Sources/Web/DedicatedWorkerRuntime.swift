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
    /// The script did not load or parse. The page sees a plain event, the console the reason.
    case startupError(String)
    case scriptError(ScriptErrorInfo)
}

/// An isolated JavaScript realm with a dedicated host execution path.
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
        private let limits: JSExecutionLimits
        private let isSecureContext: Bool
        private let allowsHighEntropyValues: Bool
        private let storageKey: LocalStorage.Key
        private let console: PageConsole
        private var context: JSContext?
        private var closeRequested = false
        private var reportingError = false
        private var events: WorkerEvents?
        private var promiseRejections: ScriptPromiseRejectionTracker?
        private var workers: WorkerHost?
        private var textEncoding: TextEncodingInstaller?
        private var webAssembly: LazyWebAssembly?
        private var canvases: CanvasRealm?
        private let clock = PerformanceClock()
        private let midi = ScriptMIDI()
        private let midiScope: UUID
        private let hasDocumentOwner: @Sendable () -> Bool
        private lazy var animationFrames = ScriptAnimationFrames(clock: clock, supported: hasDocumentOwner)
        private var performance: PerformanceTimeline?
        private var trustedTypes: ScriptTrustedTypes?
        private let timers = ScriptTimers(now: { .now })
        private let fetches = ScriptFetches()
        private var session: BrowserSession?
        private var alarm: Task<Void, Error>?
        private var alarmDeadline: ContinuousClock.Instant?
        var modules: WorkerModuleLoader?
        private let emit: @Sendable (DedicatedWorkerEvent) throws -> Void

        init(
            limits: JSExecutionLimits,
            isSecureContext: Bool,
            allowsHighEntropyValues: Bool,
            storageKey: LocalStorage.Key,
            midiScope: UUID,
            console: PageConsole,
            hasDocumentOwner: @escaping @Sendable () -> Bool,
            emit: @escaping @Sendable (DedicatedWorkerEvent) throws -> Void
        ) {
            self.isSecureContext = isSecureContext
            self.allowsHighEntropyValues = allowsHighEntropyValues
            self.storageKey = storageKey
            self.midiScope = midiScope
            self.console = console
            self.hasDocumentOwner = hasDocumentOwner
            self.limits = limits
            self.emit = emit
        }

        func execute(_ evaluate: (JSContext) throws -> JSValue, stopped: @escaping @Sendable () -> Bool)
            -> DedicatedWorkerTaskResult
        {
            guard !closeRequested else { return .terminated }
            do {
                let context = try context ?? makeContext(stopped: stopped)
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
            try checkpoint(in: context, stopped: stopped)
            canvases?.sendFrames()
            return stopped() ? .terminated : .value(result)
        }

        private func checkpoint(in context: JSContext, stopped: () -> Bool) throws {
            while !stopped(), !closeRequested, promiseRejections?.isNotifying != true {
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
                if let failure { throw failure }
                if checkpoint.pendingJobs == 0 || checkpoint.jobsRun == 0 {
                    if promiseRejections?.hasPending == true {
                        promiseRejections?.notify()
                        continue
                    }
                    return
                }
            }
        }

        var didClose: Bool { closeRequested }

        func deliver(_ clone: JSStructuredClone, stopped: @escaping @Sendable () -> Bool)
            -> DedicatedWorkerTaskResult
        {
            guard !closeRequested, !stopped(), let context else { return .terminated }
            do {
                try events?.deliver(clone)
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
            report(value, allowMuting: true)
        }

        func report(_ value: JSValue, allowMuting: Bool) {
            guard !reportingError, let events else { return }
            reportingError = true
            defer { reportingError = false }
            let position =
                allowMuting
                ? context?.takeExceptionDetails()?.frames.lazy.compactMap(\.position).first
                : nil
            let source: String? =
                if !allowMuting {
                    modules?.baseAddress ?? ""
                } else if let modules {
                    modules.errorSource(position)
                } else {
                    position?.address ?? ""
                }
            let info: ScriptErrorInfo
            let error: JSValue
            if let filename = source {
                info = .describe(value, filename: filename, position: position)
                error = value
            } else {
                info = .muted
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

        func installHosts(for script: WorkerScript, in context: JSContext) {
            session = script.session
            trustedTypes?.policy = { [policy = script.policy] in policy }
            trustedTypes?.documentURL = { [url = script.base] in url.absoluteString }
            workers?.install(
                base: script.base,
                client: script.client,
                policy: { [policy = script.policy] in policy },
                loader: script.loader,
                includeSharedWorker: false
            )
            fetches.install(in: context, isWindow: false, referrerPolicy: script.policy.referrerPolicy) {
                [base = script.base, client = script.client, policy = script.policy] in
                (client, { URLRecord.parse(base.absoluteString) }, policy)
            }
        }

        /// Recheck after every task, including its microtask checkpoint. Only
        /// the wake signal leaves the realm, never the callback or promise.
        func schedule(_ wake: @escaping @Sendable () -> Void) {
            if let session, fetches.hasPending {
                fetches.observe(wake)
                fetches.startPending(session: session, now: timers.now)
            }
            midi.observe(wake)
            let deadline = [
                timers.nextDeadline, fetches.nextDeadline, animationFrames.nextDeadline, midi.nextDeadline,
            ]
            .compactMap { $0 }.min()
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
            workers?.observe(wake)
            if let session { workers?.startPending(session: session) }
            if deadline.map({ $0 <= .now }) == true || workers?.hasEvents == true { wake() }
        }

        func runReadyTask(in context: JSContext) throws {
            if let ready = midi.nextDeadline, ready <= clock.now(),
                timers.nextDeadline.map({ ready <= $0 }) ?? true,
                fetches.nextDeadline.map({ ready <= $0 }) ?? true
            {
                midi.deliver(before: ready)
                return
            }
            if let events, let frame = animationFrames.nextDeadline, frame <= clock.now(),
                timers.nextDeadline.map({ frame < $0 }) ?? true,
                fetches.nextDeadline.map({ frame < $0 }) ?? true
            {
                animationFrames.run(in: context, events: events.interfaces)
                return
            }
            if try !fetches.deliver(before: timers.nextDeadline, in: context) {
                if !timers.isDue, try workers?.deliverNext() == true { return }
                _ = try context.reportingExceptions(to: report) {
                    try timers.runNext(in: context)
                    return .undefined
                }
            }
        }

        func invalidate() {
            alarm?.cancel()
            alarm = nil
            animationFrames.cancelAll()
            midi.cancelAll()
            timers.cancelAll()
            fetches.cancelAll()
            session = nil
            modules = nil
            workers?.close()
            workers = nil
            promiseRejections?.close()
            promiseRejections = nil
            events = nil
            textEncoding = nil
            webAssembly = nil
            canvases = nil
            performance = nil
            trustedTypes = nil
            context?.invalidate()
            context = nil
        }

        private func makeContext(stopped: @escaping @Sendable () -> Bool) throws -> JSContext {
            let context = JSContext(limits: limits, redactThrownValues: true)
            try console.install(in: context)
            context.setInterruptionCheck(stopped)
            let interfaces = EventInterfaces(context: context, clock: clock, isWindow: false)
            // Native events return to an empty script stack after each listener.
            // Nested dispatch returns to the calling script first.
            interfaces.afterCallback = { [weak self, weak context, weak interfaces] in
                guard let self, let context, !context.isExecuting, !reportingError else { return }
                do {
                    try checkpoint(in: context, stopped: stopped)
                } catch {
                    interfaces?.reportException(error)
                }
            }
            interfaces.reportThrownValue = { [weak self] in self?.report($0) }
            interfaces.reportException = { [weak self] error in
                if let error = error as? JSError { self?.reportFailure(error) }
            }
            let scope = context.installHostInterface(
                "WorkerGlobalScope",
                inheriting: interfaces.targetPrototype
            )
            context.installGlobalInterface("DedicatedWorkerGlobalScope", inheriting: scope)
            let rectangles = RectangleInterfaces.install(in: context)
            let shared = WebGlobals.installShared(
                in: context,
                rectanglePrototype: rectangles.mutable,
                events: interfaces,
                clock: clock,
                fetches: fetches,
                timers: timers,
                isWindow: false,
                isSecureContext: isSecureContext,
                allowsHighEntropyValues: allowsHighEntropyValues
            )
            canvases = CanvasRealm(
                in: context,
                events: interfaces,
                matrixPrototype: shared.matrixPrototype,
                blobPrototype: fetches.bodyPrototypes!.blob,
                isWindow: false
            )
            textEncoding = shared.textEncoding
            webAssembly = shared.webAssembly
            performance = shared.performance
            trustedTypes = shared.trustedTypes
            animationFrames.install(in: context)
            events = WorkerEvents(
                global: context.globalObject,
                events: interfaces,
                handlers: ["unhandledrejection", "rejectionhandled"]
            )
            promiseRejections = ScriptPromiseRejectionTracker(
                events: interfaces,
                receiver: context.globalObject,
                taskOwner: context.globalObject,
                timers: timers,
                reportException: { [weak self] error in
                    self?.reportFailure(error as? JSError ?? .host(String(describing: error)))
                },
                reportUnhandled: { [weak self] rejection in self?.console.record(rejection) }
            )
            context.promiseRejectionTracker = { [weak self, weak context] event in
                guard let self, let context else { return }
                self.promiseRejections?.track(
                    event,
                    report: { PageConsole.Rejection($0, frames: context.rejectionFrames) }
                )
            }
            // Check the whole owner chain when a child requests or delivers
            // a frame, even while asynchronous worker teardown is in flight.
            workers = WorkerHost(
                context: context,
                events: interfaces,
                hasDocumentOwner: { [hasDocumentOwner] in !stopped() && hasDocumentOwner() }
            ) { [weak self] info in
                try? self?.emit(.scriptError(info))
            }
            context.setGlobal("self", value: .object(context.globalObject))
            context.globalObject["reportError"] = .object(
                context.makeHostFunction("reportError", length: 1) { [weak self] arguments in
                    guard let value = arguments.first else {
                        throw JSError.type("reportError requires 1 argument")
                    }
                    self?.report(value, allowMuting: false)
                    return .undefined
                }
            )
            context.setHostFunction("close") { [weak self] _ in
                self?.closeRequested = true
                self?.animationFrames.cancelAll()
                self?.events?.ports.closing = true
                return .undefined
            }
            interfaces.ports.storageKey = storageKey
            if isSecureContext { midi.install(events: interfaces, timers: timers, scope: midiScope) }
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

    private let executor = WorkerExecutor()
    private let state = Mutex(State())
    private let realm: Realm
    private let onClose: @Sendable () -> Void

    package init(
        limits: JSExecutionLimits = .init(),
        isSecureContext: Bool = false,
        allowsHighEntropyValues: Bool = true,
        storageKey: LocalStorage.Key = .init(),
        midiScope: UUID = UUID(),
        console: PageConsole? = nil,
        hasDocumentOwner: @escaping @Sendable () -> Bool = { false },
        onClose: @escaping @Sendable () -> Void = {},
        emit: @escaping @Sendable (DedicatedWorkerEvent) throws -> Void = { _ in }
    ) {
        self.onClose = onClose
        realm = Realm(
            limits: limits,
            isSecureContext: isSecureContext,
            allowsHighEntropyValues: allowsHighEntropyValues,
            storageKey: storageKey,
            midiScope: midiScope,
            console: console ?? PageConsole(),
            hasDocumentOwner: hasDocumentOwner,
            emit: emit
        )
    }

    deinit {
        let retainedRealm = realm
        executor.submit { retainedRealm.invalidate() }
    }

    /// Schedules a task without moving JavaScript objects across realms.
    package func run(_ source: String) async -> DedicatedWorkerTaskResult {
        await evaluate { try $0.evaluate(source) }
    }

    func run(_ script: WorkerScript) async -> DedicatedWorkerTaskResult {
        await evaluate { [weak self, realm] context in
            realm.installHosts(for: script, in: context)
            let modules = WorkerModuleLoader(
                context: context,
                script: script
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
            if !submit(work) { continuation.resume(returning: .terminated) }
        }
    }

    package func post(_ clone: JSStructuredClone) {
        _ = submit(event(.message(clone)))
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

    private func resumeImport(_ reply: ModuleMap.Reply?) {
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

    private func submit(_ work: Work) -> Bool {
        state.withLock { state in
            guard state.lifecycle == .active else { return false }
            // Coalesce wakeups while a task from this source is already queued.
            if let source = work.source, !state.queuedSources.insert(source).inserted { return true }
            state.work.append(work)
            guard !state.draining else { return true }
            state.draining = true
            scheduleDrain()
            return true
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
        if shouldSchedule { scheduleDrain() }
    }

    package var isExecuting: Bool { state.withLock { $0.executing } }

    package var pendingTaskCount: Int { state.withLock { $0.work.count } }

    var hasWorkerThread: Bool { executor.isRunning }

    private func scheduleDrain() {
        executor.submit { [self] in drain() }
    }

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
