import Foundation
import Network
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
package func withLoopbackServer(
    reply: @escaping LoopbackReply,
    run: (URL) async throws -> Void
) async throws {
    let listener = try loopbackListener(on: .any)
    listener.newConnectionLimit = 16
    try await withListener(listener, scheme: "http", run: run) { connection, queue in
        serve(connection, on: queue) { line, headers, body in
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

private func withListener(
    _ listener: NWListener,
    scheme: String,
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

func serve(_ connection: NWConnection, on queue: DispatchQueue, reply: @escaping LoopbackResponder<Data>) {
    connection.start(queue: queue)
    queue.asyncAfter(deadline: .now() + 5) { [weak connection] in connection?.cancel() }
    receive(on: connection, reply: reply)
}

private func receive(
    on connection: NWConnection,
    prefix: Data = Data(),
    reply: @escaping LoopbackResponder<Data>
) {
    let limit = 8192
    let remaining = limit - prefix.count
    connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { part, _, done, error in
        guard let part, error == nil else { return connection.cancel() }
        let bytes = prefix + part
        func readMore() {
            guard !done, bytes.count < limit else { return connection.cancel() }
            receive(on: connection, prefix: bytes, reply: reply)
        }
        guard let separator = bytes.range(of: Data("\r\n\r\n".utf8)) else { return readMore() }
        let head = String(decoding: bytes[..<separator.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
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
