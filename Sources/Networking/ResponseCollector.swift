import Foundation
import Synchronization

/// One delegate per HTTP request. URLSession retains it until completion.
final class ResponseCollector: NSObject, URLSessionDataDelegate {
    private struct Transfer {
        var body = Data()
        var oversized = false
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    }

    private let limit: Int
    private let hop: NetworkLog.Hop?
    private let transfer = Mutex(Transfer())

    init(limit: Int, hop: NetworkLog.Hop? = nil) {
        self.hop = hop
        self.limit = limit
    }

    func load(_ task: URLSessionDataTask) async throws -> (Data, HTTPURLResponse) {
        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // A cancelled suspended task can complete before registration.
                // Register and check cancellation under the completion lock.
                let ready = transfer.withLock { state in
                    guard !Task.isCancelled else { return false }
                    state.continuation = continuation
                    return true
                }
                if ready {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // BrowserSession applies policy and cookies to every hop.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if response.expectedContentLength > Int64(limit) {
            transfer.withLock { $0.oversized = true }
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflow = transfer.withLock { state in
            guard !state.oversized, data.count <= limit - state.body.count else {
                state.oversized = true
                return true
            }
            state.body.append(data)
            return false
        }
        if overflow { dataTask.cancel() }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        hop?.collect(metrics)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let finished = transfer.withLock { state in
            defer { state = Transfer() }
            return state
        }
        guard let continuation = finished.continuation else { return }
        if finished.oversized {
            continuation.resume(throwing: BrowserSessionError.responseTooLarge)
        } else if let error {
            continuation.resume(throwing: error)
        } else if let response = task.response as? HTTPURLResponse {
            continuation.resume(returning: (finished.body, response))
        } else {
            continuation.resume(throwing: BrowserSessionError.nonHTTPResponse(task.response?.url))
        }
    }
}
