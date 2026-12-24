import Foundation
import Synchronization

/// A tab owns this opt-in inspector. No session, request or response object is
/// retained here. A navigation token keeps late callbacks out of a new document.
public final class NetworkLog: Sendable {
    package enum Kind: String, CaseIterable, Sendable {
        case document, styleSheet, script, image, font, fetch, other
    }

    package enum State: Equatable, Sendable {
        case pending, finished
        case failed(String)
        case blocked(String)
    }

    package struct Timing: Equatable, Sendable {
        package var queued, nameLookup, connect, secureHandshake, requestSent, waiting, download: Duration?
        package var reusedConnection: Bool?
    }

    package struct Record: Identifiable, Equatable, Sendable {
        package let id, navigationID: UInt64
        package let address, method, initiator: String
        package let line: Int?
        package let kind: Kind
        package let start: Duration
        package fileprivate(set) var state: State = .pending
        package fileprivate(set) var status: Int?
        package fileprivate(set) var statusText, serverAddress, mediaType: String?
        package fileprivate(set) var transferredSize = 0
        package fileprivate(set) var decodedSize = 0
        package fileprivate(set) var fromCache = false
        package fileprivate(set) var requestHeaders: [String: [String]] = [:]
        /// Header capture occurs after every transport and policy field has
        /// been applied to the request. An empty dictionary is therefore
        /// distinguishable from a request that has not been prepared yet.
        package fileprivate(set) var requestPrepared = false
        package fileprivate(set) var responseHeaders: [String: [String]] = [:]
        package fileprivate(set) var duration: Duration?
        package fileprivate(set) var timing = Timing()

        /// Automation must not announce a request until transport preparation
        /// has captured all outgoing fields, unless it has already terminated.
        package var isReadyForRequestEvent: Bool { requestPrepared || state != .pending }
    }

    package struct Body: Sendable {
        package let data: Data
        package let mediaType: String?
        package let truncated: Bool
        package let charset: String?
    }

    package struct Milestones: Sendable {
        package fileprivate(set) var domContentLoaded, load: Duration?
    }

    private struct Storage {
        var recording = false
        var observed = false
        var keepsRequests: Bool { recording || observed }
        var preserve = false
        var bypass = false
        var nextNavigationID: UInt64 = 0
        var activeID: UInt64 = 0
        var pending: (id: UInt64, milestones: Milestones)?
        var nextID: UInt64 = 0
        var records: [Record] = []
        var bodies: [UInt64: Body] = [:]
        var milestones = Milestones()
        var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]

        mutating func clear() {
            records.removeAll()
            bodies.removeAll()
            milestones = Milestones()
            pending?.milestones = Milestones()
        }

        mutating func begin() -> UInt64 {
            nextNavigationID &+= 1
            if !preserve { clear() }
            return nextNavigationID
        }
    }

    private let storage = Mutex(Storage())

    package init() {}

    deinit {
        for listener in storage.withLock({ $0.listeners.values }) { listener.finish() }
    }

    package var isRecording: Bool {
        get { storage.withLock { $0.recording } }
        set { storage.withLock { $0.recording = newValue } }
    }

    /// Whether a remote control client reads the log. It is apart from `isRecording`, which the network
    /// tool of the user owns.
    package var isObserved: Bool {
        get { storage.withLock { $0.observed } }
        set { storage.withLock { $0.observed = newValue } }
    }

    package var preserveLog: Bool {
        get { storage.withLock { $0.preserve } }
        set { storage.withLock { $0.preserve = newValue } }
    }

    package var disableCache: Bool {
        get { storage.withLock { $0.bypass } }
        set { storage.withLock { $0.bypass = newValue } }
    }

    package var snapshot: [Record] { storage.withLock { $0.records } }
    package var milestones: Milestones { storage.withLock { $0.pending?.milestones ?? $0.milestones } }
    package func body(for id: UInt64) -> Body? { storage.withLock { $0.bodies[id] } }

    package func updates() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.storage.withLock { $0.listeners[id] = nil }
        }
        storage.withLock { $0.listeners[id] = continuation }
        continuation.yield()
        return stream
    }

    private func update<T>(_ change: (inout Storage) -> T) -> T {
        let (result, listeners) = storage.withLock { state in
            (change(&state), state.listeners.values)
        }
        for listener in listeners { listener.yield() }
        return result
    }

    package func clear() { update { $0.clear() } }

    package struct Navigation: Sendable {
        fileprivate let log: NetworkLog
        fileprivate let id: UInt64
        package let start: ContinuousClock.Instant

        package func markDOMContentLoaded() { mark(\.domContentLoaded) }
        package func markLoad() { mark(\.load) }

        private func mark(_ key: WritableKeyPath<Milestones, Duration?>) {
            log.update {
                guard $0.keepsRequests else { return }
                if $0.pending?.id == id {
                    $0.pending?.milestones[keyPath: key] = start.duration(to: .now)
                } else if $0.activeID == id {
                    $0.milestones[keyPath: key] = start.duration(to: .now)
                }
            }
        }

        package func commit() throws {
            try log.storage.withLock { storage in
                guard let pending = storage.pending, pending.id == id else { throw CancellationError() }
                storage.activeID = id
                storage.milestones = pending.milestones
                storage.pending = nil
            }
        }

        package func abort() {
            log.update {
                if $0.pending?.id == id { $0.pending = nil }
            }
        }
    }

    package func navigate() -> Navigation {
        update {
            $0.activeID = $0.begin()
            $0.pending = nil
            $0.milestones = Milestones()
            return Navigation(log: self, id: $0.activeID, start: .now)
        }
    }

    /// The current page remains a source until its replacement commits. A script
    /// redirect may continue only the pending load that requested it.
    package func beginNavigation(replacing previous: Navigation? = nil) throws -> Navigation {
        let attempt = update { storage -> Navigation? in
            if let previous, storage.pending?.id != previous.id { return nil }
            let id = storage.begin()
            storage.pending = (id, Milestones())
            return Navigation(log: self, id: id, start: .now)
        }
        guard let attempt else { throw CancellationError() }
        return attempt
    }

    /// Metadata common to every hop. A failure sink can supply the document
    /// console even when the inspector is absent.
    public struct Source: Sendable {
        private let navigation: Navigation?
        private let kind: Kind
        private let initiator: URL?
        private let line: Int?
        private let failure: (@Sendable (String, String, Int?) -> Void)?
        private let policy: String

        package init(
            _ navigation: Navigation?,
            kind: Kind,
            initiator: URL? = nil,
            line: Int? = nil,
            policy: String = "Resource policy",
            failure: (@Sendable (String, String, Int?) -> Void)? = nil
        ) {
            self.navigation = navigation
            self.kind = kind
            self.initiator = initiator
            self.line = line
            self.policy = policy
            self.failure = failure
        }

        package func begin(_ url: URL, method: String = "GET") -> Hop {
            let capture: Capture? = navigation.flatMap { navigation in
                guard navigation.log.storage.withLock({ $0.keepsRequests }) else { return nil }
                return navigation.log.update { storage -> Capture? in
                    guard storage.keepsRequests,
                        navigation.id == storage.activeID || navigation.id == storage.pending?.id
                    else { return nil }
                    let now = ContinuousClock.now
                    let id = storage.nextID
                    storage.nextID &+= 1
                    storage.records.append(
                        Record(
                            id: id,
                            navigationID: navigation.id,
                            address: address(url),
                            method: method,
                            initiator: initiator.map(address) ?? "Address field",
                            line: line,
                            kind: kind,
                            start: navigation.start.duration(to: now)
                        )
                    )
                    return Capture(log: navigation.log, id: id, start: now, bypass: storage.bypass)
                }
            }
            return Hop(url: url, method: method, capture: capture, failure: failure, policy: policy)
        }
    }

    fileprivate struct Capture: Sendable {
        let log: NetworkLog
        let id: UInt64
        let start: ContinuousClock.Instant
        let bypass: Bool

        func edit(_ change: (inout Record) -> Void) {
            log.update { storage in
                guard let index = storage.records.lastIndex(where: { $0.id == id }) else { return }
                change(&storage.records[index])
            }
        }
    }

    package struct Hop: Sendable {
        fileprivate let url: URL
        fileprivate let method: String
        fileprivate let capture: Capture?
        fileprivate let failure: (@Sendable (String, String, Int?) -> Void)?
        fileprivate let policy: String

        var isRecording: Bool { capture != nil }

        func prepare(_ request: inout URLRequest) {
            guard let capture else { return }
            if capture.bypass { request.cachePolicy = .reloadIgnoringLocalCacheData }
            capture.edit {
                $0.requestHeaders = headers(request.allHTTPHeaderFields?.mapValues { [$0] } ?? [:])
                $0.requestPrepared = true
            }
        }

        package func finish(_ response: Response, preview: Data? = nil, decodedSize: Int? = nil) {
            let failed = response.status >= 400
            if failed { failure?(method, address(url), response.status) }
            complete(
                failed ? .failed("HTTP error") : .finished,
                response: response,
                preview: preview ?? response.data,
                decodedSize: decodedSize
            )
        }

        package func fail(_ error: any Error, response: Response? = nil, decodedSize: Int? = nil) {
            let state: State =
                switch error {
                case BrowserSessionError.mixedContent: .blocked("Mixed content")
                case BrowserSessionError.corsRejected: .blocked("CORS")
                case BrowserSessionError.policyRejected where url.user != nil || url.password != nil:
                    .blocked("URL credentials")
                case BrowserSessionError.policyRejected: .blocked(policy)
                case let blocked as ContentBlocked:
                    .blocked("Content blocker: \(blocked.rule.text) (\(blocked.rule.list))")
                case BrowserSessionError.unsupportedScheme: .blocked("Unsupported scheme")
                case BrowserSessionError.tooManyRedirects: .failed("Too many redirects")
                case BrowserSessionError.responseTooLarge: .failed("Response too large")
                case is CancellationError, URLError.cancelled: .failed("Canceled")
                case URLError.noPermissionsToReadFile: .blocked("File access")
                case URLError.timedOut: .failed("Timeout")
                case URLError.dataLengthExceedsMaximum: .failed("Resource limit")
                default: .failed("Network error")
                }
            if state != .failed("Canceled") { failure?(method, address(url), response?.status) }
            complete(state, response: response, preview: nil, decodedSize: decodedSize)
        }

        private func complete(_ state: State, response: Response?, preview: Data?, decodedSize: Int?) {
            guard let capture else { return }
            capture.log.update { storage in
                guard let index = storage.records.lastIndex(where: { $0.id == capture.id }) else { return }
                var record = storage.records[index]
                defer { storage.records[index] = record }
                record.state = state
                record.duration = capture.start.duration(to: .now)
                guard let response else { return }
                record.status = response.status
                record.statusText =
                    response.status == 200
                    ? "OK" : HTTPURLResponse.localizedString(forStatusCode: response.status)
                record.responseHeaders = headers(response.headers)
                record.mediaType = response.mimeType
                record.decodedSize = decodedSize ?? response.data.count
                if !record.fromCache && record.transferredSize == 0 {
                    record.transferredSize = record.decodedSize
                }
                guard let preview else { return }
                storage.bodies[capture.id] = Body(
                    data: preview,
                    mediaType: record.mediaType,
                    truncated: preview.count < record.decodedSize,
                    charset: response.charset
                )
            }
        }

        func collect(_ metrics: URLSessionTaskMetrics) {
            guard let capture, let transaction = metrics.transactionMetrics.last else { return }
            capture.edit { record in
                record.serverAddress = transaction.remoteAddress
                record.fromCache = transaction.resourceFetchType == .localCache
                if !record.fromCache {
                    record.transferredSize = max(0, Int(transaction.countOfResponseBodyBytesReceived))
                }
                record.timing = Timing(transaction)
            }
        }
    }
}

extension NetworkLog.Timing {
    fileprivate init(_ metrics: URLSessionTaskTransactionMetrics) {
        self.init()
        func elapsed(_ start: Date?, _ end: Date?) -> Duration? {
            guard let start, let end, start <= end else { return nil }
            return .seconds(end.timeIntervalSince(start))
        }
        reusedConnection = metrics.isReusedConnection
        queued = elapsed(
            metrics.fetchStartDate,
            metrics.domainLookupStartDate ?? metrics.connectStartDate ?? metrics.requestStartDate
        )
        nameLookup = elapsed(metrics.domainLookupStartDate, metrics.domainLookupEndDate)
        connect = elapsed(
            metrics.connectStartDate,
            metrics.secureConnectionStartDate ?? metrics.connectEndDate
        )
        secureHandshake = elapsed(metrics.secureConnectionStartDate, metrics.secureConnectionEndDate)
        requestSent = elapsed(metrics.requestStartDate, metrics.requestEndDate)
        waiting = elapsed(metrics.requestEndDate, metrics.responseStartDate)
        download = elapsed(metrics.responseStartDate, metrics.responseEndDate)
    }
}

private func address(_ url: URL) -> String {
    if url.scheme?.lowercased() == "data" { return "data:…" }
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return "" }
    components.user = nil
    components.password = nil
    return components.string ?? ""
}

private func headers(_ fields: [String: [String]]) -> [String: [String]] {
    var result: [String: [String]] = [:]
    for (name, values) in fields {
        let key = name.lowercased()
        for value in values {
            let text: String
            switch key {
            case "cookie", "cookie2", "set-cookie", "set-cookie2", "authorization", "proxy-authorization",
                "x-api-key":
                text = "[redacted]"
            case "referer", "location", "content-location":
                text = URL(string: value).map(address) ?? "[redacted]"
            default:
                text = value
            }
            result[key, default: []].append(text)
        }
    }
    return result
}
