import Foundation

/// A connection that carries bytes both ways.
protocol ByteStream: Sendable {
    /// The next bytes, or nil after the last.
    func read() async throws -> Data?
    func write(_ data: Data) async throws
    /// A read or write in progress fails.
    func close()
}

enum StreamSecurity: Sendable {
    case none
    case tls(FileServerTrust)
    /// TLS that starts once the client asked for it with `AUTH TLS` (RFC 4217 §4). The stream has then read
    /// the server's greeting.
    case explicitTLS(FileServerTrust)
}

/// Opens a stream without waiting for the server.
typealias StreamConnector =
    @Sendable (_ host: String, _ port: Int, _ security: StreamSecurity) throws ->
    any ByteStream

/// Reads a stream in the portions a protocol asks for.
final class StreamReader {
    private let stream: any ByteStream
    private var buffer = Data()

    init(_ stream: any ByteStream) { self.stream = stream }

    func bytes(_ count: Int) async throws -> Data {
        while buffer.count < count { try await fill() }
        return take(count)
    }

    /// One line without its line break, which is CRLF or LF.
    func line() async throws -> Data {
        while true {
            if let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = take(end - buffer.startIndex + 1).dropLast()
                return Data(line.last == UInt8(ascii: "\r") ? line.dropLast() : line)
            }
            try await fill()
        }
    }

    private func fill() async throws {
        guard let data = try await stream.read() else { throw URLError(.networkConnectionLost) }
        buffer.append(data)
    }

    private func take(_ count: Int) -> Data {
        defer { buffer.removeFirst(count) }
        return Data(buffer.prefix(count))
    }
}

extension URLError {
    /// An error with an explanation for the user, such as the server's own words.
    init(_ code: Code, saying message: String) {
        self.init(code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
