import Foundation
import Networking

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
