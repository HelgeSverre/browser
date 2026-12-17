import Foundation
import Networking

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
