import Foundation
import Synchronization

/// Single-use body. Reading to EOF returns nil on all subsequent reads.
/// There can be at most one outstanding read, and losing the last owner
/// stops the transport even when no read has been requested.
package final class ResponseStream: Sendable {
    package let head: Response
    private let task: URLSessionDataTask
    private let collector: ResponseCollector
    // BrowserSession invalidates its URLSession upon release.
    private let session: BrowserSession

    init(head: Response, task: URLSessionDataTask, collector: ResponseCollector, session: BrowserSession) {
        self.head = head
        self.task = task
        self.collector = collector
        self.session = session
    }

    package func next() async throws -> Data? {
        try await collector.next(task)
    }

    package func completedTiming() -> NavigationFetchTiming? {
        collector.completedTiming()
    }

    package func cancel() { collector.cancel(task) }

    deinit { cancel() }
}

/// One delegate per HTTP request. URLSession retains it until completion.
/// A streaming request hands the response decision back to BrowserSession
/// before accepting the body. Buffered requests still complete at EOF.
final class ResponseCollector: NSObject, URLSessionDataDelegate {
    struct PendingDownload: Sendable {
        let download: Download
        let writer: DownloadWriter
    }

    struct Received: Sendable {
        let data: Data
        let response: HTTPURLResponse
        var pending: PendingDownload?
        var responseStart: ContinuousClock.Instant?
        var responseEnd = ContinuousClock.now
        var transaction: URLSessionTaskTransactionMetrics?
    }

    private static let chunkSize = 64 * 1024
    private typealias Head = CheckedContinuation<Received, Error>
    private typealias Decision = @Sendable (URLSession.ResponseDisposition) -> Void
    private struct Transfer {
        var head: Head?
        var decision: Decision?
        var reader: CheckedContinuation<Data?, Error>?
        var body = Data()
        var count = 0
        var suspended = false
        var closed = false
        var finished = false
        var error: Error?
        var approved: Response?
        var writer: DownloadWriter?
        var preview = Data()
        var metrics: URLSessionTaskMetrics?
        var responseStart: ContinuousClock.Instant?
        var timingBuilder: (@Sendable (Received) -> NavigationFetchTiming)?
        var completedTiming: NavigationFetchTiming?

        mutating func read() -> Data {
            let size = min(body.count, chunkSize)
            let chunk = body.withUnsafeBytes { Data($0.prefix(size)) }
            body.removeFirst(size)
            if body.isEmpty { body = Data() }
            return chunk
        }
    }

    private let limit: Int
    private let downloadFolder: URL?
    private let savedFilename: String?
    private let transfers: DownloadTransfers
    private let hop: NetworkLog.Hop?
    private let streaming: Bool
    private let allowCaching: Bool
    private let networkHints: NetworkHints?
    private let timingForDocument: Bool
    private let bodySent: (@Sendable (Int) -> Void)?
    private let transfer = Mutex(Transfer())

    init(
        limit: Int,
        downloadFolder: URL?,
        savedFilename: String? = nil,
        transfers: DownloadTransfers,
        hop: NetworkLog.Hop?,
        streaming: Bool,
        allowCaching: Bool = true,
        networkHints: NetworkHints? = nil,
        timingForDocument: Bool = false,
        bodySent: (@Sendable (Int) -> Void)? = nil
    ) {
        self.downloadFolder = downloadFolder
        self.savedFilename = savedFilename
        self.transfers = transfers
        self.hop = hop
        self.limit = limit
        self.streaming = streaming
        self.allowCaching = allowCaching
        self.networkHints = networkHints
        self.timingForDocument = timingForDocument
        self.bodySent = bodySent
    }

    func load(_ task: URLSessionDataTask) async throws -> Received {
        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = transfer.withLock { state in
                    guard !Task.isCancelled, !state.closed else { return false }
                    state.head = continuation
                    return true
                }
                if ready { task.resume() } else { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            self.cancel(task)
        }
    }

    /// Only called for an allowed, final streaming response. The inspector
    /// gets the unfiltered metadata separately from the script-facing head.
    func accept(
        _ response: Response,
        pending: PendingDownload?,
        makeTiming: (@Sendable (Received) -> NavigationFetchTiming)? = nil
    ) throws {
        let decision = try transfer.withLock { state -> Decision? in
            if let error = state.error { throw error }
            if let pending {
                guard !state.closed else { throw CancellationError() }
                try transfers.accept(pending.download.task)
                state.writer = pending.writer
            }
            state.approved = response
            state.timingBuilder = makeTiming
            defer { state.decision = nil }
            return state.decision
        }
        decision?(.allow)
    }

    func completedTiming() -> NavigationFetchTiming? {
        transfer.withLock { $0.completedTiming }
    }

    func next(_ task: URLSessionDataTask) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reader in
                let result = transfer.withLock { state -> Result<Data?, Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if state.reader != nil { return .failure(URLError(.requestBodyStreamExhausted)) }
                    if !state.body.isEmpty {
                        let chunk = state.read()
                        if state.suspended && !state.closed && state.body.count < Self.chunkSize {
                            state.suspended = false
                            task.resume()
                        }
                        return .success(chunk)
                    }
                    if state.finished {
                        if let error = state.error { return .failure(error) }
                        return .success(nil)
                    }
                    state.reader = reader
                    return nil
                }
                if let result { reader.resume(with: result) }
            }
        } onCancel: {
            self.cancel(task)
        }
    }

    func cancel(_ task: URLSessionDataTask) {
        finish(task, error: CancellationError(), cancel: true)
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
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        bodySent?(Int(totalBytesSent))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        willCacheResponse proposedResponse: CachedURLResponse,
        completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void
    ) {
        // Ignoring cached data prevents reads only. Decline writes separately.
        completionHandler(allowCaching ? proposedResponse : nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if timingForDocument { transfer.withLock { $0.responseStart = .now } }
        // URLSession never says when it has sent an empty body. Only a response proves that it did: an
        // earlier report would also announce the end of an upload whose connection then fails.
        bodySent?(Int(dataTask.countOfBytesSent))
        var pending: PendingDownload?
        if let downloadFolder, let http = response as? HTTPURLResponse,
            http.isDownload || savedFilename != nil && http.hasWholeBody
        {
            // Attachments stream to disk outside any caller's in-memory size limit.
            // No file is opened and no writer is installed until the session accepts.
            let updates = AsyncStream<Download.State>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let writer = DownloadWriter(
                folder: downloadFolder,
                response: http,
                savedAs: savedFilename,
                updates: updates.continuation
            )
            let download = Download(
                filename: writer.filename,
                total: writer.total,
                updates: updates.stream,
                task: dataTask
            )
            pending = PendingDownload(download: download, writer: writer)
        } else if dataTask.originalRequest?.httpMethod != "HEAD",
            response.expectedContentLength > Int64(limit)
        {
            // HEAD reports the size of the corresponding GET without transferring its body.
            finish(dataTask, error: BrowserSessionError.responseTooLarge)
            completionHandler(.cancel)
            return
        }
        if !streaming && pending == nil {
            completionHandler(.allow)
        } else if let http = response as? HTTPURLResponse {
            let head = transfer.withLock { state -> Head? in
                guard let head = state.head else { return nil }
                state.head = nil
                state.decision = completionHandler
                return head
            }
            if let head {
                head.resume(returning: Received(data: Data(), response: http, pending: pending))
            } else {
                completionHandler(.cancel)
            }
        } else {
            finish(dataTask, error: BrowserSessionError.nonHTTPResponse(response.url))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        var delivery: (CheckedContinuation<Data?, Error>, Data)?
        let failure = transfer.withLock { state -> Error? in
            guard !state.closed else { return nil }
            if let written = state.writer?.append(data) {
                guard written else { return URLError(.cannotWriteToFile) }
            } else {
                guard data.count <= limit - state.count else { return BrowserSessionError.responseTooLarge }
                state.body.append(data)
            }
            state.count += data.count
            if state.approved != nil, hop?.isRecording == true {
                // Downloads stream to disk. Retain only the first delivered chunk for their preview.
                if state.writer == nil || state.preview.isEmpty { state.preview.append(data) }
            }
            guard streaming else { return nil }
            if let reader = state.reader {
                state.reader = nil
                delivery = (reader, state.read())
            }
            // Allow one extra read ahead. The next read resumes the transport.
            if !state.suspended && state.body.count >= 2 * Self.chunkSize {
                state.suspended = true
                dataTask.suspend()
            }
            return nil
        }
        // Resuming needs the Swift task's status lock. Cancellation can hold
        // that lock while entering finish(), which takes the transfer lock.
        if let (reader, chunk) = delivery { reader.resume(returning: chunk) }
        if let failure {
            finish(dataTask, error: failure)
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        hop?.collect(metrics)
        transfer.withLock { if !$0.closed { $0.metrics = metrics } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(task, error: error)
    }

    private func finish(_ task: URLSessionTask, error: Error?, cancel: Bool = false) {
        let end = ContinuousClock.now
        let completed = transfer.withLock { state -> Transfer? in
            if cancel && !state.body.isEmpty {
                state.body = Data()
                state.error = error
            }
            guard !state.closed else { return nil }
            state.closed = true
            state.error = error
            defer {
                state.head = nil
                state.decision = nil
                if !streaming { state.body = Data() }
                state.preview = Data()
                state.approved = nil
                state.writer = nil
                state.metrics = nil
                state.timingBuilder = nil
            }
            return state
        }
        guard let completed else { return }
        if completed.error == nil, let metrics = completed.metrics {
            networkHints?.record(metrics)
        }
        completed.decision?(.cancel)
        if cancel { task.cancel() }
        if let response = completed.approved {
            if let error = completed.error {
                hop?.fail(error, response: response, decodedSize: completed.count)
            } else {
                hop?.finish(response, preview: completed.preview, decodedSize: completed.count)
            }
        }
        if var writer = completed.writer {
            writer.finish(error: completed.error)
            transfers.finish(task)
        }
        let finalTiming: NavigationFetchTiming? =
            if completed.error == nil,
                let builder = completed.timingBuilder,
                let http = task.response as? HTTPURLResponse
            {
                builder(
                    Received(
                        data: Data(),
                        response: http,
                        responseStart: completed.responseStart,
                        responseEnd: end,
                        transaction: timingForDocument ? completed.metrics?.transactionMetrics.last : nil
                    )
                )
            } else {
                nil
            }
        // Publish EOF only after the corresponding inspector update. A read
        // racing that update waits here, without invoking observers under lock.
        let reader = transfer.withLock { state in
            state.completedTiming = finalTiming
            state.finished = true
            defer { state.reader = nil }
            return state.reader
        }
        if let error = completed.error {
            completed.head?.resume(throwing: error)
            reader?.resume(throwing: error)
        } else {
            if let head = completed.head {
                if let http = task.response as? HTTPURLResponse {
                    head.resume(
                        returning: Received(
                            data: completed.body,
                            response: http,
                            responseStart: completed.responseStart,
                            responseEnd: end,
                            transaction: completed.metrics?.transactionMetrics.last
                        )
                    )
                } else {
                    head.resume(throwing: BrowserSessionError.nonHTTPResponse(task.response?.url))
                }
            }
            reader?.resume(returning: nil)
        }
    }
}
