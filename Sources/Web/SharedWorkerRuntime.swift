import DOM
import Foundation
import JavaScript
import Networking
import Synchronization
import WebAssemblyBindings

/// Partitioned identity for a SharedWorker (HTML §10.2.6.2): storage key (session + origin),
/// canonical script URL, and worker name.
struct SharedWorkerKey: Hashable, Sendable {
    let storageKey: LocalStorage.Key
    let url: String
    let name: String
}

/// An isolated JavaScript realm for a `SharedWorkerGlobalScope` running on one serial queue.
final class SharedWorkerRuntime: @unchecked Sendable {
    private enum Lifecycle { case active, closing, terminated }

    private enum WorkKind {
        case evaluate(@Sendable (JSContext) throws -> JSValue)
        case connect(PortQueue)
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

    // All access to the JSContext and realm objects is confined to the serial queue.
    private final class Realm: @unchecked Sendable {
        private let limits: JSExecutionLimits
        private let isSecureContext: Bool
        private let allowsHighEntropyValues: Bool
        private let storageKey: LocalStorage.Key
        private let console: PageConsole
        private var context: JSContext?
        private var closeRequested = false
        private var reportingError = false
        private var interfaces: EventInterfaces?
        private var promiseRejections: ScriptPromiseRejectionTracker?
        private var workers: WorkerHost?
        private var textEncoding: TextEncodingInstaller?
        private var webAssembly: LazyWebAssembly?
        private var canvases: CanvasRealm?
        private let clock = PerformanceClock()
        private let midi = ScriptMIDI()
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

        init(
            limits: JSExecutionLimits,
            isSecureContext: Bool,
            allowsHighEntropyValues: Bool,
            storageKey: LocalStorage.Key,
            console: PageConsole,
            hasDocumentOwner: @escaping @Sendable () -> Bool
        ) {
            self.limits = limits
            self.isSecureContext = isSecureContext
            self.allowsHighEntropyValues = allowsHighEntropyValues
            self.storageKey = storageKey
            self.console = console
            self.hasDocumentOwner = hasDocumentOwner
        }

        var didClose: Bool { closeRequested }

        func execute(
            _ evaluate: (JSContext) throws -> JSValue,
            stopped: @escaping @Sendable () -> Bool
        ) -> DedicatedWorkerTaskResult {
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

        func connect(
            _ queue: PortQueue,
            stopped: @escaping @Sendable () -> Bool
        ) -> DedicatedWorkerTaskResult {
            guard !closeRequested, !stopped(), let context, let interfaces else {
                queue.disconnect()
                return .terminated
            }
            do {
                let port = interfaces.ports.adopt(queue)
                try interfaces.dispatchMessage(
                    "connect",
                    on: context.globalObject,
                    data: .null,
                    origin: "",
                    source: .object(port),
                    ports: [.object(port)]
                )
                return try finish("undefined", in: context, stopped: stopped)
            } catch let error as JSError {
                return .failure(error)
            } catch {
                return .failure(.host(String(describing: error)))
            }
        }

        private func finish(
            _ result: String,
            in context: JSContext,
            stopped: () -> Bool
        ) throws -> DedicatedWorkerTaskResult {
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

        func report(_ value: JSValue) {
            report(value, allowMuting: true)
        }

        func report(_ value: JSValue, allowMuting: Bool) {
            guard !reportingError, let interfaces, let context else { return }
            reportingError = true
            defer { reportingError = false }
            let position =
                allowMuting
                ? context.takeExceptionDetails()?.frames.lazy.compactMap(\.position).first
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
            if (try? interfaces.dispatchError(info, on: context.globalObject, error: error)) == true {
                console.append(
                    .error,
                    .exception,
                    info.message,
                    position: info.filename.isEmpty
                        ? nil
                        : .init(address: info.filename, line: Int(info.line), column: Int(info.column))
                )
            }
        }

        func reportFailure(_ error: JSError) {
            console.append(.error, .exception, error.description)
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
            if let interfaces, let frame = animationFrames.nextDeadline, frame <= clock.now(),
                timers.nextDeadline.map({ frame < $0 }) ?? true,
                fetches.nextDeadline.map({ frame < $0 }) ?? true
            {
                animationFrames.run(in: context, events: interfaces)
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
            interfaces = nil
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
            context.installGlobalInterface("SharedWorkerGlobalScope", inheriting: scope)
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

            // HTML §10.2.4: SharedWorkerGlobalScope exposes onconnect, onerror, and rejection handlers.
            let globalTarget = DOMEventTarget()
            context.globalObject.hostState = globalTarget
            for type in ["connect", "error", "unhandledrejection", "rejectionhandled"] {
                interfaces.listeners.installHandler(type, on: context.globalObject, target: globalTarget)
            }
            self.interfaces = interfaces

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
            workers = WorkerHost(
                context: context,
                events: interfaces,
                hasDocumentOwner: { [hasDocumentOwner] in !stopped() && hasDocumentOwner() }
            )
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
                self?.interfaces?.ports.closing = true
                return .undefined
            }
            interfaces.ports.storageKey = storageKey
            if isSecureContext { midi.install(events: interfaces, timers: timers) }
            self.context = context
            return context
        }
    }

    private let executor = WorkerExecutor()
    private let state = Mutex(State())
    private let realm: Realm
    private let onClose: @Sendable () -> Void

    init(
        limits: JSExecutionLimits = .init(),
        isSecureContext: Bool = false,
        allowsHighEntropyValues: Bool = true,
        storageKey: LocalStorage.Key = .init(),
        console: PageConsole? = nil,
        hasDocumentOwner: @escaping @Sendable () -> Bool = { false },
        onClose: @escaping @Sendable () -> Void = {}
    ) {
        self.onClose = onClose
        realm = Realm(
            limits: limits,
            isSecureContext: isSecureContext,
            allowsHighEntropyValues: allowsHighEntropyValues,
            storageKey: storageKey,
            console: console ?? PageConsole(),
            hasDocumentOwner: hasDocumentOwner
        )
    }

    deinit {
        let retainedRealm = realm
        executor.submit { retainedRealm.invalidate() }
    }

    func run(_ script: WorkerScript) async -> DedicatedWorkerTaskResult {
        await withCheckedContinuation { continuation in
            let work = Work(
                kind: .evaluate { [weak self, realm] context in
                    realm.installHosts(for: script, in: context)
                    let modules = WorkerModuleLoader(
                        context: context,
                        script: script
                    ) { [weak self] reply in
                        self?.resumeImport(reply)
                    }
                    realm.modules = modules
                    return try modules.execute(report: realm.report)
                },
                source: nil
            ) { result in
                continuation.resume(returning: result)
            }
            if !submit(work) { continuation.resume(returning: .terminated) }
        }
    }

    func connect(_ queue: PortQueue) {
        if !submit(event(.connect(queue))) {
            queue.disconnect()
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
            if let source = work.source, !state.queuedSources.insert(source).inserted { return true }
            state.work.append(work)
            guard !state.draining else { return true }
            state.draining = true
            scheduleDrain()
            return true
        }
    }

    func terminate() {
        let shouldSchedule = state.withLock { state -> Bool in
            guard state.lifecycle == .active else { return false }
            state.lifecycle = .closing
            guard !state.draining else { return false }
            state.draining = true
            return true
        }
        if shouldSchedule { scheduleDrain() }
    }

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
                case .connect(let portQueue):
                    result = realm.connect(portQueue) { [weak self] in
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
                for work in abandoned {
                    if case .connect(let portQueue) = work.kind { portQueue.disconnect() }
                }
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

/// Process-wide registry of live shared workers keyed by `(storageKey, scriptURL, name)`.
final class SharedWorkerRegistry: Sendable {
    static let shared = SharedWorkerRegistry()

    private let entries = Mutex<[SharedWorkerKey: SharedWorkerEntry]>([:])

    func connect(
        key: SharedWorkerKey,
        request: WorkerRequest,
        storageKey: LocalStorage.Key,
        hasDocumentOwner: @escaping @Sendable () -> Bool,
        clientID: UUID,
        workerQueue: PortQueue,
        onStartupError: @escaping @Sendable (String) -> Void,
        onWorkerClose: @escaping @Sendable () -> Void
    ) throws -> SharedWorkerEntry {
        try entries.withLock { entries in
            if let existing = entries[key], !existing.isClosed {
                guard existing.options.module == request.options.module,
                    existing.options.credentials == request.options.credentials
                else {
                    throw JSHostException(
                        "SecurityError",
                        "SharedWorker options do not match existing worker"
                    )
                }
                if existing.attach(
                    clientID: clientID,
                    workerQueue: workerQueue,
                    onStartupError: onStartupError,
                    onWorkerClose: onWorkerClose
                ) {
                    return existing
                }
            }
            let entry = SharedWorkerEntry(
                key: key,
                request: request,
                storageKey: storageKey,
                hasDocumentOwner: hasDocumentOwner
            ) { [weak self] closedEntry in
                self?.remove(closedEntry)
            }
            _ = entry.attach(
                clientID: clientID,
                workerQueue: workerQueue,
                onStartupError: onStartupError,
                onWorkerClose: onWorkerClose
            )
            entries[key] = entry
            return entry
        }
    }

    fileprivate func remove(_ entry: SharedWorkerEntry) {
        entries.withLock { entries in
            if entries[entry.key] === entry {
                entries.removeValue(forKey: entry.key)
            }
        }
    }
}

/// Coordinates script loading, multi-client connection queuing, and lifecycle for one shared worker.
final class SharedWorkerEntry: @unchecked Sendable {
    private enum Phase {
        case pending(WorkerRequest)
        case loading
        case running
        case closed
    }

    private struct ClientCallbacks: Sendable {
        let onStartupError: @Sendable (String) -> Void
        let onWorkerClose: @Sendable () -> Void
    }

    private struct State {
        var phase: Phase
        var pendingPorts: [PortQueue] = []
        var clients: [UUID: ClientCallbacks] = [:]
        var loadingTask: Task<Void, Never>?
    }

    let key: SharedWorkerKey
    let options: WorkerOptions
    private let imports = WorkerScriptFetch()
    private let state: Mutex<State>
    private let onRemove: @Sendable (SharedWorkerEntry) -> Void
    private var runtime: SharedWorkerRuntime!

    init(
        key: SharedWorkerKey,
        request: WorkerRequest,
        storageKey: LocalStorage.Key,
        hasDocumentOwner: @escaping @Sendable () -> Bool,
        onRemove: @escaping @Sendable (SharedWorkerEntry) -> Void
    ) {
        self.key = key
        self.options = request.options
        self.onRemove = onRemove
        self.state = Mutex(State(phase: .pending(request)))
        self.runtime = SharedWorkerRuntime(
            isSecureContext: request.policy.isSecureContext,
            allowsHighEntropyValues: request.policy.network?.clientHints.policy?.allowsHighEntropyValues
                ?? true,
            storageKey: storageKey,
            console: request.policy.network?.console,
            hasDocumentOwner: hasDocumentOwner,
            onClose: { [weak self] in
                self?.workerClosed()
            }
        )
    }

    var isClosed: Bool {
        state.withLock {
            if case .closed = $0.phase { return true }
            return false
        }
    }

    func attach(
        clientID: UUID,
        workerQueue: PortQueue,
        onStartupError: @escaping @Sendable (String) -> Void,
        onWorkerClose: @escaping @Sendable () -> Void
    ) -> Bool {
        let callbacks = ClientCallbacks(onStartupError: onStartupError, onWorkerClose: onWorkerClose)
        let immediate: Bool? = state.withLock { state in
            switch state.phase {
            case .pending, .loading:
                state.clients[clientID] = callbacks
                state.pendingPorts.append(workerQueue)
                return false
            case .running:
                state.clients[clientID] = callbacks
                return true
            case .closed:
                return nil
            }
        }
        guard let immediate else { return false }
        if immediate { runtime.connect(workerQueue) }
        return true
    }

    func start(session: BrowserSession) {
        let request: WorkerRequest? = state.withLock { state in
            guard case .pending(let pending) = state.phase else { return nil }
            state.phase = .loading
            return pending
        }
        guard let request else { return }
        let task = Task { [weak self, imports, runtime] in
            do {
                let script = try await request.load(session: session, imports: imports)
                try Task.checkCancellation()
                guard let runtime else { return }
                switch await runtime.run(script) {
                case .value:
                    self?.markRunning()
                case .failure(let error):
                    throw error
                case .terminated:
                    return
                }
            } catch {
                if !Task.isCancelled {
                    self?.failStartup(String(describing: error))
                }
                runtime?.terminate()
            }
        }
        state.withLock { state in
            if case .loading = state.phase {
                state.loadingTask = task
            } else {
                task.cancel()
            }
        }
    }

    private func markRunning() {
        let queued: [PortQueue] = state.withLock { state in
            guard case .loading = state.phase else { return [] }
            state.phase = .running
            state.loadingTask = nil
            let ports = state.pendingPorts
            state.pendingPorts = []
            return ports
        }
        for port in queued { runtime.connect(port) }
    }

    private func failStartup(_ reason: String) {
        let (notifiers, ports): ([@Sendable (String) -> Void], [PortQueue]) = state.withLock { state in
            guard case .loading = state.phase else { return ([], []) }
            state.phase = .closed
            state.loadingTask = nil
            let handlers = state.clients.values.map(\.onStartupError)
            let queued = state.pendingPorts
            state.clients.removeAll()
            state.pendingPorts = []
            return (handlers, queued)
        }
        onRemove(self)
        for port in ports { port.disconnect() }
        for notify in notifiers { notify(reason) }
    }

    private func workerClosed() {
        let (notifiers, ports): ([@Sendable () -> Void], [PortQueue]) = state.withLock { state in
            state.phase = .closed
            state.loadingTask = nil
            let handlers = state.clients.values.map(\.onWorkerClose)
            state.clients.removeAll()
            let queued = state.pendingPorts
            state.pendingPorts = []
            return (handlers, queued)
        }
        onRemove(self)
        for port in ports { port.disconnect() }
        for notify in notifiers { notify() }
    }

    func disconnect(clientID: UUID) {
        let (shouldTerminate, task, ports): (Bool, Task<Void, Never>?, [PortQueue]) = state.withLock {
            state in
            state.clients.removeValue(forKey: clientID)
            guard state.clients.isEmpty else { return (false, nil, []) }
            if case .closed = state.phase { return (false, nil, []) }
            state.phase = .closed
            let task = state.loadingTask
            state.loadingTask = nil
            let queued = state.pendingPorts
            state.pendingPorts = []
            return (true, task, queued)
        }
        guard shouldTerminate else { return }
        onRemove(self)
        task?.cancel()
        imports.cancel()
        for port in ports { port.disconnect() }
        runtime.terminate()
    }
}
