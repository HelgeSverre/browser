import Foundation
import Network
import Networking
import Security
import Synchronization

package typealias LoopbackReply = LoopbackResponder<String>
package typealias LoopbackResponder<Body> =
    @Sendable (_ line: String, _ headers: [String: String], _ body: String) -> (
        headers: String, body: Body?
    )

func loopbackListener(on port: NWEndpoint.Port, parameters: NWParameters = .tcp) throws -> NWListener {
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
    return try NWListener(using: parameters)
}

/// Serve up to 16 small, fixed-length HTTP requests on loopback, one per connection.
///
/// - Parameters:
///   - limit: The most bytes to accept in one request. A longer one loses its connection.
///   - pause: How long to wait before each further read of a request, so that its body takes time to send.
///   - stalledPath: Never read a body sent to this path, so that the client cannot finish sending it.
package func withLoopbackServer(
    limit: Int = 8192,
    pause: DispatchTimeInterval? = nil,
    stalledPath: String? = nil,
    reply: @escaping LoopbackReply,
    isolation: isolated (any Actor)? = #isolation,
    run: (URL) async throws -> Void
) async throws {
    let listener = try loopbackListener(on: .any)
    listener.newConnectionLimit = 16
    try await withListener(listener, scheme: "http", run: run) { connection, queue in
        serve(connection, on: queue, limit: limit, pause: pause, stalledPath: stalledPath) {
            line,
            headers,
            body in
            let response = reply(line, headers, body)
            return (response.headers, response.body.map { Data($0.utf8) })
        }
    }
}

package func withWebSocketEchoServer(
    selectedProtocol: String? = nil,
    headers: [(name: String, value: String)] = [],
    run: (URL) async throws -> Void
) async throws {
    let options = NWProtocolWebSocket.Options()
    options.setClientRequestHandler(.global()) { _, _ in
        .init(status: .accept, subprotocol: selectedProtocol, additionalHeaders: headers)
    }
    let parameters = NWParameters.tcp
    parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
    let listener = try loopbackListener(on: .any, parameters: parameters)
    try await withListener(listener, scheme: "ws", run: run) { connection, queue in
        connection.start(queue: queue)
        echo(on: connection)
    }
}

/// The bytes of a reply, sent part by part. An open connection waits for the client to close it.
package struct ServerReply: Sendable {
    let parts: [Data]
    let staysOpen: Bool
    let breaksOff: Bool
    let breakAfter: AsyncStream<Void>?

    /// - Parameters:
    ///   - breaksOff: Drops the connection after the last part, without the end of TLS.
    ///   - breakAfter: Holds the connection open until this stream finishes before breaking off.
    package init(
        _ parts: Data...,
        staysOpen: Bool = false,
        breaksOff: Bool = false,
        breakAfter: AsyncStream<Void>? = nil
    ) {
        self.parts = parts
        self.staysOpen = staysOpen
        self.breaksOff = breaksOff
        self.breakAfter = breakAfter
    }

    package init(_ text: String, breaksOff: Bool = false, breakAfter: AsyncStream<Void>? = nil) {
        self.init(Data(text.utf8), breaksOff: breaksOff, breakAfter: breakAfter)
    }
}

/// Serve Gopher on loopback. `reply` gets every byte of the request line, with its line break.
package func withGopherServer(
    closed: @escaping @Sendable () -> Void = {},
    reply: @escaping @Sendable (Data) -> ServerReply,
    isolation: isolated (any Actor)? = #isolation,
    run: (URL) async throws -> Void
) async throws {
    try await withLineServer("gopher", parameters: .tcp, closed: closed, reply: reply, run: run)
}

/// Serve Gemini on loopback with a certificate of its own. On the port of an earlier server it stands in
/// for one that changed its certificate.
///
/// - Parameter client: Gets the certificate of each client. A client without one is refused.
package func withGeminiServer(
    port: Int? = nil,
    maximumTLS version: tls_protocol_version_t = .TLSv13,
    client: (@Sendable (Data) -> Void)? = nil,
    reply: @escaping @Sendable (Data) -> ServerReply,
    isolation: isolated (any Actor)? = #isolation,
    run: (URL) async throws -> Void
) async throws {
    let port = port.flatMap { UInt16(exactly: $0) }.flatMap(NWEndpoint.Port.init(rawValue:))
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    guard let identity = try ClientIdentity(named: "loopback.test").securityIdentity
    else { throw URLError(.clientCertificateRejected) }
    sec_protocol_options_set_local_identity(options, identity)
    sec_protocol_options_set_max_tls_protocol_version(options, version)
    if let client {
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_verify_block(
            options,
            { _, trust, decide in
                let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
                if let leaf = chain?.first { client(SecCertificateCopyData(leaf) as Data) }
                decide(chain?.isEmpty == false)
            },
            DispatchQueue(label: "loopback-clients")
        )
    }
    let abruptClose = AbruptCloseFramer.Controller()
    let parameters = NWParameters(tls: tls)
    // The last protocol is the lowest, so this one sits below TLS and can omit `close_notify`.
    parameters.defaultProtocolStack.applicationProtocols.append(
        AbruptCloseFramer.options(controller: abruptClose)
    )
    try await withLineServer(
        "gemini",
        parameters: parameters,
        port: port ?? .any,
        abruptClose: abruptClose,
        reply: reply,
        run: run
    )
}

private func withLineServer(
    _ scheme: String,
    parameters: NWParameters,
    port: NWEndpoint.Port = .any,
    closed: @escaping @Sendable () -> Void = {},
    abruptClose: AbruptCloseFramer.Controller? = nil,
    reply: @escaping @Sendable (Data) -> ServerReply,
    isolation: isolated (any Actor)? = #isolation,
    run: (URL) async throws -> Void
) async throws {
    (parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
    parameters.allowLocalEndpointReuse = true
    let listener = try loopbackListener(on: port, parameters: parameters)
    try await withListener(listener, scheme: scheme, run: run) { connection, queue in
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
            guard let data else { return connection.cancel() }
            let reply = reply(data)
            send(reply.parts[...], of: reply, on: connection, queue: queue, abruptClose: abruptClose)
            guard reply.staysOpen else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in closed() }
        }
    }
}

/// Pause between the parts so that the client reads them separately.
private func send(
    _ parts: ArraySlice<Data>,
    of reply: ServerReply,
    on connection: NWConnection,
    queue: DispatchQueue,
    abruptClose: AbruptCloseFramer.Controller?
) {
    guard let part = parts.first else {
        if reply.breaksOff {
            let close: @Sendable () -> Void = {
                if let port = remotePort(of: connection.endpoint) {
                    abruptClose?.suppressOutput(for: port)
                }
                // Closing gracefully after suppressing TLS shutdown records delivers all queued data
                // followed by a TCP FIN, without a `close_notify` alert or a racing TCP RST.
                connection.cancel()
            }
            if let breakAfter = reply.breakAfter {
                Task {
                    for await _ in breakAfter {}
                    queue.async(execute: close)
                }
            } else {
                close()
            }
        } else if !reply.staysOpen {
            // The final message closes TLS properly, which tells the client that nothing is missing.
            connection.send(
                content: nil,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { _ in connection.cancel() }
            )
        }
        return
    }
    let rest = parts.dropFirst()
    connection.send(
        content: part,
        completion: .contentProcessed { _ in
            if rest.isEmpty {
                send(rest, of: reply, on: connection, queue: queue, abruptClose: abruptClose)
            } else {
                queue.asyncAfter(deadline: .now() + .milliseconds(20)) {
                    send(rest, of: reply, on: connection, queue: queue, abruptClose: abruptClose)
                }
            }
        }
    )
}

private func remotePort(of endpoint: NWEndpoint?) -> UInt16? {
    guard case .hostPort(_, let port) = endpoint else { return nil }
    return port.rawValue
}

/// Sits below TLS on the test server so `breaksOff` can omit the TLS `close_notify` alert while
/// still ending TCP cleanly with FIN instead of racing unread data with `forceCancel()` (RST).
private final class AbruptCloseFramer: NWProtocolFramerImplementation {
    static let label = "Abrupt TLS close"
    private static let definition = NWProtocolFramer.Definition(implementation: AbruptCloseFramer.self)
    private static let key = "controller"

    final class Controller: Sendable {
        private let suppressed = Mutex<Set<UInt16>>([])

        func suppressOutput(for port: UInt16) {
            suppressed.withLock { _ = $0.insert(port) }
        }

        func isSuppressed(_ port: UInt16) -> Bool {
            suppressed.withLock { $0.contains(port) }
        }

        func remove(_ port: UInt16) {
            suppressed.withLock { _ = $0.remove(port) }
        }
    }

    static func options(controller: Controller) -> NWProtocolFramer.Options {
        let options = NWProtocolFramer.Options(definition: definition)
        options[key] = controller
        return options
    }

    private let controller: Controller?

    init(framer: NWProtocolFramer.Instance) {
        controller = framer.options[Self.key] as? Controller
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        framer.passThroughInput()
        return .ready
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int { 0 }

    func handleOutput(
        framer: NWProtocolFramer.Instance,
        message: NWProtocolFramer.Message,
        messageLength: Int,
        isComplete: Bool
    ) {
        if let port = remotePort(of: framer.remote), controller?.isSuppressed(port) == true {
            _ = framer.parseOutput(minimumIncompleteLength: 0, maximumLength: messageLength) { buffer, _ in
                buffer?.count ?? 0
            }
            return
        }
        do {
            try framer.writeOutputNoCopy(length: messageLength)
        } catch {
            framer.markFailed(error: error as? NWError)
        }
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}

    func stop(framer: NWProtocolFramer.Instance) -> Bool {
        if let port = remotePort(of: framer.remote) { controller?.remove(port) }
        return true
    }

    func cleanup(framer: NWProtocolFramer.Instance) {
        if let port = remotePort(of: framer.remote) { controller?.remove(port) }
    }
}

private func echo(on connection: NWConnection) {
    connection.receiveMessage { data, context, _, error in
        guard error == nil,
            let frame = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
        else { return connection.cancel() }
        let reply = NWProtocolWebSocket.Metadata(opcode: frame.opcode)
        if frame.opcode == .close { reply.closeCode = frame.closeCode }
        let context = NWConnection.ContentContext(identifier: "echo", metadata: [reply])
        connection.send(
            content: data,
            contentContext: context,
            completion: .contentProcessed { error in
                if error != nil || frame.opcode == .close { return connection.cancel() }
                echo(on: connection)
            }
        )
    }
}

func withListener(
    _ listener: NWListener,
    scheme: String,
    isolation: isolated (any Actor)? = #isolation,
    run: (URL) async throws -> Void,
    accept: @escaping @Sendable (NWConnection, DispatchQueue) -> Void
) async throws {
    let queue = DispatchQueue(label: "loopback")
    struct ListenerState {
        var ready: CheckedContinuation<URL, Error>?
        var readyResult: Result<URL, Error>?
        var isCancelled = false
        var cancelled: CheckedContinuation<Void, Never>?
        var connections: [NWConnection]? = []
    }
    let state = Mutex(ListenerState())

    @Sendable func finishReady(_ result: Result<URL, Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<URL, Error>? in
            guard state.readyResult == nil else { return nil }
            state.readyResult = result
            let ready = state.ready
            state.ready = nil
            return ready
        }
        continuation?.resume(with: result)
    }

    func stop() async {
        let active = state.withLock { state -> [NWConnection] in
            let current = state.connections ?? []
            state.connections = nil
            return current
        }
        for connection in active { connection.cancel() }
        listener.cancel()
        // Wait for Network.framework to finish tearing down the listener socket so a subsequent
        // listener reusing the same port does not race the closing socket and fail with EADDRINUSE.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyCancelled = state.withLock { state -> Bool in
                if state.isCancelled { return true }
                state.cancelled = continuation
                return false
            }
            if alreadyCancelled { continuation.resume() }
        }
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
    }

    listener.newConnectionHandler = { connection in
        let accepted = state.withLock { state -> Bool in
            guard state.connections != nil else { return false }
            state.connections?.append(connection)
            return true
        }
        if accepted {
            accept(connection, queue)
        } else {
            connection.cancel()
        }
    }

    listener.stateUpdateHandler = { [weak listener] listenerState in
        switch listenerState {
        case .ready:
            if let port = listener?.port,
                let url = URL(string: "\(scheme)://127.0.0.1:\(port.rawValue)/")
            {
                finishReady(.success(url))
            } else {
                finishReady(.failure(URLError(.cannotConnectToHost)))
            }
        case .failed(let error):
            finishReady(.failure(error))
        case .cancelled:
            let (ready, cancelled) = state.withLock {
                state -> (CheckedContinuation<URL, Error>?, CheckedContinuation<Void, Never>?) in
                state.isCancelled = true
                let ready: CheckedContinuation<URL, Error>?
                if state.readyResult == nil {
                    state.readyResult = .failure(CancellationError())
                    ready = state.ready
                    state.ready = nil
                } else {
                    ready = nil
                }
                let cancelled = state.cancelled
                state.cancelled = nil
                return (ready, cancelled)
            }
            ready?.resume(throwing: CancellationError())
            cancelled?.resume()
        default:
            break
        }
    }

    queue.asyncAfter(deadline: .now() + 5) { finishReady(.failure(URLError(.timedOut))) }
    listener.start(queue: queue)

    let outcome: Result<Void, Error>
    do {
        let url = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<URL, Error>? in
                    if let result = state.readyResult { return result }
                    state.ready = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            listener.cancel()
        }
        try await run(url)
        outcome = .success(())
    } catch {
        outcome = .failure(error)
    }
    await stop()
    try outcome.get()
}

func serve(
    _ connection: NWConnection,
    on queue: DispatchQueue,
    limit: Int,
    pause: DispatchTimeInterval?,
    stalledPath: String?,
    reply: @escaping LoopbackResponder<Data>
) {
    let finished = Mutex(false)
    let finish: @Sendable () -> Void = { [weak connection] in
        finished.withLock { $0 = true }
        connection?.cancel()
    }
    connection.start(queue: queue)
    queue.asyncAfter(deadline: .now() + 5) { [weak connection] in
        let shouldCancel = finished.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        guard shouldCancel, let connection else { return }
        FileHandle.standardError.write(
            Data("LoopbackServer: closing stalled connection after 5s\n".utf8)
        )
        connection.cancel()
    }
    receive(
        on: connection,
        finish: finish,
        limit: limit,
        pause: pause,
        stalledPath: stalledPath,
        reply: reply
    )
}

private func receive(
    on connection: NWConnection,
    prefix: Data = Data(),
    finish: @escaping @Sendable () -> Void,
    limit: Int,
    pause: DispatchTimeInterval?,
    stalledPath: String?,
    reply: @escaping LoopbackResponder<Data>
) {
    let remaining = limit - prefix.count
    connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { part, _, done, error in
        guard let part, error == nil else { return finish() }
        let bytes = prefix + part
        func readMore() {
            guard !done, bytes.count < limit else { return finish() }
            let next = {
                receive(
                    on: connection,
                    prefix: bytes,
                    finish: finish,
                    limit: limit,
                    pause: pause,
                    stalledPath: stalledPath,
                    reply: reply
                )
            }
            if let pause, let queue = connection.queue {
                queue.asyncAfter(deadline: .now() + pause, execute: next)
            } else {
                next()
            }
        }
        guard let separator = bytes.range(of: Data("\r\n\r\n".utf8)) else { return readMore() }
        let head = String(decoding: bytes[..<separator.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        if let stalledPath, lines[0].contains(" \(stalledPath) ") { return }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return finish() }
            let value = line[line.index(after: colon)...]
            headers[line[..<colon].lowercased()] = value.trimmingCharacters(in: .whitespaces)
        }
        guard let length = Int(headers["content-length"] ?? "0"),
            (0...(limit - separator.upperBound)).contains(length)
        else {
            return finish()
        }
        let body = bytes[separator.upperBound...]
        guard body.count >= length else { return readMore() }
        let response = reply(lines[0], headers, String(decoding: body.prefix(length), as: UTF8.self))
        var text = "HTTP/1.1 \(response.headers)\r\nConnection: close\r\n"
        if let body = response.body { text += "Content-Length: \(body.count)\r\n" }
        var data = Data((text + "\r\n").utf8)
        if let body = response.body { data.append(body) }
        // Send as a final message so TCP finishes flushing before closing the socket.
        connection.send(
            content: data,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { _ in finish() }
        )
    }
}
