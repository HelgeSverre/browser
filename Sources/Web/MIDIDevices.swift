import Synchronization

package struct MIDIEndpoint: Equatable, Sendable {
    package enum Direction: Sendable { case input, output }
    package enum Kind: Sendable { case hardware, virtualCable, softwareSynthesizer }

    /// Opaque, unique across both directions and stable across reconnects when possible.
    package let id: String
    package let direction: Direction
    package let kind: Kind
    package let manufacturer: String?
    package let name: String?
    package let version: String?

    package init(
        id: String,
        direction: Direction,
        kind: Kind = .hardware,
        manufacturer: String? = nil,
        name: String? = nil,
        version: String? = nil
    ) {
        self.id = id
        self.direction = direction
        self.kind = kind
        self.manufacturer = manufacturer
        self.name = name
        self.version = version
    }
}

package enum MIDIDeviceEvent: Equatable, Sendable {
    /// The second argument is when the event becomes ready for the document task queue.
    package typealias Receiver = @Sendable (MIDIDeviceEvent, ContinuousClock.Instant) -> Void

    package enum StartupError: Error { case initializationFailed, unsupported }
    package enum OpenError: Error { case busy, disconnected, unavailable }

    /// Initial snapshot and each subsequent change, including transient removals.
    case endpoints([MIDIEndpoint])
    case failed(StartupError)
    case opened(String)
    case openFailed(String, OpenError)
    case closed(String)
    /// A MIDI 1.0 byte chunk. Framing and SysEx filtering belong to the recipient.
    case input(String, bytes: [UInt8], received: ContinuousClock.Instant)
}

/// One session per authorized access request. Start discovery only when the client connects.
package protocol MIDIDeviceProvider: Sendable {
    /// Whether host policy permits requests for software synths. Reading this must not start discovery.
    var allowsSoftwareSynthesizers: Bool { get }
    /// Same monotonic timeline as input receipt, output deadlines and the realm's performance clock.
    var now: ContinuousClock.Instant { get }
    /// Deliver the first snapshot or startup failure before any other events, in device order.
    func connect(_ receive: @escaping MIDIDeviceEvent.Receiver) -> any MIDIDeviceSession
}

extension MIDIDeviceProvider {
    package var allowsSoftwareSynthesizers: Bool { true }
}

package protocol MIDIDeviceSession: Sendable {
    /// Replies arrive on the connection's event stream in command order.
    func open(_ id: String)
    func close(_ id: String)
    /// Submit validated bytes to an open destination. Equal deadlines retain submission order.
    func send(_ bytes: [UInt8], to id: String, at deadline: ContinuousClock.Instant)
    /// Cancel only this session's unsent data for the given destination.
    func clear(_ id: String)
    /// Release all ports and pending sends owned by this session. Ignore later commands.
    func disconnect()
}

/// Only the document or worker executor consumes events. Device callbacks never enter a realm.
final class MIDIDeviceClient: Sendable {
    private let inbox: Mutex<DocumentInbox<MIDIDeviceEvent>?>
    private var events: DocumentInbox<MIDIDeviceEvent>? { inbox.withLock { $0 } }
    let session: any MIDIDeviceSession

    init(_ devices: any MIDIDeviceProvider, wake: @escaping @Sendable () -> Void = {}) {
        let events = DocumentInbox<MIDIDeviceEvent>()
        self.inbox = Mutex(events)
        events.observe(wake)
        session = devices.connect { [weak events] event, ready in
            events?.post(event, at: ready)
        }
    }

    var nextDeadline: ContinuousClock.Instant? { events?.nextDeadline }

    func observe(_ wake: @escaping @Sendable () -> Void) {
        events?.observe(wake)
    }

    func take(before deadline: ContinuousClock.Instant? = nil) -> MIDIDeviceEvent? {
        events?.take(before: deadline)?.message
    }

    func close() {
        // Detach before asking the adapter to stop. Replies already in flight only hold a weak inbox.
        let detached = inbox.withLock { current in
            defer { current = nil }
            return current
        }
        guard let events = detached else { return }
        events.observe(nil)
        session.disconnect()
    }

    deinit { close() }
}
