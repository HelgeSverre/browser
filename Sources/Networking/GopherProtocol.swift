import Foundation
import Network

/// Loads one Gopher item over TCP. As a URL protocol it shares response collection, downloads,
/// cancellation and the network log with HTTP.
final class GopherProtocol: URLProtocol, @unchecked Sendable {
    private static let chunkSize = 64 * 1024

    /// Everything below belongs to this queue. The network framework calls back on it.
    private let queue = DispatchQueue(label: "gopher")
    private var connection: NWConnection?
    private var finished = false
    private var responded = false
    /// The body so far, until it is long enough to describe.
    private var head = Data()
    /// The last bytes, after the line break that would precede them.
    private var tail = Data("\n".utf8)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.isGopherAddress == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        queue.async { self.start() }
    }

    override func stopLoading() {
        queue.async { self.close() }
    }

    private func start() {
        guard !finished else { return }
        guard let url = request.url, let address = GopherAddress(url),
            let port = UInt16(exactly: address.port).flatMap(NWEndpoint.Port.init(rawValue:))
        else { return complete(throwing: URLError(.badURL)) }
        let connection = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.send(address)
            // A refused connection waits for the network to change. Report it instead.
            case .waiting(let error), .failed(let error): self?.complete(throwing: Self.urlError(error))
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func send(_ address: GopherAddress) {
        connection?.send(
            content: address.request,
            completion: .contentProcessed { [weak self] error in
                if let error { self?.complete(throwing: Self.urlError(error)) }
            }
        )
        receive(address)
    }

    private func receive(_ address: GopherAddress) {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) {
            [weak self] data, _, isComplete, error in
            guard let self, !finished else { return }
            if let data, !data.isEmpty {
                deliver(data, of: address)
                tail = (tail + data).suffix(4)
            }
            if (isComplete && error == nil) || address.endsMenu(tail) {
                respond(to: address, isComplete: true)
                complete(throwing: nil)
            } else if let error {
                complete(throwing: Self.urlError(error))
            } else {
                receive(address)
            }
        }
    }

    private func deliver(_ data: Data, of address: GopherAddress) {
        if responded {
            client?.urlProtocol(self, didLoad: data)
        } else {
            head.append(data)
            respond(to: address, isComplete: false)
        }
    }

    private func respond(to address: GopherAddress, isComplete: Bool) {
        guard !responded, let url = request.url,
            let fields = address.headers(startingWith: head, isComplete: isComplete),
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: fields)
        else { return }
        responded = true
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !head.isEmpty { client?.urlProtocol(self, didLoad: head) }
        head = Data()
    }

    private func complete(throwing error: URLError?) {
        guard !finished else { return }
        close()
        if let error {
            client?.urlProtocol(self, didFailWithError: error)
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func close() {
        finished = true
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    private static func urlError(_ error: NWError) -> URLError {
        switch error {
        case .dns: URLError(.cannotFindHost)
        case .posix(.ECONNREFUSED), .posix(.EHOSTUNREACH), .posix(.EHOSTDOWN): URLError(.cannotConnectToHost)
        case .posix(.ENETDOWN), .posix(.ENETUNREACH): URLError(.notConnectedToInternet)
        case .posix(.ETIMEDOUT): URLError(.timedOut)
        default: URLError(.networkConnectionLost)
        }
    }
}
