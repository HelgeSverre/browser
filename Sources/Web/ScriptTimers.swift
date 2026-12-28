import JavaScript

/// Each global owns a timer queue. Only the embedding event loop sleeps.
final class ScriptTimers {
    private struct Timer {
        let id: Int32
        let callback: JSCallback
        let arguments: [JSValue]
        let interval: Int32?
        let level: Int
    }

    private struct Entry {
        enum Action {
            case timer(Timer)
            case task((JSContext) throws -> Void)
        }
        let action: Action
        let deadline: ContinuousClock.Instant
        weak var owner: AnyObject?

        var id: Int32? {
            if case .timer(let timer) = action { return timer.id }
            return nil
        }

        var lostOwner: Bool {
            if case .task = action { return owner == nil }
            return false
        }
    }

    let now: @Sendable () -> ContinuousClock.Instant
    var scheduler: ScriptScheduler?
    private var pending: [Entry] = []
    private var nextID: Int32 = 1
    private var runningID: Int32?
    private var nesting = 0

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now
    }

    var nextDeadline: ContinuousClock.Instant? {
        // A native timeout may have lost its last observer since it was queued.
        while pending.last?.lostOwner == true { pending.removeLast() }
        let timer = pending.last?.deadline
        let task = scheduler?.nextDeadline
        switch (timer, task) {
        case (let a?, let b?): return min(a, b)
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (nil, nil): return nil
        }
    }
    var isDue: Bool { nextDeadline.map { $0 <= now() } ?? false }

    func schedule(_ callback: JSCallback, delay: Int32, arguments: [JSValue], repeats: Bool) -> Int32 {
        let id = nextID
        repeat {
            nextID = nextID == .max ? 1 : nextID + 1
        } while nextID == runningID || pending.contains(where: { $0.id == nextID })
        enqueue(id, callback, delay: delay, arguments: arguments, repeats: repeats)
        return id
    }

    func cancel(_ id: Int32) {
        if runningID == id { runningID = nil }
        if let index = pending.firstIndex(where: { $0.id == id }) { pending.remove(at: index) }
    }

    /// Native tasks share the realm's event loop but have no script-visible
    /// timer ID, repetition or timer nesting delay.
    func queueTask(
        for owner: AnyObject,
        after delay: Duration = .zero,
        _ callback: @escaping (JSContext) throws -> Void
    ) {
        insert(Entry(action: .task(callback), deadline: now() + delay, owner: owner))
    }

    func cancelTasks(for owner: AnyObject) {
        pending.removeAll { $0.owner === owner }
    }

    private var cleanupHandlers: [() -> Void] = []

    func onCancelAll(_ handler: @escaping () -> Void) {
        cleanupHandlers.append(handler)
    }

    func cancelAll() {
        pending.removeAll()
        runningID = nil
        scheduler?.cancelAll()
        let handlers = cleanupHandlers
        cleanupHandlers.removeAll()
        for handler in handlers { handler() }
    }

    func runNext(in context: JSContext) throws {
        while pending.last?.lostOwner == true { pending.removeLast() }
        let currentTime = now()
        let timerDeadline = pending.last?.deadline
        let taskDeadline = scheduler?.nextDeadline
        let timerDue = timerDeadline.map { $0 <= currentTime } ?? false
        let taskDue = taskDeadline.map { $0 <= currentTime } ?? false
        guard timerDue || taskDue else { return }
        if let scheduler, taskDue, !timerDue || (taskDeadline.map { $0 <= timerDeadline! } ?? true) {
            try scheduler.runNext(in: context, now: currentTime)
            return
        }
        guard timerDue, let entry = pending.popLast() else { return }
        let task: Timer
        switch entry.action {
        case .timer(let timer): task = timer
        case .task(let callback): return try callback(context)
        }
        runningID = task.id
        nesting = task.level
        defer {
            if runningID == task.id, let interval = task.interval {
                // An interval's cadence is measured from its prior deadline, rather than from the
                // end of its callback. Do not retain missed deadlines, because catching them up
                // would run stale timer tasks in a burst.
                enqueue(
                    task.id,
                    task.callback,
                    delay: interval,
                    arguments: task.arguments,
                    repeats: true,
                    previousDeadline: entry.deadline
                )
            }
            runningID = nil
            nesting = 0
        }
        try context.invoke(task.callback, this: .object(context.globalObject), arguments: task.arguments)
    }

    private func enqueue(
        _ id: Int32,
        _ callback: JSCallback,
        delay: Int32,
        arguments: [JSValue],
        repeats: Bool,
        previousDeadline: ContinuousClock.Instant? = nil
    ) {
        // HTML timer initialization steps 4–6 apply the same nesting rule
        // to repeating timers and to timers installed from another callback.
        let milliseconds = max(nesting > 5 ? 4 : 0, delay)
        let deadline: ContinuousClock.Instant
        if let previousDeadline {
            deadline = max(previousDeadline + .milliseconds(milliseconds), now())
        } else {
            deadline = now().advanced(by: .milliseconds(milliseconds))
        }
        let timer = Timer(
            id: id,
            callback: callback,
            arguments: arguments,
            interval: repeats ? milliseconds : nil,
            level: min(nesting + 1, 6)
        )
        insert(Entry(action: .timer(timer), deadline: deadline))
    }

    private func insert(_ task: Entry) {
        // An earlier interval can keep abandoned long timeouts away from
        // the head of the queue. Reclaim them before growing its storage.
        if pending.count == pending.capacity { pending.removeAll(where: \.lostOwner) }
        // Earliest first on removal. Insert before ties so equal deadlines are FIFO.
        let index = pending.firstIndex { $0.deadline <= task.deadline } ?? pending.endIndex
        pending.insert(task, at: index)
    }
}

extension ScriptTimers {
    func install(in context: JSContext) {
        let global = context.globalObject
        global.defineHostFunction("queueMicrotask", length: 1) { [weak context] arguments in
            guard let context else { return .undefined }
            let callback = try context.callback(from: arguments.first ?? .undefined)
            try context.enqueueMicrotask(callback)
            return .undefined
        }
        for (name, repeats) in [("setTimeout", false), ("setInterval", true)] {
            global.defineHostFunction(name, length: 1) { [weak self, weak context] arguments in
                guard let self, let context else { return .undefined }
                let callback = try context.callback(from: arguments.first ?? .undefined)
                let delay = try context.int32(arguments.dropFirst().first ?? .undefined)
                let id = schedule(
                    callback,
                    delay: delay,
                    arguments: Array(arguments.dropFirst(2)),
                    repeats: repeats
                )
                return .number(Double(id))
            }
        }
        for name in ["clearTimeout", "clearInterval"] {
            global.defineHostFunction(name) { [weak self, weak context] arguments in
                guard let self, let context else { return .undefined }
                cancel(try context.int32(arguments.first ?? .undefined))
                return .undefined
            }
        }
    }
}
