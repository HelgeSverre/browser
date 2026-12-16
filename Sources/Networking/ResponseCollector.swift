import Foundation
import Synchronization

/// One delegate per HTTP request. URLSession retains it until completion.
final class ResponseCollector: NSObject, URLSessionDataDelegate {
    struct PendingDownload: Sendable {
        let download: Download
        /// The accepted headers, or nil if the session rejected the response.
        let decide: @Sendable (Response?) -> Void
    }

    struct Received: Sendable {
        let data: Data
        let response: HTTPURLResponse
        var pending: PendingDownload?
    }

    private struct Transfer {
        var writer: DownloadWriter?
        var downloadResponse: Response?
        var body = Data()
        var oversized = false
        var continuation: CheckedContinuation<Received, Error>?
    }

    private let limit: Int
    private let downloadFolder: URL?
    private let hop: NetworkLog.Hop?
    private let transfer = Mutex(Transfer())

    init(limit: Int, downloadFolder: URL? = nil, hop: NetworkLog.Hop? = nil) {
        self.downloadFolder = downloadFolder
        self.hop = hop
        self.limit = limit
    }

    func load(_ task: URLSessionDataTask) async throws -> Received {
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
        // Give the session the headers before allowing any bytes through.
        // Once it accepts, this delegate owns the rest of the transfer.
        if let downloadFolder, let http = response as? HTTPURLResponse, http.isDownload {
            let updates = AsyncStream<Download.State>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let writer = DownloadWriter(folder: downloadFolder, response: http, updates: updates.continuation)
            let continuation = transfer.withLock { state in
                defer { state.continuation = nil }
                return state.continuation
            }
            guard let continuation else {
                completionHandler(.cancel)
                return
            }
            let download = Download(filename: writer.filename, updates: updates.stream, task: dataTask)
            let pending = PendingDownload(download: download) { [self] accepted in
                guard let accepted else {
                    completionHandler(.cancel)
                    return
                }
                transfer.withLock { state in
                    state.writer = writer
                    state.downloadResponse = accepted
                }
                completionHandler(.allow)
            }
            continuation.resume(returning: Received(data: Data(), response: http, pending: pending))
        } else if response.expectedContentLength > Int64(limit) {
            transfer.withLock { $0.oversized = true }
            completionHandler(.cancel)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let shouldCancel = transfer.withLock { state in
            if let written = state.writer?.append(data) { return !written }
            guard !state.oversized, data.count <= limit - state.body.count else {
                state.oversized = true
                return true
            }
            state.body.append(data)
            return false
        }
        if shouldCancel { dataTask.cancel() }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        hop?.collect(metrics)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var finished = transfer.withLock { state in
            defer { state = Transfer() }
            return state
        }
        if let response = finished.downloadResponse {
            if let error {
                hop?.fail(error, response: response)
            } else {
                hop?.finish(response)
            }
            finished.writer?.finish(error: error)
            return
        }
        guard let continuation = finished.continuation else { return }
        if finished.oversized {
            continuation.resume(throwing: BrowserSessionError.responseTooLarge)
        } else if let error {
            continuation.resume(throwing: error)
        } else if let response = task.response as? HTTPURLResponse {
            continuation.resume(returning: Received(data: finished.body, response: response))
        } else {
            continuation.resume(throwing: BrowserSessionError.nonHTTPResponse(task.response?.url))
        }
    }
}
