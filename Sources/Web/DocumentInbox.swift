import Synchronization

/// A producer can wake the document executor, but only the executor delivers
/// a message to the script realm, in deadline order with its other tasks.
final class DocumentInbox<Message: Sendable>: Sendable {
    typealias Entry = (message: Message, ready: ContinuousClock.Instant)

    private struct State {
        var replies: [Entry] = []
        var wake: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    var nextDeadline: ContinuousClock.Instant? {
        state.withLock { $0.replies.first?.ready }
    }

    var first: Entry? {
        state.withLock { $0.replies.first }
    }

    func observe(_ wake: (@Sendable () -> Void)?) {
        state.withLock { $0.wake = wake }
    }

    func post(_ message: Message, at time: ContinuousClock.Instant) {
        let wake = state.withLock { state -> (@Sendable () -> Void)? in
            guard !Task.isCancelled else { return nil }
            state.replies.append((message, time))
            return state.wake
        }
        wake?()
    }

    func take(before deadline: ContinuousClock.Instant?) -> Entry? {
        state.withLock { state in
            guard let first = state.replies.first else { return nil }
            if let deadline, deadline < first.ready { return nil }
            return state.replies.removeFirst()
        }
    }

    func removeAll(where matches: (Message) -> Bool) {
        state.withLock { $0.replies.removeAll { matches($0.message) } }
    }
}
