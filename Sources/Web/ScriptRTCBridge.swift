import DOM
import Foundation
import JavaScript
import WebRTC

/// One transport can produce data messages faster than a large page can
/// render. Deliver already queued messages in order with a checkpoint between
/// them, sharing the subsequent resource scan and render. A state change
/// always gets its own document turn.
final class ScriptRTCEventQueue {
    struct Reply: Sendable {
        let identifier: Int
        let event: PeerTransport.Event

        var isChannelTraffic: Bool {
            switch event {
            case .message, .bufferedAmountDrained: true
            default: false
            }
        }
    }

    let inbox = DocumentInbox<Reply>()
    private let now: @Sendable () -> ContinuousClock.Instant
    private var yieldedAt: ContinuousClock.Instant?

    init(now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.now = now
    }

    var nextDeadline: ContinuousClock.Instant? {
        guard let ready = inbox.nextDeadline else { return nil }
        return max(ready, yieldedAt ?? ready)
    }

    func deliver(
        before deadline: ContinuousClock.Instant?,
        checkpoint: () -> Void,
        until limit: ContinuousClock.Instant? = nil,
        dispatch: (Reply) throws -> Void
    ) rethrows -> Bool {
        guard let ready = nextDeadline, deadline.map({ ready <= $0 }) ?? true,
            let first = inbox.take(before: deadline)
        else { return false }
        let start = now()
        // A continuous stream must never leave a stale timestamp at the
        // front of the queue ahead of unrelated input and capture tasks.
        defer { yieldedAt = now() }
        try dispatch(first.message)
        guard first.message.isChannelTraffic else { return true }
        // Give older input, timers and media a turn ahead of the backlog
        // once a frame's worth of script time has elapsed.
        let limit = limit ?? start + ScriptAnimationFrames.interval
        while let next = inbox.first, next.ready <= start, next.message.isChannelTraffic, now() < limit {
            checkpoint()
            // A microtask can close a connection and remove pending events.
            guard let candidate = inbox.first, candidate.message.isChannelTraffic,
                let reply = inbox.take(before: start)
            else { break }
            try dispatch(reply.message)
        }
        return true
    }
}

/// Crosses WebRTC transport events into a document realm without allowing a
/// transport task to retain a JavaScript object, context, or page.
///
/// `PeerTransport` only emits Sendable event values. This bridge stores them
/// in the document inbox and dispatches them from `ScriptBridge.runNextTask`,
/// which is the sole place that enters the JavaScript realm.
final class ScriptRTCConnections {
    final class Artifacts {
        let dataChannelPrototype: JSObject
        let dataChannelEventPrototype: JSObject
        let iceCandidatePrototype: JSObject
        let iceEventPrototype: JSObject
        let iceErrorEventPrototype: JSObject
        let statsReportPrototype: JSObject
        let blobPrototype: JSObject
        let iceCandidateSlot: JSHostSlot
        let dataChannelEventSlot: JSHostSlot
        let iceURLSlot: JSHostSlot
        let iceErrorAddressSlot: JSHostSlot
        let iceErrorPortSlot: JSHostSlot
        let iceErrorURLSlot: JSHostSlot
        let iceErrorCodeSlot: JSHostSlot
        let iceErrorTextSlot: JSHostSlot

        init(
            dataChannelPrototype: JSObject,
            dataChannelEventPrototype: JSObject,
            iceCandidatePrototype: JSObject,
            iceEventPrototype: JSObject,
            iceErrorEventPrototype: JSObject,
            statsReportPrototype: JSObject,
            blobPrototype: JSObject,
            iceCandidateSlot: JSHostSlot,
            dataChannelEventSlot: JSHostSlot,
            iceURLSlot: JSHostSlot,
            iceErrorAddressSlot: JSHostSlot,
            iceErrorPortSlot: JSHostSlot,
            iceErrorURLSlot: JSHostSlot,
            iceErrorCodeSlot: JSHostSlot,
            iceErrorTextSlot: JSHostSlot
        ) {
            self.dataChannelPrototype = dataChannelPrototype
            self.dataChannelEventPrototype = dataChannelEventPrototype
            self.iceCandidatePrototype = iceCandidatePrototype
            self.iceEventPrototype = iceEventPrototype
            self.iceErrorEventPrototype = iceErrorEventPrototype
            self.statsReportPrototype = statsReportPrototype
            self.blobPrototype = blobPrototype
            self.iceCandidateSlot = iceCandidateSlot
            self.dataChannelEventSlot = dataChannelEventSlot
            self.iceURLSlot = iceURLSlot
            self.iceErrorAddressSlot = iceErrorAddressSlot
            self.iceErrorPortSlot = iceErrorPortSlot
            self.iceErrorURLSlot = iceErrorURLSlot
            self.iceErrorCodeSlot = iceErrorCodeSlot
            self.iceErrorTextSlot = iceErrorTextSlot
        }
    }

    /// WebRTC 1.0 §4.4.4. A listener can be the only remaining reference to a
    /// connection whose transport still has events to deliver.
    private final class Registration {
        weak var object: JSObject?
        var retained: JSObject?

        init(_ object: JSObject) { self.object = object }
    }

    private let queue: ScriptRTCEventQueue
    private let now: @Sendable () -> ContinuousClock.Instant
    private weak var events: EventInterfaces?
    // A wrapper may disappear through ARC without an explicit close or a
    // cycle pass. Only live wrappers are native event sources.
    private var registrations: [Int: Registration] = [:]
    private var nextIdentifier = 0
    private(set) var artifacts: Artifacts?

    /// A registered peer connection can enqueue native transport events after
    /// the document's current task queues become empty.
    var hasActiveConnections: Bool { registrations.values.contains { $0.object != nil } }

    init(events: EventInterfaces, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.events = events
        self.queue = ScriptRTCEventQueue(now: now)
        self.now = now
    }

    var nextDeadline: ContinuousClock.Instant? { queue.nextDeadline }
    var nextIsChannelTraffic: Bool { queue.inbox.first?.message.isChannelTraffic == true }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        queue.inbox.observe(wake)
    }

    func configure(_ artifacts: Artifacts) {
        self.artifacts = artifacts
    }

    func register(_ connection: ScriptRTCPeerConnection, on object: JSObject) {
        nextIdentifier &+= 1
        let identifier = nextIdentifier
        registrations = registrations.filter { $0.value.object != nil }
        registrations[identifier] = Registration(object)
        connection.attachTransportDelivery(identifier: identifier) { [inbox = queue.inbox, now] event in
            inbox.post(.init(identifier: identifier, event: event), at: now())
        }
    }

    func setRetained(_ retained: Bool, identifier: Int) {
        guard let registration = registrations[identifier] else { return }
        registration.retained = retained ? registration.object : nil
    }

    func unregister(identifier: Int) {
        registrations[identifier] = nil
        queue.inbox.removeAll { $0.identifier == identifier }
    }

    func discard() {
        let objects = registrations.values.compactMap(\.object)
        registrations.removeAll()
        queue.inbox.removeAll { _ in true }
        for object in objects {
            (object.hostState as? ScriptRTCPeerConnection)?.discardTransport()
        }
    }

    func deliver(
        before deadline: ContinuousClock.Instant?,
        in context: JSContext,
        checkpoint: () -> Void,
        until limit: ContinuousClock.Instant? = nil
    ) throws -> Bool {
        try queue.deliver(before: deadline, checkpoint: checkpoint, until: limit) { reply in
            try dispatch(reply, in: context)
        }
    }

    private func dispatch(_ reply: ScriptRTCEventQueue.Reply, in context: JSContext) throws {
        guard let events, let artifacts,
            let object = registrations[reply.identifier]?.object,
            let connection = object.hostState as? ScriptRTCPeerConnection
        else {
            return
        }
        try connection.deliverTransportEvent(
            reply.event,
            on: object,
            in: context,
            events: events,
            artifacts: artifacts
        )
    }
}
