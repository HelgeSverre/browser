import DOM
import Foundation
import JavaScript
import Networking

/// Implements WHATWG HTML §9.2 `EventSource` (Server-Sent Events).
/// The owning realm drives state transitions, SSE parsing and event dispatch;
/// transport transfers run through `ScriptFetches` and `BrowserSession`.
final class ScriptEventSource: ScriptEventTarget {
    private enum State: Int {
        case connecting = 0
        case open = 1
        case closed = 2
    }

    /// HTML §9.2.7. Keep the wrapper alive while active if any listener could
    /// observe future events, and release it once closed.
    final class Registration {
        weak var object: JSObject?
        private var retained: JSObject?
        var source: ScriptEventSource? { object?.hostState as? ScriptEventSource }

        init(_ object: JSObject) {
            self.object = object
            source?.registration = self
            source?.listeners.didChange = { [weak self] in self?.refresh() }
            refresh()
        }

        func refresh() {
            retained = source?.mustRetain == true ? object : nil
        }
    }

    /// Incremental WHATWG HTML §9.2.6 `text/event-stream` parser.
    /// Operates on Unicode scalar values so CRLF sequences and BOM stripping
    /// stay exact across arbitrary chunk boundaries.
    struct Parser {
        struct Dispatch {
            let type: String
            /// `nil` when the blank line had an empty data buffer (updates
            /// `lastEventId` and resets the event type without dispatching).
            let data: String?
            let lastEventId: String
        }

        private var decoder = TextEncodingInstaller.DecoderState(fatal: false, ignoreBOM: false)
        private var pendingCR = false
        private var lineBuffer = ""
        private var dataBuffer = ""
        private var eventTypeBuffer = ""
        private(set) var lastEventIdBuffer = ""
        var onReconnectionTime: ((Int64) -> Void)?

        mutating func reset(lastEventId: String) {
            decoder = TextEncodingInstaller.DecoderState(fatal: false, ignoreBOM: false)
            pendingCR = false
            lineBuffer = ""
            dataBuffer = ""
            eventTypeBuffer = ""
            lastEventIdBuffer = lastEventId
        }

        mutating func feed(_ bytes: Data, dispatch: (Dispatch) throws -> Bool) throws {
            let text = try TextEncodingInstaller.decode(Array(bytes), state: decoder, stream: true)
            for scalar in text.unicodeScalars {
                if pendingCR {
                    pendingCR = false
                    if scalar == "\n" { continue }
                }
                if scalar == "\r" {
                    pendingCR = true
                    guard try processLine(dispatch: dispatch) else { return }
                } else if scalar == "\n" {
                    guard try processLine(dispatch: dispatch) else { return }
                } else {
                    lineBuffer.unicodeScalars.append(scalar)
                }
            }
        }

        private mutating func processLine(dispatch: (Dispatch) throws -> Bool) throws -> Bool {
            let line = lineBuffer
            lineBuffer = ""
            let scalars = line.unicodeScalars
            if scalars.isEmpty {
                let id = lastEventIdBuffer
                if dataBuffer.isEmpty {
                    eventTypeBuffer = ""
                    return try dispatch(Dispatch(type: "message", data: nil, lastEventId: id))
                }
                if dataBuffer.unicodeScalars.last == "\n" {
                    dataBuffer.unicodeScalars.removeLast()
                }
                let data = dataBuffer
                let type = eventTypeBuffer.isEmpty ? "message" : eventTypeBuffer
                dataBuffer = ""
                eventTypeBuffer = ""
                return try dispatch(Dispatch(type: type, data: data, lastEventId: id))
            }
            if scalars.first == ":" { return true }
            let field: String
            let value: String
            if let colon = scalars.firstIndex(of: ":") {
                field = String(scalars[..<colon])
                var rest = scalars[scalars.index(after: colon)...]
                if rest.first == " " { rest = rest.dropFirst() }
                value = String(rest)
            } else {
                field = line
                value = ""
            }
            switch field {
            case "event":
                eventTypeBuffer = value
            case "data":
                dataBuffer.append(value)
                dataBuffer.unicodeScalars.append("\n")
            case "id":
                if !value.unicodeScalars.contains("\0") {
                    lastEventIdBuffer = value
                }
            case "retry":
                if !value.isEmpty, value.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                    let milliseconds = Int64(value)
                {
                    onReconnectionTime?(milliseconds)
                }
            default:
                break
            }
            return true
        }
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    private weak var registration: Registration?
    private weak var fetches: ScriptFetches?
    private weak var events: EventInterfaces?
    private var registrationID: Int?
    var unregister: (() -> Void)?

    private let url: URLRecord
    private let endpoint: URL
    private let client: URL
    private let policy: ScriptPolicy
    let withCredentials: Bool

    private var state = State.connecting
    private var generation = 0
    private var activeTransferID: Int?
    private var responseOrigin = ""
    private var lastEventId = ""
    /// Default reconnection time in milliseconds (user-agent defined per HTML §9.2.6).
    private var reconnectionTime: Int64 = 3000
    private var parser = Parser()

    private var mustRetain: Bool {
        state != .closed && listeners.hasAny
    }

    private init(
        _ arguments: [JSValue],
        in context: JSContext,
        events: EventInterfaces,
        fetches: ScriptFetches,
        settings: () -> ScriptRequest.Settings
    ) throws {
        guard let first = arguments.first else {
            throw JSError.type("EventSource requires a URL")
        }
        let address = try context.string(first)
        let options = arguments.dropFirst().first ?? .undefined
        let credentials: Bool
        switch options {
        case .undefined, .null:
            credentials = false
        case .object:
            credentials = try context.property("withCredentials", of: options).isTruthy
        default:
            throw JSError.type("Expected an EventSourceInit dictionary")
        }
        let environment = settings()
        guard let record = URLRecord.parse(address, base: environment.base()),
            let endpoint = URL(string: record.href)
        else {
            throw JSHostException("SyntaxError", "Invalid EventSource URL")
        }
        url = record
        self.endpoint = endpoint
        client = environment.client
        policy = environment.policy
        withCredentials = credentials
        self.events = events
        self.fetches = fetches
        listeners = events.listeners.forSingleTarget()
        parser.onReconnectionTime = { [weak self] milliseconds in
            self?.reconnectionTime = milliseconds
        }
    }

    deinit {
        stop()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func discard() {
        stop()
    }

    private func stop() {
        state = .closed
        generation &+= 1
        if let id = activeTransferID {
            activeTransferID = nil
            fetches?.cancel(id)
        }
        registrationID = nil
        unregister?()
        unregister = nil
        registration?.refresh()
    }

    private func start(id: Int, on object: JSObject, in context: JSContext) {
        registrationID = id
        guard let fetches else { return }
        connect(with: fetches, on: object, in: context)
    }

    func reconnect(on object: JSObject, in context: JSContext) {
        guard state == .connecting, let fetches else { return }
        connect(with: fetches, on: object, in: context)
    }

    private func connect(with fetches: ScriptFetches, on object: JSObject, in context: JSContext) {
        let current = generation
        var headers = AuthorRequestHeaders()
        if let accept = FetchHeader(name: "Accept", value: "text/event-stream") {
            headers.combine(accept)
        }
        if !lastEventId.isEmpty {
            // HTML §9.2.4 step 11.4: UTF-8 encode, then isomorphic decode into header value.
            let isomorphic = String(lastEventId.utf8.map { Character(UnicodeScalar($0)) })
            if let header = FetchHeader(name: "Last-Event-ID", value: isomorphic) {
                headers.combine(header)
            }
        }
        activeTransferID = fetches.enqueue(
            .stream { [weak self, weak object] update in
                guard let self, let object else { return }
                try withExtendedLifetime(object) {
                    try self.receive(update, on: object, generation: current)
                }
            },
            url: endpoint,
            client: client,
            referrer: RequestReferrer(client, policy: policy.referrerPolicy),
            method: .get,
            headers: headers,
            // Fetch §4.6: noStore sends Cache-Control/Pragma: no-cache after CORS checks
            // and prevents caching of event streams.
            cacheMode: .noStore,
            credentials: withCredentials ? .include : .sameOrigin,
            policy: policy,
            context: context
        )
    }

    private func receive(_ update: ScriptFetches.Update, on object: JSObject, generation current: Int) throws
    {
        guard state != .closed, generation == current, let events else { return }
        switch update {
        case .sent: break
        case .headers(let head):
            guard head.status == 200, head.mimeType == "text/event-stream" else {
                try failConnection(on: object, events: events)
                return
            }
            responseOrigin = URLRecord.parse(head.url.absoluteString)?.origin ?? ""
            parser.reset(lastEventId: lastEventId)
            state = .open
            registration?.refresh()
            try events.dispatch(DOMEvent(type: "open"), on: object)
        case .bytes(let data):
            guard state == .open else { return }
            try parser.feed(data) { event in
                guard state != .closed, generation == current else { return false }
                lastEventId = event.lastEventId
                guard let payload = event.data else { return true }
                try events.dispatchMessage(
                    event.type,
                    on: object,
                    data: .string(payload),
                    origin: responseOrigin,
                    lastEventID: event.lastEventId
                )
                return state != .closed && generation == current
            }
        case .policyFailure:
            try failConnection(on: object, events: events)
        case .complete, .failure, .timeout:
            try reestablish(on: object, events: events, generation: current)
        }
    }

    private func failConnection(on object: JSObject, events: EventInterfaces) throws {
        stop()
        try events.dispatch(DOMEvent(type: "error"), on: object)
    }

    private func reestablish(on object: JSObject, events: EventInterfaces, generation current: Int) throws {
        activeTransferID = nil
        state = .connecting
        registration?.refresh()
        try events.dispatch(DOMEvent(type: "error"), on: object)
        guard state == .connecting, generation == current, let id = registrationID, let fetches else {
            return
        }
        fetches.scheduleReconnect(id, after: .milliseconds(reconnectionTime))
    }

    private static func require(_ receiver: JSValue) throws -> ScriptEventSource {
        guard case .object(let object) = receiver, let source = object.hostState as? ScriptEventSource else {
            throw JSError.type("Expected an EventSource")
        }
        return source
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        fetches: ScriptFetches,
        settings: @escaping () -> ScriptRequest.Settings
    ) {
        let api = context.installHostInterface("EventSource", length: 1, inheriting: events.targetPrototype) {
            [weak context, weak events, weak fetches] object, arguments in
            guard let context, let events, let fetches else { throw JSError.host("Context closed") }
            let source = try ScriptEventSource(
                arguments,
                in: context,
                events: events,
                fetches: fetches,
                settings: settings
            )
            object.hostState = source
            let id = fetches.register(source, on: object)
            source.start(id: id, on: object, in: context)
        }
        api.defineConstants(
            ["CONNECTING", "OPEN", "CLOSED"].enumerated().map {
                ($1, .number(Double($0)))
            }
        )
        api.getter("url") { .string(try require($0).url.href) }
        api.getter("withCredentials") { .boolean(try require($0).withCredentials) }
        api.getter("readyState") { .number(Double(try require($0).state.rawValue)) }
        for type in ["open", "message", "error"] {
            api.accessor(
                "on" + type,
                get: { receiver in
                    let source = try require(receiver)
                    return source.listeners.handler(type, on: source.target)
                },
                set: { receiver, value in
                    let source = try require(receiver)
                    source.listeners.setHandler(type, on: source.target, to: value)
                }
            )
        }
        api.method("close", length: 0) { receiver, _ in
            try require(receiver).stop()
            return .undefined
        }
    }
}
