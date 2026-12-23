import CryptoKit
import Foundation
import Network
import Security

/// One request of a protocol where the client sends a line and the server replies and closes.
protocol LineExchange: Sendable {
    var host: String { get }
    var port: Int { get }
    /// The line with its line break.
    var request: Data { get }
    /// Whether to use TLS, and the certificate to expect if one is known.
    var security: LineSecurity { get }

    /// The reply as an HTTP response would describe it, and the start of its body. Nil asks for more.
    func reply(startingWith head: Data, isComplete: Bool) throws(URLError) -> LineReply?
    /// Whether a reply ending with `tail` is complete although the connection is open.
    func ends(with tail: Data) -> Bool
}

struct LineReply {
    var fields: [String: String]
    var body: Data

    /// The header field that makes a download of the reply.
    static func attachment(named name: String) -> String {
        if name.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 32 && $0 != "\"" }) {
            return "attachment; filename=\"\(name)\""
        }
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return "attachment; filename*=UTF-8''\(encoded)"
    }

    /// The last name in a path, for a file saved from it.
    static func filename(in path: Data) -> String {
        let name = String(decoding: path, as: UTF8.self).split { "/\\:".contains($0) }.last ?? ""
        return name.contains { $0 != "." } ? String(name) : "Download"
    }
}

enum LineSecurity {
    case none
    case tls(expecting: ServerCertificate?)
}

extension GopherAddress: LineExchange {
    var security: LineSecurity { .none }

    func reply(startingWith head: Data, isComplete: Bool) -> LineReply? {
        headers(startingWith: head, isComplete: isComplete).map { LineReply(fields: $0, body: head) }
    }

    func ends(with tail: Data) -> Bool { endsMenu(tail) }
}

/// Loads one item over TCP or TLS. As a URL protocol it shares response collection, downloads,
/// cancellation and the network log with HTTP.
final class LineProtocol: URLProtocol, @unchecked Sendable {
    /// Carries a certificate between the session and the connection, in hexadecimal and seconds.
    static let certificateField = "Server-Certificate"
    /// Present when the connection refused the certificate and sent nothing.
    static let refusalField = "Server-Certificate-Refused"
    private static let chunkSize = 64 * 1024

    /// Everything below belongs to this queue. The network and security frameworks call back on it.
    private let queue = DispatchQueue(label: "line-protocol")
    private var connection: NWConnection?
    private var certificate: ServerCertificate?
    private var finished = false
    private var responded = false
    private var isDownload = false
    /// The reply so far, until it is long enough to describe.
    private var head = Data()
    /// The last bytes, after the line break that would precede them.
    private var tail = Data("\n".utf8)

    override class func canInit(with request: URLRequest) -> Bool {
        request.url.map { $0.isGopherAddress || $0.isGeminiAddress } ?? false
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        queue.async { self.start() }
    }

    override func stopLoading() {
        queue.async { self.close() }
    }

    private static func exchange(for request: URLRequest) -> (any LineExchange)? {
        guard let url = request.url else { return nil }
        if url.isGopherAddress { return GopherAddress(url) }
        let known = request.value(forHTTPHeaderField: certificateField).flatMap(
            ServerCertificate.init(field:)
        )
        return GeminiRequest(url, expecting: known)
    }

    private func start() {
        guard !finished else { return }
        guard let exchange = Self.exchange(for: request),
            let port = UInt16(exactly: exchange.port).flatMap(NWEndpoint.Port.init(rawValue:))
        else { return complete(throwing: URLError(.badURL)) }
        let parameters: NWParameters =
            switch exchange.security {
            case .none: .tcp
            case .tls(let known): NWParameters(tls: tls(expecting: known))
            }
        let connection = NWConnection(host: NWEndpoint.Host(exchange.host), port: port, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.send(exchange)
            // A refused connection waits for the network to change. Report it instead.
            case .waiting(let error), .failed(let error): self?.complete(throwing: Self.urlError(error))
            default: break
            }
        }
        connection.start(queue: queue)
    }

    /// Accept any certificate from a server seen for the first time. Later only the same one, or one
    /// the system trusts for this host, is accepted. Nothing is sent before that is settled.
    private func tls(expecting known: ServerCertificate?) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(
            options.securityProtocolOptions,
            { [weak self] _, trust, decide in
                let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let self, !finished,
                    let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
                else { return decide(false) }
                let presented = ServerCertificate(leaf)
                certificate = presented
                let isAccepted =
                    known == nil || known?.fingerprint == presented.fingerprint
                    || SecTrustEvaluateWithError(trust, nil)
                if !isAccepted {
                    respond(with: LineReply(fields: [Self.refusalField: "1"], body: Data()))
                    complete(throwing: nil)
                }
                decide(isAccepted)
            },
            queue
        )
        return options
    }

    private func send(_ exchange: any LineExchange) {
        connection?.send(
            content: exchange.request,
            completion: .contentProcessed { [weak self] error in
                if let error { self?.complete(throwing: Self.urlError(error)) }
            }
        )
        receive(exchange)
    }

    private func receive(_ exchange: any LineExchange) {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkSize) {
            [weak self] data, _, isComplete, error in
            guard let self, !finished else { return }
            do throws(URLError) {
                if let data, !data.isEmpty {
                    try deliver(data, of: exchange, isComplete: false)
                    tail = (tail + data).suffix(4)
                }
                if (isComplete && error == nil) || exchange.ends(with: tail) || isUnannouncedEnd(error) {
                    try deliver(Data(), of: exchange, isComplete: true)
                    complete(throwing: nil)
                } else if let error {
                    complete(throwing: Self.urlError(error))
                } else {
                    receive(exchange)
                }
            } catch {
                complete(throwing: error)
            }
        }
    }

    /// A server that closes TLS without saying so may have been cut off. Show what arrived, but do not
    /// save an incomplete file.
    private func isUnannouncedEnd(_ error: NWError?) -> Bool {
        guard case .tls(errSSLClosedNoNotify) = error else { return false }
        return !isDownload
    }

    private func deliver(_ data: Data, of exchange: any LineExchange, isComplete: Bool) throws(URLError) {
        if responded {
            if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
            return
        }
        head.append(data)
        guard let reply = try exchange.reply(startingWith: head, isComplete: isComplete) else { return }
        head = Data()
        respond(with: reply)
    }

    private func respond(with reply: LineReply) {
        var fields = reply.fields
        fields[Self.certificateField] = certificate?.field
        guard let url = request.url,
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: fields)
        else { return }
        responded = true
        isDownload = fields["Content-Disposition"] != nil
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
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
        case .tls: URLError(.secureConnectionFailed)
        case .posix(.ECONNREFUSED), .posix(.EHOSTUNREACH), .posix(.EHOSTDOWN): URLError(.cannotConnectToHost)
        case .posix(.ENETDOWN), .posix(.ENETUNREACH): URLError(.notConnectedToInternet)
        case .posix(.ETIMEDOUT): URLError(.timedOut)
        default: URLError(.networkConnectionLost)
        }
    }
}

extension ServerCertificate {
    fileprivate init(_ certificate: SecCertificate) {
        let digest = SHA256.hash(data: SecCertificateCopyData(certificate) as Data)
        self.init(
            fingerprint: digest.map { String(format: "%02x", $0) }.joined(),
            expires: SecCertificateCopyNotValidAfterDate(certificate) as Date? ?? .distantFuture
        )
    }
}
