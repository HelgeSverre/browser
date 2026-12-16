import Foundation
import Networking

/// One request of a tab as the shell shows it. Its shape follows the engine's `NetworkLog.Record`
/// field for field, so the adapter only copies.
///
/// Everything that comes from the network or the page is untrusted display text, already bounded
/// by the engine. The shell draws it as plain text and never reads it as markup, a link or
/// formatting, never logs it and never stores it.
struct NetworkRequest: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case document, styleSheet, script, image, font, fetch, other
    }

    enum State: Equatable, Sendable {
        case pending, finished
        /// Why the request failed. A reply with an error status is a failure that has a status.
        case failed(String)
        /// Which rule refused the request before it was sent.
        case blocked(String)
    }

    /// How long each part of the request took. A part that was not measured is nil.
    struct Timing: Equatable, Sendable {
        var queued, nameLookup, connect, secureHandshake, requestSent, waiting, download: Duration?
        /// Whether the request went over a connection that was already open.
        var reusedConnection: Bool?
    }

    /// What came back for a request, as far as it was kept.
    struct Body: Equatable, Sendable {
        var data: Data
        var mediaType: String?
        /// Whether `data` is only the start of what came back.
        var truncated = false
        var charset: String?
    }

    /// When the newest document reached each point, since it began to load.
    struct Milestones: Equatable, Sendable {
        var domContentLoaded, load: Duration?
    }

    let id: UInt64
    /// Counts the documents the tab has loaded. Times are measured from the start of this one.
    var navigationID: UInt64 = 0
    var address: String
    var method = "GET"
    /// The address of what asked for the request, or a few words when the user did.
    var initiator = ""
    var line: Int?
    var kind = Kind.other
    var state = State.pending
    var status: Int?
    var statusText, serverAddress, mediaType: String?
    var transferredSize = 0
    var decodedSize = 0
    var fromCache = false
    var requestHeaders: [String: [String]] = [:]
    var responseHeaders: [String: [String]] = [:]
    var start = Duration.zero
    var duration: Duration?
    var timing = Timing()
}

/// The requests of one tab, as the shell reads them. A tab keeps one feed for all its documents.
struct NetworkFeed: Sendable {
    /// A switch of the feed that is read and set.
    struct Option: Sendable {
        var get: @Sendable () -> Bool
        var set: @Sendable (Bool) -> Void
    }

    /// Tells two feeds apart. Following the feed already followed changes nothing.
    var identity: ObjectIdentifier
    /// The requests kept, oldest first.
    var snapshot: @Sendable () -> [NetworkRequest]
    var milestones: @Sendable () -> NetworkRequest.Milestones
    /// Signals at once and then after each change. A reader takes `snapshot` on each signal.
    var updates: @Sendable () -> AsyncStream<Void>
    var clear: @Sendable () -> Void
    /// What came back for a request, or nil when nothing was kept.
    var body: @Sendable (UInt64) -> NetworkRequest.Body?
    /// Whether requests are kept at all. It is off until the Network tool is shown for the tab.
    var recording: Option
    /// Whether the requests of earlier documents stay when the tab loads another.
    var preserveLog: Option
    /// Whether requests go past the cache while they are recorded.
    var disableCache: Option
}

// MARK: Adapter

/// The one place the shell reads the engine's network log. `BrowserTab` builds its feed here from
/// the `NetworkLog` its viewport hands to `Page.load(_:networkLog:)`.
extension NetworkFeed {
    init(_ log: NetworkLog) {
        self.init(
            identity: ObjectIdentifier(log),
            snapshot: { log.snapshot.map(NetworkRequest.init) },
            milestones: {
                let milestones = log.milestones
                return NetworkRequest.Milestones(
                    domContentLoaded: milestones.domContentLoaded,
                    load: milestones.load
                )
            },
            updates: { log.updates() },
            clear: { log.clear() },
            body: { id in
                log.body(for: id).map {
                    NetworkRequest.Body(
                        data: $0.data,
                        mediaType: $0.mediaType,
                        truncated: $0.truncated,
                        charset: $0.charset
                    )
                }
            },
            recording: Option(get: { log.isRecording }, set: { log.isRecording = $0 }),
            preserveLog: Option(get: { log.preserveLog }, set: { log.preserveLog = $0 }),
            disableCache: Option(get: { log.disableCache }, set: { log.disableCache = $0 })
        )
    }
}

extension NetworkRequest {
    init(_ record: NetworkLog.Record) {
        let kind: Kind =
            switch record.kind {
            case .document: .document
            case .styleSheet: .styleSheet
            case .script: .script
            case .image: .image
            case .font: .font
            case .fetch: .fetch
            case .other: .other
            }
        let state: State =
            switch record.state {
            case .pending: .pending
            case .finished: .finished
            case .failed(let reason): .failed(reason)
            case .blocked(let reason): .blocked(reason)
            }
        self.init(
            id: record.id,
            navigationID: record.navigationID,
            address: record.address,
            method: record.method,
            initiator: record.initiator,
            line: record.line,
            kind: kind,
            state: state,
            status: record.status,
            statusText: record.statusText,
            serverAddress: record.serverAddress,
            mediaType: record.mediaType,
            transferredSize: record.transferredSize,
            decodedSize: record.decodedSize,
            fromCache: record.fromCache,
            requestHeaders: record.requestHeaders,
            responseHeaders: record.responseHeaders,
            start: record.start,
            duration: record.duration,
            timing: Timing(
                queued: record.timing.queued,
                nameLookup: record.timing.nameLookup,
                connect: record.timing.connect,
                secureHandshake: record.timing.secureHandshake,
                requestSent: record.timing.requestSent,
                waiting: record.timing.waiting,
                download: record.timing.download,
                reusedConnection: record.timing.reusedConnection
            )
        )
    }
}

// MARK: Model

/// The requests of the tab in front. It follows one feed at a time and stops listening to it when
/// another replaces it.
@MainActor
final class NetworkModel {
    private(set) var feed: NetworkFeed?
    /// Every request kept, oldest first.
    private(set) var requests: [NetworkRequest] = []
    private(set) var milestones = NetworkRequest.Milestones()
    /// The task that listens to the feed. It ends when the feed is replaced.
    private(set) var subscription: Task<Void, Never>?
    /// Called after the requests or a switch changed.
    var onChange: (() -> Void)?

    /// What was asked of the feed for each finished request, so that each is asked for once.
    private var bodies: [UInt64: NetworkRequest.Body?] = [:]
    /// Counts the feeds followed, so that a signal of an earlier one is dropped.
    private var generation = 0

    /// Follow another feed, or none. The feed already followed is kept as it is.
    func attach(_ feed: NetworkFeed?) {
        guard feed?.identity != self.feed?.identity else { return }
        generation += 1
        subscription?.cancel()
        subscription = nil
        requests = []
        milestones = NetworkRequest.Milestones()
        bodies = [:]
        self.feed = feed
        guard let feed else {
            onChange?()
            return
        }
        // The requests are right before the first signal comes, so a tab switch shows them at once.
        reload()
        let generation = generation
        // The feed is listened to from here on, not from whenever the task first runs.
        let updates = feed.updates()
        subscription = Task { [weak self] in
            for await _ in updates {
                guard let self, !Task.isCancelled, self.generation == generation else { return }
                self.reload()
            }
        }
    }

    private func reload() {
        guard let feed else { return }
        requests = feed.snapshot()
        milestones = feed.milestones()
        if !bodies.isEmpty {
            let kept = Set(requests.map(\.id))
            bodies = bodies.filter { kept.contains($0.key) }
        }
        onChange?()
    }

    /// Forget the requests kept so far.
    func clear() {
        guard let feed else { return }
        feed.clear()
        reload()
    }

    /// What came back for a request. The feed is asked once the request is over, and once only.
    func body(for request: NetworkRequest) -> NetworkRequest.Body? {
        if let known = bodies[request.id] { return known }
        guard let feed, request.state != .pending else { return nil }
        let body = feed.body(request.id)
        bodies[request.id] = .some(body)
        return body
    }

    var isRecording: Bool {
        get { feed?.recording.get() ?? false }
        set { feed?.recording.set(newValue) }
    }

    var preserveLog: Bool {
        get { feed?.preserveLog.get() ?? false }
        set {
            feed?.preserveLog.set(newValue)
            onChange?()
        }
    }

    var disableCache: Bool {
        get { feed?.disableCache.get() ?? false }
        set {
            feed?.disableCache.set(newValue)
            onChange?()
        }
    }
}
