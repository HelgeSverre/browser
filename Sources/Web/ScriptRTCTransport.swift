import DOM
import Foundation
import JavaScript
import WebRTC

/// Keep signaled candidates separately from the native numeric endpoints.
/// In particular, a selected mDNS candidate must retain its public name.
struct ScriptICEGeneration {
    var credentials: ICECredentials?
    var candidates: [ScriptRTCIceCandidate] = []

    mutating func add(_ candidate: ScriptRTCIceCandidate) {
        guard
            candidate.usernameFragment == nil || candidate.usernameFragment == credentials?.usernameFragment,
            !candidates.contains(where: { $0.candidate == candidate.candidate })
        else { return }
        candidates.append(candidate)
    }

    func selected(_ native: ICECandidate) -> ScriptRTCIceCandidate {
        if let match = candidates.first(where: {
            guard let value = $0.parsed else { return false }
            return value.foundation == native.foundation && value.port == Int(native.endpoint.port)
                && value.priority == Int(native.priority) && value.protocolName == native.transport.rawValue
        }) {
            return match
        }
        // An unsignaled peer-reflexive address is private.
        return ScriptRTCIceCandidate(
            candidate: "",
            sdpMid: nil,
            sdpMLineIndex: nil,
            usernameFragment: credentials?.usernameFragment,
            relayProtocol: nil,
            url: nil
        )
    }
}

final class ScriptICEInfo {
    var local = ScriptICEGeneration()
    var remote = ScriptICEGeneration()
    var role = "unknown"
    var selected: ICECandidatePair?

    private var previous: (ScriptICEGeneration, ScriptICEGeneration, ICECandidatePair?, String)?

    func beginChange() {
        if previous == nil { previous = (local, remote, selected, role) }
    }

    func commit() { previous = nil }

    func rollback() {
        guard let previous else { return }
        (local, remote, selected, role) = previous
        self.previous = nil
    }
}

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
    let info: ScriptICEInfo

    init(
        info: ScriptICEInfo,
        state: State = .new,
        gatheringState: GatheringState = .new,
        events: EventInterfaces
    ) {
        self.state = state
        self.info = info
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
        info.selected = nil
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
    var iceTransportObject: JSObject?
    var certificates: [Data] = []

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
        if let iceTransportObject { graph.visit(.object(iceTransportObject)) }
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

    var isObserved: Bool { iceState.listeners.hasAny || dtlsState.listeners.hasAny }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(.object(iceObject))
        graph.visit(.object(dtlsObject))
        graph.visit(record: iceState)
        graph.visit(record: dtlsState)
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

    static func install(in context: JSContext, events: EventInterfaces, candidatePrototype: JSObject)
        -> ScriptRTCTransportPrototypes
    {
        func candidate(_ state: ScriptRTCIceCandidate, in context: JSContext) -> JSValue {
            let object = context.makeHostObject(prototype: candidatePrototype)
            object.hostState = state
            return .object(object)
        }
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
            interface.getter("component") {
                let _: ScriptRTCIceTransport = try require($0, expected: "RTCIceTransport")
                return .string("rtp")
            }
            interface.getter("role") {
                let transport: ScriptRTCIceTransport = try require($0, expected: "RTCIceTransport")
                return .string(transport.info.role)
            }
            for (side, key) in [("Local", \ScriptICEInfo.local), ("Remote", \ScriptICEInfo.remote)] {
                interface.method("get" + side + "Parameters", length: 0) { [weak context] receiver, _ in
                    let transport: ScriptRTCIceTransport = try require(receiver, expected: "RTCIceTransport")
                    guard let context, let credentials = transport.info[keyPath: key].credentials else {
                        return .null
                    }
                    let result = try context.makeObject()
                    result["usernameFragment"] = .string(credentials.usernameFragment)
                    result["password"] = .string(credentials.password)
                    return .object(result)
                }
                interface.method("get" + side + "Candidates", length: 0) { [weak context] receiver, _ in
                    guard let context else { throw JSError.host("Context closed") }
                    let transport: ScriptRTCIceTransport = try require(receiver, expected: "RTCIceTransport")
                    return try context.makeArray(
                        transport.info[keyPath: key].candidates.map { candidate($0, in: context) }
                    )
                }
            }
            interface.method("getSelectedCandidatePair", length: 0) { [weak context] receiver, _ in
                let transport: ScriptRTCIceTransport = try require(receiver, expected: "RTCIceTransport")
                let info = transport.info
                guard let context, let pair = info.selected else { return .null }
                let object = try context.makeObject()
                object["local"] = candidate(info.local.selected(pair.local), in: context)
                object["remote"] = candidate(info.remote.selected(pair.remote), in: context)
                return .object(object)
            }
            installEventHandlers(
                on: interface,
                types: ["statechange", "gatheringstatechange", "selectedcandidatepairchange"],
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
            interface.method("getRemoteCertificates", length: 0) { [weak context] receiver, _ in
                guard let context else { throw JSError.host("Context closed") }
                let transport: ScriptRTCDTLSTransport = try require(receiver, expected: "RTCDtlsTransport")
                return try context.makeArray(
                    transport.certificates.map { try context.makeArrayBuffer(copying: Array($0)) }
                )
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
        info: ScriptICEInfo,
        prototypes: ScriptRTCTransportPrototypes,
        iceState: ScriptRTCIceTransport.State,
        gatheringState: ScriptRTCIceTransport.GatheringState,
        dtlsState: ScriptRTCDTLSTransport.State,
        in context: JSContext,
        events: EventInterfaces
    ) -> ScriptRTCTransportObjects {
        let iceObject = context.makeHostObject(prototype: prototypes.ice)
        let iceTransport = ScriptRTCIceTransport(
            info: info,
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
