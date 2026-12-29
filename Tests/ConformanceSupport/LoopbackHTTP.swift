import Foundation
import Network
import Synchronization

// Also compiled directly by the standalone QA server.
package typealias LoopbackResponder<Body> =
    @Sendable (_ line: String, _ headers: [String: String], _ body: String) -> (
        headers: String, body: Body?
    )

func loopbackListener(on port: NWEndpoint.Port, parameters: NWParameters = .tcp) throws -> NWListener {
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
    return try NWListener(using: parameters)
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
