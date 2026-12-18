import DOM
import Foundation
import JavaScript
import Networking

/// The realm owns state transitions and event dispatch. The network tasks only
/// exchange byte snapshots, strings and connection metadata with that realm.
final class ScriptWebSocket: ScriptEventTarget {
    private typealias Message = URLSessionWebSocketTask.Message
    private enum State: Int { case connecting, open, closing, closed }

    enum Update: Sendable {
        case open(WebSocketConnection)
        case message(URLSessionWebSocketTask.Message)
        case sent(Int)
        case close(Int, String)
        case failure
    }

    private enum Command: Sendable {
        case send(Message, Int)
        case close(Int?, String)
    }

    /// WebSockets §7. A listener can be the only remaining reference to
    /// a socket. Once closed, listener cycles belong to the wrapper alone.
    final class Registration {
        weak var object: JSObject?
        private var retained: JSObject?
        var socket: ScriptWebSocket? { object?.hostState as? ScriptWebSocket }

        init(_ object: JSObject) {
            self.object = object
            socket?.registration = self
            socket?.listeners.didChange = { [weak self] in self?.refresh() }
        }

        func refresh() {
            retained = socket?.mustRetain == true ? object : nil
        }
    }

    private struct Request: Sendable {
        let url: URL
        let owner: URL
        let protocols: [String]
        let policy: ScriptPolicy

        func connect(using session: BrowserSession) async throws -> WebSocketConnection {
            try await session.openWebSocket(
                url,
                from: owner,
                ancestors: policy.ancestorURLs,
                opaqueOrigin: policy.opaqueOrigin,
                protocols: protocols,
                requestPolicy: policy.connectionPolicy(sameOriginOnly: false, webSocket: true)
            )
        }
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    private weak var registration: Registration?
    var unregister: (() -> Void)?
    var post: @Sendable (Update) -> Void = { _ in }
    private let url: URLRecord
    private let request: Request
    private var state = State.connecting
    private var selectedProtocol = ""
    private var extensions = ""
    private var binaryType = "blob"
    private var bufferedAmount = 0.0
    private var pendingSends = 0
    private var connectionTask: Task<Void, Never>?
    private weak var connection: WebSocketConnection?
    private var commands: AsyncStream<Command>.Continuation?
    private let delivered = AsyncStream<Void>.makeStream()

    private var mustRetain: Bool {
        if state == .closed { return false }
        return state == .closing || pendingSends > 0 || listeners.observes("close")
            || listeners.observes("error") || listeners.observes("message")
            || (state == .connecting && listeners.observes("open"))
    }

    private init(
        _ arguments: [JSValue],
        in context: JSContext,
        events: EventInterfaces,
        settings: () -> ScriptRequest.Settings
    ) throws {
        guard let first = arguments.first else { throw JSError.type("WebSocket requires a URL") }
        let address = try context.string(first)
        var protocols: [String] = []
        switch arguments.dropFirst().first ?? .undefined {
        case .undefined: break
        case let value:
            let iterable = try context.forEachIterable(value) { protocols.append(try context.string($0)) }
            if !iterable { protocols.append(try context.string(value)) }
        }
        let environment = settings()
        guard var record = URLRecord.parse(address, base: environment.base()) else {
            throw JSHostException("SyntaxError", "Invalid WebSocket URL")
        }
        switch record.get(.protocol) {
        case "http:": _ = record.set(.protocol, "ws")
        case "https:": _ = record.set(.protocol, "wss")
        case "ws:", "wss:": break
        default: throw JSHostException("SyntaxError", "Invalid WebSocket scheme")
        }
        guard let endpoint = URL(string: record.href), endpoint.fragment == nil else {
            throw JSHostException("SyntaxError", "Invalid WebSocket URL or fragment")
        }
        guard protocols.allSatisfy(FetchHeader.isToken), Set(protocols).count == protocols.count else {
            throw JSHostException("SyntaxError", "Invalid or duplicate WebSocket protocol")
        }
        url = record
        request = Request(
            url: endpoint,
            owner: environment.client,
            protocols: protocols,
            policy: environment.policy
        )
        listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func start(session: BrowserSession) {
        guard state == .connecting else { return }
        let (stream, continuation) = AsyncStream<Command>.makeStream()
        commands = continuation
        connectionTask = Task { [request, post, receipts = delivered.stream] in
            do {
                let channel = try await request.connect(using: session)
                defer { channel.cancel() }
                try Task.checkCancellation()
                post(.open(channel))
                // A single writer preserves send order and puts close behind
                // pending messages without blocking receipt of new frames.
                let writer = Task {
                    do {
                        for await command in stream {
                            try Task.checkCancellation()
                            switch command {
                            case .send(let message, let count):
                                try await channel.send(message)
                                post(.sent(count))
                            case .close(let code, let reason):
                                channel.close(code: code, reason: reason)
                                return
                            }
                        }
                    } catch {
                        channel.cancel()
                    }
                }
                defer { writer.cancel() }
                // Keep at most one incoming message waiting on the document
                // or worker. A busy realm exerts backpressure on the reader.
                var iterator = receipts.makeAsyncIterator()
                while let message = try await channel.receive() {
                    try Task.checkCancellation()
                    post(.message(message))
                    guard await iterator.next() != nil else { return }
                }
                post(.close(channel.closeCode, channel.closeReason))
            } catch {
                if !Task.isCancelled { post(.failure) }
            }
        }
    }

    func discard() {
        if state == .open { connection?.close(code: 1001) }
        stop()
    }

    private func stop() {
        state = .closed
        commands?.finish()
        commands = nil
        delivered.continuation.finish()
        connectionTask?.cancel()
        connectionTask = nil
        unregister?()
        unregister = nil
        post = { _ in }
    }

    deinit {
        if state == .open { connection?.close() }
        stop()
    }

    private func send(_ value: JSValue, in context: JSContext) throws {
        let part = try ScriptBlob.Part(value, in: context)
        guard state != .connecting else {
            throw JSHostException("InvalidStateError", "WebSocket is connecting")
        }
        let message: Message
        let count: Int
        switch part {
        case .text(let text):
            count = text.utf8.count
            message = .string(text)
        case .blob, .buffer:
            let bytes = try part.snapshot(in: context)
            count = bytes.count
            message = .data(bytes)
        }
        bufferedAmount += Double(count)
        guard state == .open else { return }
        pendingSends += 1
        registration?.refresh()
        commands?.yield(.send(message, count))
    }

    private func close(_ arguments: [JSValue], in context: JSContext) throws {
        let code: Int?
        let reasonValue = arguments.dropFirst().first ?? .undefined
        switch (arguments.first ?? .undefined, reasonValue) {
        case (.undefined, .undefined): code = nil
        case (let first, _):
            let value = try context.number(first)
            code = value.isNaN ? 0 : Int(min(65535, max(0, value.rounded(.toNearestOrEven))))
        }
        let reason = try context.eventString(reasonValue)
        if let code, code != 1000, !(3000...4999).contains(code) {
            throw JSHostException("InvalidAccessError", "Invalid WebSocket close code")
        }
        guard reason.utf8.count <= 123 else {
            throw JSHostException("SyntaxError", "WebSocket close reason exceeds 123 UTF-8 bytes")
        }
        switch state {
        case .closed, .closing: return
        case .connecting:
            connectionTask?.cancel()
            post(.failure)
        case .open:
            commands?.yield(.close(code, reason))
        }
        state = .closing
        registration?.refresh()
    }

    func deliver(
        _ update: Update,
        on object: JSObject,
        in context: JSContext,
        events: EventInterfaces,
        blobPrototype: JSObject
    ) throws {
        switch update {
        case .open(let channel):
            guard state == .connecting else { return }
            state = .open
            connection = channel
            selectedProtocol = channel.selectedProtocol
            extensions = channel.extensions
            registration?.refresh()
            try events.dispatch(DOMEvent(type: "open"), on: object)
        case .message(let message):
            defer { delivered.continuation.yield() }
            guard state == .open else { return }
            let data: JSValue
            switch message {
            case .string(let text): data = .string(text)
            case .data(let bytes):
                data =
                    binaryType == "blob"
                    ? ScriptBlob.value(bytes: bytes, type: "", prototype: blobPrototype, in: context)
                    : try context.makeArrayBuffer(copying: Array(bytes))
            @unknown default: throw JSError.host("Unknown WebSocket message")
            }
            try events.dispatchMessage("message", on: object, data: data, origin: url.origin)
        case .sent(let count):
            bufferedAmount -= Double(count)
            pendingSends -= 1
            registration?.refresh()
        case .close(let code, let reason):
            // close() during CONNECTING queues a failure even if the peer
            // completed the handshake before we could deliver the open task.
            guard connectionTask?.isCancelled != true else { return }
            stop()
            try events.dispatchClose(on: object, code: code, reason: reason, clean: true)
        case .failure:
            stop()
            try events.dispatch(DOMEvent(type: "error"), on: object)
            try events.dispatchClose(on: object, code: 1006, reason: "", clean: false)
        }
    }

    private static func require(_ receiver: JSValue) throws -> ScriptWebSocket {
        guard case .object(let object) = receiver, let socket = object.hostState as? ScriptWebSocket else {
            throw JSError.type("Expected a WebSocket")
        }
        return socket
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        fetches: ScriptFetches,
        settings: @escaping () -> ScriptRequest.Settings
    ) {
        let api = context.installHostInterface("WebSocket", length: 1, inheriting: events.targetPrototype) {
            [weak context, weak events, weak fetches] object, arguments in
            guard let context, let events, let fetches else { throw JSError.host("Context closed") }
            let socket = try ScriptWebSocket(arguments, in: context, events: events, settings: settings)
            object.hostState = socket
            fetches.register(socket, on: object)
        }
        api.defineConstants(
            ["CONNECTING", "OPEN", "CLOSING", "CLOSED"].enumerated().map {
                ($1, .number(Double($0)))
            }
        )
        api.getter("url") { .string(try require($0).url.href) }
        api.getter("readyState") { .number(Double(try require($0).state.rawValue)) }
        api.getter("protocol") { .string(try require($0).selectedProtocol) }
        api.getter("extensions") { .string(try require($0).extensions) }
        api.getter("bufferedAmount") { .number(try require($0).bufferedAmount) }
        api.accessor(
            "binaryType",
            get: { .string(try require($0).binaryType) },
            set: { [weak context] receiver, value in
                let socket = try require(receiver)
                if let type = try context?.string(value), type == "blob" || type == "arraybuffer" {
                    socket.binaryType = type
                }
            }
        )
        for type in ["open", "message", "error", "close"] {
            api.accessor(
                "on" + type,
                get: { receiver in
                    let socket = try require(receiver)
                    return socket.listeners.handler(type, on: socket.target)
                },
                set: { receiver, value in
                    let socket = try require(receiver)
                    socket.listeners.setHandler(type, on: socket.target, to: value)
                }
            )
        }
        api.method("send", length: 1) { [weak context] receiver, arguments in
            let socket = try require(receiver)
            guard let context, let value = arguments.first else { throw JSError.type("Missing data") }
            try socket.send(value, in: context)
            return .undefined
        }
        api.method("close", length: 0) { [weak context] receiver, arguments in
            guard let context else { throw JSError.host("Context closed") }
            try require(receiver).close(arguments, in: context)
            return .undefined
        }
    }
}
