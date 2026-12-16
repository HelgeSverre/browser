import Synchronization

/// A producer can wake the document executor, but only the executor delivers
/// a message to the script realm, in deadline order with its other tasks.
final class DocumentInbox<Message: Sendable>: Sendable {
    private struct State {
        var replies: [(message: Message, ready: ContinuousClock.Instant)] = []
        var wake: AsyncStream<Void>.Continuation?
    }

    private let state = Mutex(State())

    var count: Int { state.withLock { $0.replies.count } }

    var nextDeadline: ContinuousClock.Instant? {
        state.withLock { $0.replies.first?.ready }
    }

    func observe(_ wake: AsyncStream<Void>.Continuation) {
        state.withLock { $0.wake = wake }
    }

    func post(_ message: Message, at time: ContinuousClock.Instant) {
        let wake = state.withLock {
            $0.replies.append((message, time))
            return $0.wake
        }
        wake?.yield()
    }

    func take(before deadline: ContinuousClock.Instant?) -> Message? {
        state.withLock { state in
            guard let first = state.replies.first else { return nil }
            if let deadline, deadline < first.ready { return nil }
            return state.replies.removeFirst().message
        }
    }

    func reset() {
        state.withLock { $0 = State() }
    }
}
