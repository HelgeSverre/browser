import Foundation
import Network
import Security
import Synchronization

/// A stream over TCP or TLS.
final class NetworkStream: ByteStream {
    private static let chunkSize = 64 * 1024

    private struct State {
        /// The first error, before closing the connection replaces it.
        var failure: NWError?
        var ended = false
    }

    private let connection: NWConnection
    private let state = Mutex(State())

    init(host: String, port: Int, security: StreamSecurity) throws {
        guard let port = UInt16(exactly: port).flatMap(NWEndpoint.Port.init(rawValue:))
        else { throw URLError(.badURL) }
        let parameters: NWParameters
        switch security {
        case .none: parameters = .tcp
        case .tls: parameters = NWParameters(tls: Self.tls())
        case .explicitTLS:
            parameters = NWParameters(tls: Self.tls())
            // The last protocol is the lowest, so this one speaks before TLS starts.
            parameters.defaultProtocolStack.applicationProtocols.append(
                NWProtocolFramer.Options(definition: ExplicitTLS.definition)
            )
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            // A refused connection waits for the network to change. Report it instead.
            case .waiting(let error), .failed(let error): self?.fail(error)
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "network-stream"))
    }

    deinit { connection.cancel() }

    private static func tls() -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        // TODO: Check the certificate. Every one is accepted for now, on purpose (#1597).
        sec_protocol_options_set_verify_block(
            options.securityProtocolOptions,
            { _, _, decide in decide(true) },
            DispatchQueue(label: "network-stream-trust")
        )
        return options
    }

    private func fail(_ error: NWError) {
        state.withLock { if $0.failure == nil { $0.failure = error } }
        connection.cancel()
    }

    private func error(_ error: NWError) -> any Error {
        URLError(state.withLock { $0.failure } ?? error)
    }

    func read() async throws -> Data? {
        if state.withLock({ $0.ended }) { return nil }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) {
                    data,
                    _,
                    isComplete,
                    error in
                    if isComplete { self.state.withLock { $0.ended = true } }
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if let error {
                        continuation.resume(throwing: self.error(error))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        } onCancel: {
            close()
        }
    }

    func write(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                connection.send(
                    content: data,
                    completion: .contentProcessed { error in
                        if let error {
                            continuation.resume(throwing: self.error(error))
                        } else {
                            continuation.resume()
                        }
                    }
                )
            }
        } onCancel: {
            close()
        }
    }

    func close() { connection.cancel() }
}

/// Asks an FTP server for TLS below the TLS layer, then passes everything through. Network framework cannot
/// add TLS to a connection that is already in use.
private final class ExplicitTLS: NWProtocolFramerImplementation {
    static let label = "AUTH TLS"
    static let definition = NWProtocolFramer.Definition(implementation: ExplicitTLS.self)

    private var received = Data()
    private var hasAsked = false

    init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while true {
            var count = 0
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 4096) { buffer, _ in
                received.append(contentsOf: buffer ?? UnsafeMutableRawBufferPointer(start: nil, count: 0))
                count = buffer?.count ?? 0
                return count
            }
            guard count > 0 else { return 0 }
            while let reply = FTPReply.next(in: &received) {
                switch (hasAsked, reply.code) {
                // The server is busy and greets later.
                case (false, 120): break
                case (false, 220):
                    hasAsked = true
                    framer.writeOutput(data: Data("AUTH TLS\r\n".utf8))
                case (true, 234):
                    framer.passThroughInput()
                    framer.passThroughOutput()
                    framer.markReady()
                    return 0
                default:
                    framer.markFailed(error: .posix(.EPROTONOSUPPORT))
                    return 0
                }
            }
        }
    }

    func handleOutput(
        framer: NWProtocolFramer.Instance,
        message: NWProtocolFramer.Message,
        messageLength: Int,
        isComplete: Bool
    ) {}

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
