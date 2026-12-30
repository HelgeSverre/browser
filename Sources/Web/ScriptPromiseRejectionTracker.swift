import JavaScript

/// HTML's host promise rejection tracking, shared by Window and dedicated worker globals.
final class ScriptPromiseRejectionTracker {
    private final class Pending {
        let promise: JSObject
        let reason: JSValue
        let report: PageConsole.Rejection
        var isHandled = false

        init(promise: JSObject, reason: JSValue, report: PageConsole.Rejection) {
            self.promise = promise
            self.reason = reason
            self.report = report
        }
    }

    private let events: EventInterfaces
    private let receiver: JSObject
    private weak var taskOwner: AnyObject?
    private let timers: ScriptTimers
    private let reportException: (Error) -> Void
    private let reportUnhandled: (PageConsole.Rejection) -> Void
    private var pending: [Pending] = []
    private var queued: [ObjectIdentifier: Pending] = [:]
    private var active: [Pending] = []
    private let outstandingReason = JSHostSlot("outstandingRejectionReason")
    private(set) var isNotifying = false

    init(
        events: EventInterfaces,
        receiver: JSObject,
        taskOwner: AnyObject,
        timers: ScriptTimers,
        reportException: @escaping (Error) -> Void,
        reportUnhandled: @escaping (PageConsole.Rejection) -> Void
    ) {
        self.events = events
        self.receiver = receiver
        self.taskOwner = taskOwner
        self.timers = timers
        self.reportException = reportException
        self.reportUnhandled = reportUnhandled
    }

    var hasPending: Bool { !pending.isEmpty }

    func track(_ event: JSPromiseRejectionEvent, report: (JSValue) -> PageConsole.Rejection) {
        switch event {
        case .rejected(let promise, let reason):
            pending.append(Pending(promise: promise, reason: reason, report: report(reason)))
        case .handled(let promise):
            var removedPending = false
            pending.removeAll { entry in
                guard entry.promise === promise else { return false }
                removedPending = true
                return true
            }
            if removedPending { return }
            if let entry = queued.removeValue(forKey: ObjectIdentifier(promise)) {
                entry.isHandled = true
                return
            }
            for entry in active where entry.promise === promise {
                entry.isHandled = true
                return
            }
            if let reason = outstandingReason[promise] {
                outstandingReason[promise] = nil
                guard let taskOwner else { return }
                timers.queueTask(for: taskOwner) { [weak self] _ in
                    guard let self else { return }
                    do {
                        _ = try self.events.dispatchPromiseRejection(
                            "rejectionhandled",
                            on: self.receiver,
                            promise: promise,
                            reason: reason,
                            cancelable: false
                        )
                    } catch {
                        self.reportException(error)
                    }
                }
            }
        }
    }

    /// Windows snapshot the rejected list at the checkpoint and dispatch a
    /// DOM manipulation task later. A handler can still arrive in between.
    func queueNotification() {
        guard hasPending, let taskOwner else { return }
        let batch = pending
        pending = []
        for entry in batch { queued[ObjectIdentifier(entry.promise)] = entry }
        timers.queueTask(for: taskOwner) { [weak self] _ in
            guard let self else { return }
            for entry in batch { queued.removeValue(forKey: ObjectIdentifier(entry.promise)) }
            dispatch(batch)
        }
    }

    func notify() {
        guard !isNotifying else { return }
        let batch = pending
        pending = []
        dispatch(batch)
    }

    private func dispatch(_ batch: [Pending]) {
        isNotifying = true
        active = batch
        defer {
            active.removeAll(keepingCapacity: false)
            isNotifying = false
        }
        for entry in batch {
            if entry.isHandled { continue }
            var notHandled = true
            do {
                notHandled = try events.dispatchPromiseRejection(
                    "unhandledrejection",
                    on: receiver,
                    promise: entry.promise,
                    reason: entry.reason,
                    cancelable: true
                )
            } catch {
                reportException(error)
            }
            if !entry.isHandled {
                outstandingReason[entry.promise] = entry.reason
            }
            if notHandled {
                reportUnhandled(entry.report)
            }
        }
    }

    func close() {
        pending.removeAll()
        queued.removeAll()
        active.removeAll()
    }
}
