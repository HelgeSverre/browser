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

    /// - Parameter breaksOff: Drops the connection after the last part, without the end of TLS.
    package init(_ parts: Data..., staysOpen: Bool = false, breaksOff: Bool = false) {
        self.parts = parts
        self.staysOpen = staysOpen
        self.breaksOff = breaksOff
    }

    package init(_ text: String, breaksOff: Bool = false) {
        self.init(Data(text.utf8), breaksOff: breaksOff)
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
    try await withLineServer(
        "gemini",
        parameters: NWParameters(tls: tls),
        port: port ?? .any,
        reply: reply,
        run: run
    )
}

private func withLineServer(
    _ scheme: String,
    parameters: NWParameters,
    port: NWEndpoint.Port = .any,
    closed: @escaping @Sendable () -> Void = {},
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
            send(reply.parts[...], of: reply, on: connection, queue: queue)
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
    queue: DispatchQueue
) {
    guard let part = parts.first else {
        if reply.breaksOff {
            connection.forceCancel()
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
    connection.send(
        content: part,
        completion: .contentProcessed { _ in
            queue.asyncAfter(deadline: .now() + .milliseconds(20)) {
                send(parts.dropFirst(), of: reply, on: connection, queue: queue)
            }
        }
    )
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
    let connections = Mutex<[NWConnection]?>([])
    defer {
        listener.cancel()
        connections.withLock {
            for connection in $0 ?? [] { connection.cancel() }
            $0 = nil
        }
    }
    listener.newConnectionHandler = { connection in
        connections.withLock {
            guard $0 != nil else { return connection.cancel() }
            $0?.append(connection)
            accept(connection, queue)
        }
    }
    let ready = AsyncThrowingStream<URL, Error> { continuation in
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                if let port = listener?.port, let url = URL(string: "\(scheme)://127.0.0.1:\(port.rawValue)/")
                {
                    continuation.yield(url)
                }
                continuation.finish()
            case .failed(let error): continuation.finish(throwing: error)
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + 5) { continuation.finish(throwing: URLError(.timedOut)) }
        listener.start(queue: queue)
    }
    var iterator = ready.makeAsyncIterator()
    guard let url = try await iterator.next() else { throw URLError(.cannotConnectToHost) }
    try await run(url)
}

func serve(
    _ connection: NWConnection,
    on queue: DispatchQueue,
    limit: Int,
    pause: DispatchTimeInterval?,
    stalledPath: String?,
    reply: @escaping LoopbackResponder<Data>
) {
    connection.start(queue: queue)
    queue.asyncAfter(deadline: .now() + 5) { [weak connection] in connection?.cancel() }
    receive(on: connection, limit: limit, pause: pause, stalledPath: stalledPath, reply: reply)
}

private func receive(
    on connection: NWConnection,
    prefix: Data = Data(),
    limit: Int,
    pause: DispatchTimeInterval?,
    stalledPath: String?,
    reply: @escaping LoopbackResponder<Data>
) {
    let remaining = limit - prefix.count
    connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { part, _, done, error in
        guard let part, error == nil else { return connection.cancel() }
        let bytes = prefix + part
        func readMore() {
            guard !done, bytes.count < limit else { return connection.cancel() }
            let next = {
                receive(
                    on: connection,
                    prefix: bytes,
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
            guard let colon = line.firstIndex(of: ":") else { return connection.cancel() }
            let value = line[line.index(after: colon)...]
            headers[line[..<colon].lowercased()] = value.trimmingCharacters(in: .whitespaces)
        }
        guard let length = Int(headers["content-length"] ?? "0"),
            (0...(limit - separator.upperBound)).contains(length)
        else {
            return connection.cancel()
        }
        let body = bytes[separator.upperBound...]
        guard body.count >= length else { return readMore() }
        let response = reply(lines[0], headers, String(decoding: body.prefix(length), as: UTF8.self))
        var text = "HTTP/1.1 \(response.headers)\r\nConnection: close\r\n"
        if let body = response.body { text += "Content-Length: \(body.count)\r\n" }
        var data = Data((text + "\r\n").utf8)
        if let body = response.body { data.append(body) }
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }
}
