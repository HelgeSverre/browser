import DOM
import JavaScript
import WebRTC

/// Realm-local WebRTC transport wrappers. They intentionally retain no native
/// transport: `PeerTransport` delivers Sendable state indications through the
/// document event loop, while the peer connection owns wrapper identity.
final class ScriptRTCIceTransport: ScriptEventTarget {
    enum State: String {
        case new
        case checking
        case connected
        case completed
        case disconnected
        case failed
        case closed
    }

    enum GatheringState: String {
        case new
        case gathering
        case complete
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var wrapperObject: JSObject?

    private(set) var state: State
    private(set) var gatheringState: GatheringState

    init(
        state: State = .new,
        gatheringState: GatheringState = .new,
        events: EventInterfaces
    ) {
        self.state = state
        self.gatheringState = gatheringState
        listeners = events.listeners.forSingleTarget()
    }

    func update(state next: State, on object: JSObject, events: EventInterfaces) throws {
        guard state != next else { return }
        state = next
        try events.dispatch(DOMEvent(type: "statechange"), on: object)
    }

    func update(gatheringState next: GatheringState, on object: JSObject, events: EventInterfaces) throws {
        guard gatheringState != next else { return }
        gatheringState = next
        try events.dispatch(DOMEvent(type: "gatheringstatechange"), on: object)
    }

    func closeWithPeerConnection() {
        state = .closed
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func releaseReferences() {
        listeners.removeAll()
        wrapperObject = nil
    }
}

final class ScriptRTCDTLSTransport: ScriptEventTarget {
    enum State: String {
        case new
        case connecting
        case connected
        case closed
        case failed
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var wrapperObject: JSObject?
    weak var iceTransportObject: JSObject?

    private(set) var state: State

    init(state: State = .new, events: EventInterfaces) {
        self.state = state
        listeners = events.listeners.forSingleTarget()
    }

    func update(state next: State, on object: JSObject, events: EventInterfaces) throws {
        guard state != next else { return }
        state = next
        try events.dispatch(DOMEvent(type: "statechange"), on: object)
    }

    func closeWithPeerConnection() {
        state = .closed
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func releaseReferences() {
        listeners.removeAll()
        wrapperObject = nil
        iceTransportObject = nil
    }
}

struct ScriptRTCTransportPrototypes {
    let ice: JSObject
    let dtls: JSObject
}

struct ScriptRTCTransportObjects {
    let iceState: ScriptRTCIceTransport
    let iceObject: JSObject
    let dtlsState: ScriptRTCDTLSTransport
    let dtlsObject: JSObject

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(.object(iceObject))
        graph.visit(.object(dtlsObject))
        iceState.visitReferences(&graph)
        dtlsState.visitReferences(&graph)
    }

    func releaseReferences() {
        iceState.releaseReferences()
        dtlsState.releaseReferences()
    }

    func closeWithPeerConnection() {
        iceState.closeWithPeerConnection()
        dtlsState.closeWithPeerConnection()
    }
}

enum ScriptRTCTransportBindings {
    private static func require<T: AnyObject>(_ value: JSValue, expected: String) throws -> T {
        guard case .object(let object) = value, let state = object.hostState as? T else {
            throw JSError.type("Expected an \(expected)")
        }
        return state
    }

    static func install(in context: JSContext, events: EventInterfaces) -> ScriptRTCTransportPrototypes {
        let ice = context.installHostInterface("RTCIceTransport", inheriting: events.targetPrototype) {
            interface in
            interface.getter("state") {
                let transport: ScriptRTCIceTransport = try require($0, expected: "RTCIceTransport")
                return .string(transport.state.rawValue)
            }
            interface.getter("gatheringState") {
                let transport: ScriptRTCIceTransport = try require($0, expected: "RTCIceTransport")
                return .string(transport.gatheringState.rawValue)
            }
            installEventHandlers(
                on: interface,
                types: ["statechange", "gatheringstatechange"],
                require: { try require($0, expected: "RTCIceTransport") as ScriptRTCIceTransport }
            )
        }
        let dtls = context.installHostInterface("RTCDtlsTransport", inheriting: events.targetPrototype) {
            interface in
            interface.getter("iceTransport") {
                let transport: ScriptRTCDTLSTransport = try require($0, expected: "RTCDtlsTransport")
                return transport.iceTransportObject.map { .object($0) } ?? .null
            }
            interface.getter("state") {
                let transport: ScriptRTCDTLSTransport = try require($0, expected: "RTCDtlsTransport")
                return .string(transport.state.rawValue)
            }
            installEventHandlers(
                on: interface,
                types: ["statechange"],
                require: { try require($0, expected: "RTCDtlsTransport") as ScriptRTCDTLSTransport }
            )
        }
        return .init(ice: ice, dtls: dtls)
    }

    static func makeObjects(
        prototypes: ScriptRTCTransportPrototypes,
        iceState: ScriptRTCIceTransport.State,
        gatheringState: ScriptRTCIceTransport.GatheringState,
        dtlsState: ScriptRTCDTLSTransport.State,
        in context: JSContext,
        events: EventInterfaces
    ) -> ScriptRTCTransportObjects {
        let iceObject = context.makeHostObject(prototype: prototypes.ice)
        let iceTransport = ScriptRTCIceTransport(
            state: iceState,
            gatheringState: gatheringState,
            events: events
        )
        iceTransport.wrapperObject = iceObject
        iceObject.hostState = iceTransport

        let dtlsObject = context.makeHostObject(prototype: prototypes.dtls)
        let dtlsTransport = ScriptRTCDTLSTransport(state: dtlsState, events: events)
        dtlsTransport.wrapperObject = dtlsObject
        dtlsTransport.iceTransportObject = iceObject
        dtlsObject.hostState = dtlsTransport

        return .init(
            iceState: iceTransport,
            iceObject: iceObject,
            dtlsState: dtlsTransport,
            dtlsObject: dtlsObject
        )
    }

    private static func installEventHandlers<T: ScriptEventTarget>(
        on interface: JSHostInterface,
        types: [String],
        require state: @escaping (JSValue) throws -> T
    ) {
        for type in types {
            interface.accessor(
                "on" + type,
                get: { receiver in
                    let transport = try state(receiver)
                    return transport.listeners.handler(type, on: transport.target)
                },
                set: { receiver, value in
                    let transport = try state(receiver)
                    transport.listeners.setHandler(type, on: transport.target, to: value)
                }
            )
        }
    }
}

extension ScriptRTCIceTransport.State {
    init(_ state: ICEConnectionState) {
        switch state {
        case .new: self = .new
        case .checking: self = .checking
        case .connected: self = .connected
        case .completed: self = .completed
        case .failed: self = .failed
        case .disconnected: self = .disconnected
        case .closed: self = .closed
        }
    }
}

extension ScriptRTCDTLSTransport.State {
    init(_ state: RTCDTLSState) {
        switch state {
        case .new: self = .new
        case .connecting: self = .connecting
        case .connected: self = .connected
        case .failed: self = .failed
        case .closed: self = .closed
        }
    }
}
