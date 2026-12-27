import DOM
import JavaScript

/// WICG Prioritized Task Scheduling `TaskPriority` enum.
enum TaskPriority: Int, Comparable {
    case userBlocking = 0
    case userVisible = 1
    case background = 2

    static func < (lhs: TaskPriority, rhs: TaskPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    init?(webIDL value: String) {
        switch value {
        case "user-blocking": self = .userBlocking
        case "user-visible": self = .userVisible
        case "background": self = .background
        default: return nil
        }
    }

    var webIDL: String {
        switch self {
        case .userBlocking: "user-blocking"
        case .userVisible: "user-visible"
        case .background: "background"
        }
    }
}

/// Priority state attached to a `ScriptAbortSignal` backing a `TaskSignal`.
final class ScriptTaskSignal: JSReferenceHolder {
    final class Dependent: JSReferenceHolder {
        weak var object: JSObject?
        private var retained: JSObject?
        var observed = false {
            didSet { retained = observed ? object : nil }
        }

        init(_ object: JSObject) {
            self.object = object
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            if let retained { graph.visit(.object(retained)) }
        }
    }

    struct PriorityObserver {
        let id: ObjectIdentifier
        let callback: (TaskPriority) -> Void
    }

    var priority: TaskPriority
    let hasFixedPriority: Bool
    let isControllerOwned: Bool
    weak var root: ScriptTaskSignal?
    weak var dependentEntry: Dependent?
    var isChangingPriority = false
    private var dependents: [Dependent] = []
    private var observers: [PriorityObserver] = []

    var isObserved: Bool { !observers.isEmpty }
    var onObservationChanged: (() -> Void)?

    init(
        priority: TaskPriority,
        hasFixedPriority: Bool,
        isControllerOwned: Bool,
        root: ScriptTaskSignal? = nil
    ) {
        self.priority = priority
        self.hasFixedPriority = hasFixedPriority
        self.isControllerOwned = isControllerOwned
        self.root = root
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        dependents.claimStorage()
        for dependent in dependents { graph.visit(record: dependent) }
    }

    func updateRetention(observed: Bool) {
        dependentEntry?.observed = observed
    }

    func addDependent(_ object: JSObject) -> Dependent {
        if dependents.count == dependents.capacity {
            dependents.removeAll { $0.object == nil }
        }
        let entry = Dependent(object)
        dependents.append(entry)
        return entry
    }

    func addObserver(owner: AnyObject, _ callback: @escaping (TaskPriority) -> Void) {
        let id = ObjectIdentifier(owner)
        guard !observers.contains(where: { $0.id == id }) else { return }
        observers.append(PriorityObserver(id: id, callback: callback))
        onObservationChanged?()
    }

    func removeObserver(owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        observers.removeAll { $0.id == id }
        onObservationChanged?()
    }

    func changePriority(
        to newPriority: TaskPriority,
        object: JSObject,
        in context: JSContext,
        events: EventInterfaces,
        eventPrototype: JSObject,
        previousPrioritySlot: JSHostSlot
    ) throws {
        guard !isChangingPriority else {
            throw JSHostException(
                "NotAllowedError",
                "Cannot change priority while a priority change is already in progress"
            )
        }
        isChangingPriority = true
        defer { isChangingPriority = false }

        guard priority != newPriority else { return }
        let previousPriority = priority
        priority = newPriority

        // Snapshot and update all live dependents before invoking any observers
        // or event listeners, so every signal observes the new priority consistently.
        var targets: [(JSObject, ScriptTaskSignal)] = []
        for entry in dependents {
            guard let target = entry.object,
                let signal = target.hostState as? ScriptAbortSignal,
                let targetState = signal.taskState
            else { continue }
            targetState.priority = newPriority
            targets.append((target, targetState))
        }

        let rootObservers = observers
        for observer in rootObservers { observer.callback(newPriority) }
        for (_, targetState) in targets {
            let targetObservers = targetState.observers
            for observer in targetObservers { observer.callback(newPriority) }
        }

        try events.dispatch(
            DOMEvent(type: "prioritychange"),
            on: object,
            prototype: eventPrototype
        ) { eventObject in
            previousPrioritySlot[eventObject] = .string(previousPriority.webIDL)
        }
        for (target, _) in targets {
            try events.dispatch(
                DOMEvent(type: "prioritychange"),
                on: target,
                prototype: eventPrototype
            ) { eventObject in
                previousPrioritySlot[eventObject] = .string(previousPriority.webIDL)
            }
        }
    }
}

/// Realm-local WICG Prioritized Task Scheduling queue shared by Window and DedicatedWorker.
final class ScriptScheduler {
    private final class TaskAbortAlgorithm: AbortAlgorithm {
        weak var scheduler: ScriptScheduler?
        weak var task: ScheduledTask?

        init(scheduler: ScriptScheduler, task: ScheduledTask) {
            self.scheduler = scheduler
            self.task = task
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {}

        func abort(reason: JSValue) throws {
            guard let scheduler, let task else { return }
            try scheduler.abort(task, reason: reason)
        }
    }

    private struct InheritedContext {
        let priority: TaskPriority
        let abortSignal: ScriptAbortSignal?
        let dynamicPrioritySignal: ScriptTaskSignal?

        var effectivePriority: TaskPriority {
            dynamicPrioritySignal?.priority ?? priority
        }
    }

    private final class ScheduledTask {
        let promise: JSHostPromise
        let callback: JSCallback?
        let isContinuation: Bool
        var priority: TaskPriority
        var sequence: UInt64
        let readyAt: ContinuousClock.Instant
        var isDelayed: Bool
        var cancelled = false
        weak var abortSignal: ScriptAbortSignal?
        weak var prioritySignal: ScriptTaskSignal?
        var abortAlgorithm: TaskAbortAlgorithm?

        init(
            promise: JSHostPromise,
            callback: JSCallback?,
            isContinuation: Bool,
            priority: TaskPriority,
            sequence: UInt64,
            readyAt: ContinuousClock.Instant,
            isDelayed: Bool
        ) {
            self.promise = promise
            self.callback = callback
            self.isContinuation = isContinuation
            self.priority = priority
            self.sequence = sequence
            self.readyAt = readyAt
            self.isDelayed = isDelayed
        }
    }

    private weak var context: JSContext?
    private let now: @Sendable () -> ContinuousClock.Instant
    private var delayed: [ScheduledTask] = []
    private var queued: [ScheduledTask] = []
    private var nextSequenceNumber: UInt64 = 1
    private var currentContext: InheritedContext?
    private var contextGeneration: UInt64 = 0
    private var isClosed = false

    init(context: JSContext, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.context = context
        self.now = now
    }

    var nextDeadline: ContinuousClock.Instant? {
        guard !isClosed else { return nil }
        let ready = queued.lazy.map(\.readyAt).min()
        let pending = delayed.lazy.map(\.readyAt).min()
        switch (ready, pending) {
        case (let a?, let b?): return min(a, b)
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (nil, nil): return nil
        }
    }

    private static func precedes(_ lhs: ScheduledTask, _ rhs: ScheduledTask) -> Bool {
        if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
        if lhs.isContinuation != rhs.isContinuation { return lhs.isContinuation }
        return lhs.sequence < rhs.sequence
    }

    private func scheduleContextClear(generation: UInt64, in context: JSContext) {
        try? context.observePromise(.undefined, retaining: nil) { [weak self, weak context] _ in
            guard let self, self.contextGeneration == generation else { return }
            if let context, context.hasQueuedJobs {
                self.scheduleContextClear(generation: generation, in: context)
            } else {
                self.currentContext = nil
            }
        }
    }

    func runNext(in context: JSContext, now currentTime: ContinuousClock.Instant) throws {
        guard !isClosed else { return }
        promoteDueDelayed(now: currentTime)
        guard !queued.isEmpty else { return }

        var bestIndex = 0
        for index in 1..<queued.count {
            if Self.precedes(queued[index], queued[bestIndex]) {
                bestIndex = index
            }
        }
        let task = queued.remove(at: bestIndex)
        let inherited = InheritedContext(
            priority: task.priority,
            abortSignal: task.abortSignal,
            dynamicPrioritySignal: task.prioritySignal
        )
        detachSignals(from: task)
        guard !task.cancelled else { return }

        contextGeneration &+= 1
        let generation = contextGeneration
        currentContext = inherited

        guard let callback = task.callback else {
            do {
                try context.resolve(task.promise, with: .undefined)
            } catch {
                if contextGeneration == generation { currentContext = nil }
                throw error
            }
            if contextGeneration == generation {
                if context.hasQueuedJobs {
                    scheduleContextClear(generation: generation, in: context)
                } else {
                    currentContext = nil
                }
            }
            return
        }

        do {
            let result = try context.withExceptionCapture { take in
                do {
                    return try context.invoke(callback, this: .undefined, arguments: [])
                } catch {
                    if let thrown = take() {
                        throw try context.rejectionReason(thrown)
                    }
                    throw error
                }
            }
            try context.resolve(task.promise, with: result)
        } catch {
            try context.reject(task.promise, because: error)
        }
        if contextGeneration == generation {
            if context.hasQueuedJobs {
                scheduleContextClear(generation: generation, in: context)
            } else {
                currentContext = nil
            }
        }
    }

    func cancelAll() {
        isClosed = true
        for task in delayed {
            task.cancelled = true
            detachSignals(from: task)
        }
        for task in queued {
            task.cancelled = true
            detachSignals(from: task)
        }
        delayed.removeAll()
        queued.removeAll()
        contextGeneration &+= 1
        currentContext = nil
    }

    private func nextSequence() -> UInt64 {
        let value = nextSequenceNumber
        nextSequenceNumber &+= 1
        return value
    }

    private func promoteDueDelayed(now currentTime: ContinuousClock.Instant) {
        guard !delayed.isEmpty else { return }
        var due: [ScheduledTask] = []
        delayed.removeAll { task in
            if task.readyAt <= currentTime {
                due.append(task)
                return true
            }
            return false
        }
        // Promote in deadline order (then prior sequence) so tasks that expire
        // together enter their priority queues deterministically.
        due.sort {
            if $0.readyAt != $1.readyAt { return $0.readyAt < $1.readyAt }
            return $0.sequence < $1.sequence
        }
        for task in due {
            task.isDelayed = false
            task.sequence = nextSequence()
            queued.append(task)
        }
    }

    private func detachSignals(from task: ScheduledTask) {
        if let signal = task.abortSignal, let algorithm = task.abortAlgorithm {
            signal.remove(algorithm)
        }
        task.abortSignal = nil
        task.abortAlgorithm = nil
        if let prioritySignal = task.prioritySignal {
            prioritySignal.removeObserver(owner: task)
        }
        task.prioritySignal = nil
    }

    private func abort(_ task: ScheduledTask, reason: JSValue) throws {
        guard !task.cancelled, !isClosed else { return }
        task.cancelled = true
        delayed.removeAll { $0 === task }
        queued.removeAll { $0 === task }
        detachSignals(from: task)
        guard let context else { return }
        try context.reject(task.promise, because: context.rejectionReason(reason))
    }

    private func reprioritize(_ task: ScheduledTask, to newPriority: TaskPriority) {
        guard !task.cancelled, task.priority != newPriority else { return }
        task.priority = newPriority
        // When a queued task moves to a different priority queue, spec §5.3 appends
        // it to the end of the new priority queue.
        if !task.isDelayed {
            task.sequence = nextSequence()
        }
    }

    private func scheduleTask(
        promise: JSHostPromise,
        callback: JSCallback?,
        isContinuation: Bool = false,
        priority: TaskPriority,
        delayMilliseconds: Int,
        abortSignal: ScriptAbortSignal?,
        dynamicPrioritySignal: ScriptTaskSignal?
    ) throws {
        guard !isClosed else { return }
        let currentTime = now()
        let isDelayed = delayMilliseconds > 0
        // Clamp to ~31 years before adding to ContinuousClock.Instant to avoid Int64 nanosecond overflow.
        let clampedDelay = min(delayMilliseconds, 1_000_000_000_000)
        let readyAt =
            isDelayed ? currentTime.advanced(by: .milliseconds(clampedDelay)) : currentTime
        let task = ScheduledTask(
            promise: promise,
            callback: callback,
            isContinuation: isContinuation,
            priority: priority,
            sequence: nextSequence(),
            readyAt: readyAt,
            isDelayed: isDelayed
        )
        if let abortSignal {
            let algorithm = TaskAbortAlgorithm(scheduler: self, task: task)
            task.abortSignal = abortSignal
            task.abortAlgorithm = algorithm
            try abortSignal.add(algorithm)
            if task.cancelled { return }
        }
        if let dynamicPrioritySignal {
            task.prioritySignal = dynamicPrioritySignal
            dynamicPrioritySignal.addObserver(owner: task) { [weak self, weak task] newPriority in
                guard let self, let task else { return }
                self.reprioritize(task, to: newPriority)
            }
        }
        if isDelayed {
            delayed.append(task)
        } else {
            queued.append(task)
        }
    }
}

extension ScriptScheduler {
    private static func requirePriority(_ value: JSValue, in context: JSContext) throws -> TaskPriority {
        let raw = try context.string(value)
        guard let priority = TaskPriority(webIDL: raw) else {
            throw JSError.type("Invalid TaskPriority '\(raw)'")
        }
        return priority
    }

    private static func optionalDictionary(_ value: JSValue) throws -> JSValue? {
        switch value {
        case .undefined, .null: return nil
        case .object: return value
        default: throw JSError.type("Expected an options dictionary")
        }
    }

    private static func requireTaskSignal(_ value: JSValue, in context: JSContext) throws -> (
        ScriptAbortSignal, ScriptTaskSignal
    ) {
        let signal = try ScriptAbortSignal.require(value, in: context)
        guard let taskState = signal.taskState else {
            throw JSError.type("Expected a TaskSignal")
        }
        return (signal, taskState)
    }

    private static func rejectedPromise(_ error: any Error, in context: JSContext) throws -> JSValue {
        let promise = try context.makePromise()
        try context.reject(promise, because: error)
        return promise.value
    }

    static func install(in context: JSContext, events: EventInterfaces, timers: ScriptTimers) {
        let scheduler = ScriptScheduler(context: context, now: timers.now)
        timers.scheduler = scheduler

        // 1. TaskPriorityChangeEvent(type, eventInitDict)
        let previousPrioritySlot = JSHostSlot("previousPriority")
        let priorityChangeEventInterface = context.installHostInterface(
            "TaskPriorityChangeEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Scheduler realm closed") }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            guard case .object = options else {
                throw JSError.type(
                    "TaskPriorityChangeEvent requires an init dictionary with previousPriority"
                )
            }
            let rawPrevious = try context.property("previousPriority", of: options)
            if case .undefined = rawPrevious {
                throw JSError.type("TaskPriorityChangeEventInit.previousPriority is required")
            }
            let priority = try requirePriority(rawPrevious, in: context)
            previousPrioritySlot[object] = .string(priority.webIDL)
        }
        priorityChangeEventInterface.getter("previousPriority") { receiver in
            guard case .object(let object) = receiver, let value = previousPrioritySlot[object] else {
                throw JSError.type("Expected a TaskPriorityChangeEvent")
            }
            return value
        }
        let priorityChangeEventPrototype = priorityChangeEventInterface.prototype

        // 2. TaskSignal (non-constructible, inherits AbortSignal)
        let taskSignalPrototype = context.installHostInterface(
            "TaskSignal",
            inheriting: events.signalPrototype
        ) { interface in
            let taskSignal = {
                [weak context] (receiver: JSValue) throws -> (
                    ScriptAbortSignal, ScriptTaskSignal
                ) in
                guard let context else { throw JSError.host("Scheduler realm closed") }
                return try requireTaskSignal(receiver, in: context)
            }
            interface.getter("priority") { receiver in
                let (_, state) = try taskSignal(receiver)
                return .string(state.priority.webIDL)
            }
            interface.accessor(
                "onprioritychange",
                get: { receiver in
                    let (signal, _) = try taskSignal(receiver)
                    return signal.listeners.handler("prioritychange", on: signal.target)
                },
                set: { receiver, value in
                    let (signal, _) = try taskSignal(receiver)
                    signal.listeners.setHandler("prioritychange", on: signal.target, to: value)
                }
            )
        }

        if case .object(let constructor) = taskSignalPrototype["constructor"] {
            constructor["any"] = .object(
                context.makeHostFunction("any", length: 1) { [weak context, weak events] arguments in
                    guard let context, let events else { throw JSError.host("Scheduler realm closed") }
                    var parents: [ScriptAbortSignal.Parent] = []
                    let iterable = try context.forEachIterable(arguments.first ?? .undefined) {
                        parents.append(try ScriptAbortSignal.Parent($0, in: context))
                    }
                    guard iterable else { throw JSError.type("Expected a sequence of AbortSignals") }

                    var initialPriority: TaskPriority = .userVisible
                    var dynamicRoot: ScriptTaskSignal?
                    if let options = try optionalDictionary(arguments.dropFirst().first ?? .undefined) {
                        let rawPriority = try context.property("priority", of: options)
                        if case .undefined = rawPriority {
                            initialPriority = .userVisible
                        } else if case .object(let priorityObject) = rawPriority,
                            let abortSignal = priorityObject.hostState as? ScriptAbortSignal,
                            abortSignal.taskState != nil
                        {
                            let (_, sourceState) = try requireTaskSignal(rawPriority, in: context)
                            initialPriority = sourceState.priority
                            if !sourceState.hasFixedPriority {
                                dynamicRoot = sourceState.root ?? sourceState
                            }
                        } else {
                            initialPriority = try requirePriority(rawPriority, in: context)
                        }
                    }

                    let value = ScriptAbortSignal.dependent(
                        on: parents,
                        in: context,
                        events: events,
                        prototype: taskSignalPrototype
                    )
                    guard case .object(let object) = value else { return value }
                    let signal = try ScriptAbortSignal.require(value, in: context)
                    let state = ScriptTaskSignal(
                        priority: initialPriority,
                        hasFixedPriority: dynamicRoot == nil,
                        isControllerOwned: false,
                        root: dynamicRoot
                    )
                    if let dynamicRoot {
                        let entry = dynamicRoot.addDependent(object)
                        state.dependentEntry = entry
                        state.onObservationChanged = { [weak signal, weak state] in
                            guard let signal, let state else { return }
                            state.updateRetention(
                                observed: state.isObserved || signal.listeners.observes("prioritychange")
                            )
                        }
                        signal.ensureListenerObservation()
                    }
                    signal.taskState = state
                    return value
                }
            )
        }

        // 3. TaskController(init = {}) (inherits AbortController)
        let abortControllerPrototype: JSObject? =
            if case .object(let constructor) = context.globalObject["AbortController"],
                case .object(let prototype) = constructor["prototype"]
            {
                prototype
            } else {
                nil
            }
        let taskControllerInterface = context.installHostInterface(
            "TaskController",
            length: 0,
            inheriting: abortControllerPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Scheduler realm closed") }
            var priority: TaskPriority = .userVisible
            if let options = try optionalDictionary(arguments.first ?? .undefined) {
                let rawPriority = try context.property("priority", of: options)
                if case .undefined = rawPriority {
                    priority = .userVisible
                } else {
                    priority = try requirePriority(rawPriority, in: context)
                }
            }
            let (signalObject, signal) = ScriptAbortSignal.makeTaskSignal(
                in: context,
                events: events,
                prototype: taskSignalPrototype
            )
            signal.taskState = ScriptTaskSignal(
                priority: priority,
                hasFixedPriority: false,
                isControllerOwned: true
            )
            events.controllerSignalSlot[object] = .object(signalObject)
        }

        taskControllerInterface.method("setPriority", length: 1) {
            [weak context, weak events] receiver, arguments in
            guard let context, let events else { throw JSError.host("Scheduler realm closed") }
            guard case .object(let controllerObject) = receiver,
                case .object(let signalObject) = events.controllerSignalSlot[controllerObject],
                let signal = signalObject.hostState as? ScriptAbortSignal,
                let taskState = signal.taskState,
                taskState.isControllerOwned
            else {
                throw JSError.type("Expected a TaskController")
            }
            guard let first = arguments.first else {
                throw JSError.type("setPriority requires a priority argument")
            }
            let newPriority = try requirePriority(first, in: context)
            try taskState.changePriority(
                to: newPriority,
                object: signalObject,
                in: context,
                events: events,
                eventPrototype: priorityChangeEventPrototype,
                previousPrioritySlot: previousPrioritySlot
            )
            return .undefined
        }

        // 4. Scheduler (non-constructible) + globalThis.scheduler
        var schedulerObjectRef: JSObject?
        let schedulerPrototype = context.installHostInterface("Scheduler") { interface in
            let object = context.makeHostObject(prototype: interface.prototype)
            schedulerObjectRef = object

            interface.method("postTask", length: 1) {
                [weak context, weak scheduler, weak object] receiver, arguments in
                guard let context, let scheduler else { throw JSError.host("Scheduler realm closed") }
                return try context.withExceptionCapture { take in
                    do {
                        guard case .object(let target) = receiver, let object, target === object else {
                            throw JSError.type("Expected a Scheduler")
                        }
                        let callback = try context.callback(from: arguments.first ?? .undefined)

                        var delayMilliseconds = 0
                        var explicitPriority: TaskPriority?
                        var abortSignal: ScriptAbortSignal?
                        if let options = try optionalDictionary(arguments.dropFirst().first ?? .undefined) {
                            let rawDelay = try context.property("delay", of: options)
                            if case .undefined = rawDelay {
                                delayMilliseconds = 0
                            } else {
                                // Web IDL [EnforceRange] unsigned long long uses the safe integer range.
                                let parsed = try context.number(rawDelay).rounded(.towardZero)
                                guard parsed.isFinite, parsed >= 0, parsed < 0x1p53 else {
                                    throw JSError.type("Invalid task delay")
                                }
                                delayMilliseconds = Int(parsed)
                            }
                            let rawPriority = try context.property("priority", of: options)
                            if case .undefined = rawPriority {
                                explicitPriority = nil
                            } else {
                                explicitPriority = try requirePriority(rawPriority, in: context)
                            }
                            let rawSignal = try context.property("signal", of: options)
                            if case .undefined = rawSignal {
                                abortSignal = nil
                            } else {
                                abortSignal = try ScriptAbortSignal.require(rawSignal, in: context)
                            }
                        }

                        if let abortSignal, abortSignal.aborted {
                            return try rejectedPromise(
                                context.rejectionReason(abortSignal.reason),
                                in: context
                            )
                        }

                        let resolvedPriority: TaskPriority
                        var dynamicPrioritySignal: ScriptTaskSignal?
                        if let explicitPriority {
                            resolvedPriority = explicitPriority
                        } else if let taskState = abortSignal?.taskState {
                            resolvedPriority = taskState.priority
                            if !taskState.hasFixedPriority {
                                dynamicPrioritySignal = taskState
                            }
                        } else {
                            resolvedPriority = .userVisible
                        }

                        let promise = try context.makePromise()
                        try scheduler.scheduleTask(
                            promise: promise,
                            callback: callback,
                            priority: resolvedPriority,
                            delayMilliseconds: delayMilliseconds,
                            abortSignal: abortSignal,
                            dynamicPrioritySignal: dynamicPrioritySignal
                        )
                        return promise.value
                    } catch {
                        if let thrown = take() {
                            return try rejectedPromise(context.rejectionReason(thrown), in: context)
                        }
                        return try rejectedPromise(error, in: context)
                    }
                }
            }

            interface.method("yield", length: 0) {
                [weak context, weak scheduler, weak object] receiver, _ in
                guard let context, let scheduler else { throw JSError.host("Scheduler realm closed") }
                do {
                    guard case .object(let target) = receiver, let object, target === object else {
                        throw JSError.type("Expected a Scheduler")
                    }
                    let inherited = scheduler.currentContext
                    if let abortSignal = inherited?.abortSignal, abortSignal.aborted {
                        return try rejectedPromise(
                            context.rejectionReason(abortSignal.reason),
                            in: context
                        )
                    }
                    let priority = inherited?.effectivePriority ?? .userVisible
                    let promise = try context.makePromise()
                    try scheduler.scheduleTask(
                        promise: promise,
                        callback: nil,
                        isContinuation: true,
                        priority: priority,
                        delayMilliseconds: 0,
                        abortSignal: inherited?.abortSignal,
                        dynamicPrioritySignal: inherited?.dynamicPrioritySignal
                    )
                    return promise.value
                } catch {
                    return try rejectedPromise(error, in: context)
                }
            }
        }
        _ = schedulerPrototype

        if let schedulerObject = schedulerObjectRef {
            context.globalObject.defineThrowingAccessor("scheduler") { .object(schedulerObject) }
        }
    }
}
