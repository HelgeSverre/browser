import Foundation
import Network
import Synchronization

/// One reader and one serial sender. The caller queues a close behind pending sends.
package final class WebSocketConnection: Sendable {
    package let selectedProtocol: String
    package let extensions: String
    private let task: URLSessionWebSocketTask
    // Releasing the browsing session invalidates its URLSession.
    private let session: BrowserSession

    init(session: BrowserSession, task: URLSessionWebSocketTask, response: HTTPURLResponse) {
        self.session = session
        self.task = task
        selectedProtocol = response.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") ?? ""
        extensions = response.value(forHTTPHeaderField: "Sec-WebSocket-Extensions") ?? ""
    }

    package func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await task.send(message)
        } onCancel: {
            self.cancel()
        }
    }

    /// Foundation ends a pending read with an error even on a normal close.
    package func receive() async throws -> URLSessionWebSocketTask.Message? {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                return try await task.receive()
            } catch {
                guard !Task.isCancelled, task.closeCode != .invalid, task.closeCode != .abnormalClosure
                else { throw error }
                return nil
            }
        } onCancel: {
            self.cancel()
        }
    }

    package var closeCode: Int { task.closeCode == .invalid ? 1006 : task.closeCode.rawValue }
    package var closeReason: String { String(decoding: task.closeReason ?? Data(), as: UTF8.self) }

    package func close(code: Int? = nil, reason: String = "") {
        let status = code.flatMap(URLSessionWebSocketTask.CloseCode.init(rawValue:))
        task.cancel(with: status ?? .noStatusReceived, reason: reason.isEmpty ? nil : Data(reason.utf8))
    }

    package func cancel() { task.cancel() }
    deinit { cancel() }
}

/// The task-specific delegate rejects redirects before the next hop and
/// completes the handshake exactly once, even if the server closes immediately.
final class WebSocketHandshake: NSObject, URLSessionWebSocketDelegate {
    private typealias Opening = CheckedContinuation<HTTPURLResponse, Error>
    private let opening = Mutex<Opening?>(nil)
    private let protocols: [String]

    init(protocols: [String]) { self.protocols = protocols }

    // Fetch §2.9. The upgrade request is an HTTP(S) fetch.
    private static let blockedPorts: Set<Int> = [
        0, 1, 7, 9, 11, 13, 15, 17, 19, 20, 21, 22, 23, 25, 37, 42, 43, 53, 69, 77, 79, 87, 95,
        101, 102, 103, 104, 109, 110, 111, 113, 115, 117, 119, 123, 135, 137, 139, 143, 161, 179, 389,
        427, 465, 512, 513, 514, 515, 526, 530, 531, 532, 540, 548, 554, 556, 563, 587, 601, 636,
        989, 990, 993, 995, 1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061, 6000, 6566,
        6665, 6666, 6667, 6668, 6669, 6679, 6697, 10080,
    ]

    static func httpURL(for url: URL) throws -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true),
            components.user == nil, components.password == nil, components.fragment == nil
        else { throw BrowserSessionError.policyRejected }
        switch components.scheme?.lowercased() {
        case "ws": components.scheme = "http"
        case "wss": components.scheme = "https"
        default: throw BrowserSessionError.unsupportedScheme(url.scheme)
        }
        guard let destination = components.url, let origin = HTTPOrigin(destination),
            !blockedPorts.contains(origin.effectivePort)
        else { throw BrowserSessionError.policyRejected }
        return destination
    }

    func open(_ task: URLSessionWebSocketTask) async throws -> HTTPURLResponse {
        task.delegate = self
        task.maximumMessageSize = .max
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                opening.withLock { $0 = continuation }
                if Task.isCancelled {
                    finish(.failure(CancellationError()))
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func finish(_ result: Result<HTTPURLResponse, Error>) {
        let continuation = opening.withLock {
            defer { $0 = nil }
            return $0
        }
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Leave TLS verification to the system. No interactive or ambient credentials.
        let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol selected: String?
    ) {
        guard let response = webSocketTask.response as? HTTPURLResponse, response.statusCode == 101,
            response.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") == selected,
            selected.map(protocols.contains) ?? protocols.isEmpty
        else { return finish(.failure(URLError(.badServerResponse))) }
        finish(.success(response))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(.failure(error ?? URLError(.badServerResponse)))
    }
}

extension URL {
    /// Numeric loopback only. DNS names need not resolve to the local machine.
    package var isLoopbackAddress: Bool {
        guard let host, !host.utf8.contains(0), !host.contains("%") else { return false }
        return IPv4Address(host)?.rawValue.first == 127 || IPv6Address(host) == .loopback
    }
}
