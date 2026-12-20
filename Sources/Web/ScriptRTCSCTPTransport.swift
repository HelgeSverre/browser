import DOM
import JavaScript

/// Document-realm state for WebRTC's SCTP association. The packet association
/// itself remains owned by `PeerTransport`; this object only presents its
/// observable WebRTC lifecycle to JavaScript.
final class ScriptRTCSCTPTransport: ScriptEventTarget {
    enum State: String {
        case connecting
        case connected
        case closed
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var wrapperObject: JSObject?
    /// The peer connection owns this object's lifetime and visits it during
    /// collection; the SCTP state keeps only the Web IDL association.
    weak var dtlsTransportObject: JSObject?

    private(set) var state: State = .connecting
    private(set) var maxMessageSize: Double
    private(set) var maxChannels: UInt16?

    init(
        remoteMaxMessageSize: UInt64?,
        dtlsTransportObject: JSObject,
        events: EventInterfaces
    ) {
        listeners = events.listeners.forSingleTarget()
        maxMessageSize = Self.messageSize(remoteMaxMessageSize)
        self.dtlsTransportObject = dtlsTransportObject
    }

    func updateRemoteMaxMessageSize(_ remoteMaxMessageSize: UInt64?) {
        maxMessageSize = Self.messageSize(remoteMaxMessageSize)
    }

    func connected(
        maxChannels: UInt16,
        on object: JSObject,
        events: EventInterfaces
    ) throws {
        guard state == .connecting else { return }
        self.maxChannels = maxChannels
        state = .connected
        try events.dispatch(DOMEvent(type: "statechange"), on: object)
    }

    func closed(on object: JSObject, events: EventInterfaces) throws {
        guard state != .closed else { return }
        state = .closed
        try events.dispatch(DOMEvent(type: "statechange"), on: object)
    }

    /// Closing an RTCPeerConnection does not dispatch its own SCTP event task.
    func closeWithPeerConnection() {
        state = .closed
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func releaseReferences() {
        listeners.removeAll()
        wrapperObject = nil
        dtlsTransportObject = nil
    }

    private static func messageSize(_ remote: UInt64?) -> Double {
        // RFC 8841 defaults an absent remote max-message-size to 65536. A
        // value of zero means the peer imposes no message-size limit; this
        // browser's SCTP implementation has no finite local send limit.
        switch remote ?? 65_536 {
        case 0:
            .infinity
        case let value:
            Double(value)
        }
    }
}
