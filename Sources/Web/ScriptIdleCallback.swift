import JavaScript

/// W3C Cooperative Scheduling of Background Tasks (`requestIdleCallback`,
/// `cancelIdleCallback`, `IdleDeadline`). Exposed only on Window globals.
final class ScriptIdleCallback {
    private static let maxIdlePeriod = Duration.milliseconds(50)

    private struct Request {
        let handle: UInt32
        let callback: JSCallback
        let timeoutDeadline: ContinuousClock.Instant?
    }

    private final class DeadlineState {
        let didTimeout: Bool
        let deadline: ContinuousClock.Instant
        let now: @Sendable () -> ContinuousClock.Instant
        var active = true

        init(
            didTimeout: Bool,
            deadline: ContinuousClock.Instant,
            now: @escaping @Sendable () -> ContinuousClock.Instant
        ) {
            self.didTimeout = didTimeout
            self.deadline = deadline
            self.now = now
        }

        static func require(_ receiver: JSValue, for member: String) throws -> DeadlineState {
            guard case .object(let object) = receiver,
                let state = object.hostState as? DeadlineState
            else {
                throw JSError.type("IdleDeadline.\(member) requires an IdleDeadline receiver")
            }
            return state
        }

        func timeRemaining() -> Double {
            guard active, !didTimeout else { return 0 }
            let remaining = deadline - now()
            guard remaining > .zero else { return 0 }
            let components = remaining.components
            let milliseconds = Double(components.seconds) * 1000.0 + Double(components.attoseconds) / 1e15
            return min(50.0, max(0.0, milliseconds))
        }
    }

    private let now: @Sendable () -> ContinuousClock.Instant
    private var deadlinePrototype: JSObject?
    private var lastHandle: UInt32 = 0
    private var pending: [Request] = []
    private var delivering: [Request] = []
    private var closed = false

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now
    }

    var hasPending: Bool { !closed && !pending.isEmpty }

    /// Idle callbacks are eligible immediately when no higher-priority work is due.
    var nextDeadline: ContinuousClock.Instant? {
        guard hasPending else { return nil }
        return now()
    }

    func hasExpiredTimeout(at instant: ContinuousClock.Instant) -> Bool {
        guard !closed else { return false }
        return pending.contains { request in
            request.timeoutDeadline.map { instant >= $0 } ?? false
        }
    }

    func install(in context: JSContext) {
        let prototype = context.installHostInterface("IdleDeadline") { interface in
            interface.getter("didTimeout") { receiver in
                .boolean(try DeadlineState.require(receiver, for: "didTimeout").didTimeout)
            }
            interface.method("timeRemaining", length: 0) { receiver, _ in
                .number(try DeadlineState.require(receiver, for: "timeRemaining").timeRemaining())
            }
        }
        deadlinePrototype = prototype

        let request = context.makeHostFunction("requestIdleCallback", length: 1) {
            [weak self, weak context] arguments in
            guard let self, let context else { return .undefined }
            let callback = try context.callback(from: arguments.first ?? .undefined)
            var timeout: UInt32?
            if let options = arguments.dropFirst().first {
                switch options {
                case .undefined, .null:
                    break
                case .object:
                    let value = try context.property("timeout", of: options)
                    if case .undefined = value {
                        break
                    }
                    let parsed = UInt32(bitPattern: try context.int32(value))
                    if parsed > 0 { timeout = parsed }
                default:
                    throw JSError.type("Expected IdleRequestOptions dictionary")
                }
            }
            return .number(Double(schedule(callback, timeout: timeout)))
        }
        let cancel = context.makeHostFunction("cancelIdleCallback", length: 1) {
            [weak self, weak context] arguments in
            guard let self, let context else { return .undefined }
            guard let value = arguments.first else {
                throw JSError.type("Missing idle callback handle")
            }
            let handle = UInt32(bitPattern: try context.int32(value))
            cancelRequest(handle)
            return .undefined
        }
        context.globalObject["requestIdleCallback"] = .object(request)
        context.globalObject["cancelIdleCallback"] = .object(cancel)
    }

    private func schedule(_ callback: JSCallback, timeout: UInt32?) -> UInt32 {
        guard !closed else { return 0 }
        lastHandle &+= 1
        if lastHandle == 0 { lastHandle = 1 }
        let deadline = timeout.map { now() + .milliseconds(Int64($0)) }
        pending.append(Request(handle: lastHandle, callback: callback, timeoutDeadline: deadline))
        return lastHandle
    }

    private func cancelRequest(_ handle: UInt32) {
        pending.removeAll { $0.handle == handle }
        delivering.removeAll { $0.handle == handle }
    }

    func cancelAll() {
        closed = true
        deadlinePrototype = nil
        pending.removeAll()
        delivering.removeAll()
    }

    func run(
        in context: JSContext,
        events: EventInterfaces,
        nextTimerDeadline: ContinuousClock.Instant?,
        onlyExpired: Bool = false
    ) {
        guard !closed, !pending.isEmpty, let deadlinePrototype else { return }
        let start = now()
        var periodEnd = start + Self.maxIdlePeriod
        if let nextTimerDeadline, nextTimerDeadline < periodEnd {
            periodEnd = nextTimerDeadline
        }

        if onlyExpired {
            var remaining: [Request] = []
            var expired: [Request] = []
            for request in pending {
                if request.timeoutDeadline.map({ start >= $0 }) ?? false {
                    expired.append(request)
                } else {
                    remaining.append(request)
                }
            }
            guard !expired.isEmpty else { return }
            pending = remaining
            delivering = expired.reversed()
        } else {
            // Snapshot in reverse so each callback can be popped before invocation
            // while cancellation can still remove later callbacks in the same turn.
            delivering = pending.reversed()
            pending.removeAll(keepingCapacity: true)
        }

        var deferred: [Request] = []
        while !delivering.isEmpty {
            guard !closed else { return cancelAll() }
            if context.interruptionRequested {
                pending.insert(contentsOf: deferred + delivering.reversed(), at: 0)
                delivering.removeAll()
                return
            }
            let current = now()
            let request = delivering.removeLast()
            let didTimeout = request.timeoutDeadline.map { current >= $0 } ?? false
            if !didTimeout && current >= periodEnd {
                deferred.append(request)
                continue
            }
            let state = DeadlineState(
                didTimeout: didTimeout,
                deadline: didTimeout ? current : periodEnd,
                now: now
            )
            let deadlineObject = context.makeHostObject(prototype: deadlinePrototype)
            deadlineObject.hostState = state
            do {
                try events.invoke(request.callback, arguments: [.object(deadlineObject)])
            } catch {
                events.reportException(error)
            }
            state.active = false
            if !delivering.isEmpty { events.afterCallback() }
        }
        if !deferred.isEmpty {
            pending.insert(contentsOf: deferred, at: 0)
        }
    }
}
