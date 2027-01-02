import JavaScript

/// Each global uses its own performance clock. Only the event loop sleeps,
/// and both callbacks and first page reveal can request a rendering opportunity.
final class ScriptAnimationFrames {
    private struct Request {
        let handle: UInt32
        let callback: JSCallback
    }

    /// The standard script task budget also remains 60 Hz. Visible rendering
    /// cadence is tracked separately below.
    static let interval = Duration.seconds(1.0 / 60)
    private let clock: PerformanceClock
    private let supported: () -> Bool
    private var frameInterval = ScriptAnimationFrames.interval
    private var lastHandle: UInt32 = 0
    private var pending: [Request] = []
    private var revealRequested = false
    private var delivering: [Request] = []
    private var earliestNextFrame: ContinuousClock.Instant?
    private(set) var nextDeadline: ContinuousClock.Instant?

    init(clock: PerformanceClock, supported: @escaping () -> Bool = { true }) {
        self.clock = clock
        self.supported = supported
    }

    /// The visible host supplies its current display cadence. Detached and
    /// headless documents retain the interoperable 60 Hz fallback.
    func setInterval(_ next: Duration?) {
        let next = next ?? Self.interval
        guard next > .zero, next != frameInterval else { return }
        frameInterval = next
        // A rate transition begins a fresh cadence. Preserve a deadline that
        // is already sooner so changing displays never postpones a callback.
        earliestNextFrame = nil
        if let deadline = nextDeadline {
            nextDeadline = min(deadline, clock.now() + next)
        }
    }

    private func requireOwner() throws {
        guard supported() else {
            throw JSHostException("NotSupportedError", "Animation frames require a document owner")
        }
    }

    func install(in context: JSContext) {
        let request = context.makeHostFunction("requestAnimationFrame", length: 1) {
            [weak self, weak context] arguments in
            guard let self, let context else { return .undefined }
            let callback = try context.callback(from: arguments.first ?? .undefined)
            try requireOwner()
            return .number(Double(schedule(callback)))
        }
        let cancel = context.makeHostFunction("cancelAnimationFrame", length: 1) {
            [weak self, weak context] arguments in
            guard let self, let context else { return .undefined }
            guard let value = arguments.first else { throw JSError.type("Missing frame handle") }
            let handle = UInt32(bitPattern: try context.int32(value))
            try requireOwner()
            pending.removeAll { $0.handle == handle }
            delivering.removeAll { $0.handle == handle }
            if pending.isEmpty && !revealRequested { nextDeadline = nil }
            return .undefined
        }
        context.globalObject["requestAnimationFrame"] = .object(request)
        context.globalObject["cancelAnimationFrame"] = .object(cancel)
    }

    private func requestOpportunity() {
        guard nextDeadline == nil else { return }
        let now = clock.now()
        // Work in a callback or its microtasks uses part of the frame interval.
        // After a missed opportunity, queue one fresh frame without catching up.
        nextDeadline = earliestNextFrame.map { max(now, $0) } ?? now + frameInterval
    }

    /// Cancelling a script callback must not cancel the document's reveal.
    func requestPageReveal() {
        revealRequested = true
        requestOpportunity()
    }

    private func schedule(_ callback: JSCallback) -> UInt32 {
        lastHandle &+= 1
        requestOpportunity()
        pending.append(Request(handle: lastHandle, callback: callback))
        return lastHandle
    }

    func cancelAll() {
        pending.removeAll()
        delivering.removeAll()
        revealRequested = false
        earliestNextFrame = nil
        nextDeadline = nil
    }

    func timestamp(at instant: ContinuousClock.Instant) -> Double {
        clock.timestamp(at: instant)
    }

    func run(in context: JSContext, events: EventInterfaces, sample: ContinuousClock.Instant? = nil) {
        let instant = sample ?? clock.now()
        guard let deadline = nextDeadline, deadline <= instant else { return }
        revealRequested = false
        // A late wake spends part of the next frame's budget. Keep the
        // scheduled cadence unless a whole opportunity has already passed,
        // in which case start a fresh interval without replaying missed frames.
        let next = deadline + frameInterval
        earliestNextFrame = next > instant ? next : instant + frameInterval
        let timestamp = timestamp(at: instant)
        // Snapshot this opportunity in reverse so each callback can be removed
        // before invocation. Cancellation still sees the rest of the batch.
        delivering = pending.reversed()
        pending.removeAll(keepingCapacity: true)
        nextDeadline = nil
        while !delivering.isEmpty {
            guard supported() else { return cancelAll() }
            if context.interruptionRequested {
                pending.insert(contentsOf: delivering.reversed(), at: 0)
                delivering.removeAll()
                nextDeadline = clock.now() + frameInterval
                return
            }
            let request = delivering.removeLast()
            do {
                try events.invoke(request.callback, arguments: [.number(timestamp)])
            } catch {
                events.reportException(error)
            }
            // The event loop performs the final checkpoint at the end of the task.
            if !delivering.isEmpty { events.afterCallback() }
        }
    }
}

extension ScriptBridge {
    func setAnimationFrameInterval(_ interval: Duration?) {
        animationFrames.setInterval(interval)
    }
}
