import Foundation
import JavaScript
import Networking
import Synchronization

enum WindowOrigin: Equatable, Sendable {
    case tuple(HTTPOrigin)
    case opaque(UUID)

    init(_ url: URL, sandboxed: Bool) {
        if !sandboxed, let origin = HTTPOrigin(url) {
            self = .tuple(origin)
        } else {
            self = .opaque(UUID())
        }
    }

    var httpOrigin: HTTPOrigin? {
        if case .tuple(let origin) = self { return origin }
        return nil
    }

    var serialized: String { httpOrigin?.serialized ?? "null" }
}

/// Browsing context identity survives document replacement. The only shared
/// reference into a document is a weak link to its message destination.
final class WindowIdentity: Sendable {
    let parent: WindowIdentity?
    var top: WindowIdentity {
        var current = self
        while let parent = current.parent { current = parent }
        return current
    }

    private struct State {
        weak var document: WindowDocument?
        weak var embedder: WindowDocument?
    }

    private let state: Mutex<State>

    init(embedder: WindowDocument? = nil) {
        parent = embedder?.window
        state = Mutex(State(embedder: embedder))
    }

    /// A nested navigation can prepare before its embedding document is
    /// committed. Its parent is the document that created this frame, even
    /// while the outer browsing context still displays an older page.
    func resolve(_ target: WindowIdentity) -> WindowDocument? {
        var context = self
        while let embedder = context.embedder {
            if embedder.window === target { return embedder }
            context = embedder.window
        }
        return target.active
    }

    var embedder: WindowDocument? { state.withLock { $0.embedder } }
    var active: WindowDocument? { state.withLock { $0.document } }

    func activate(_ document: WindowDocument) {
        state.withLock { $0.document = document }
    }

    func detach(_ document: WindowDocument) {
        state.withLock { if $0.document === document { $0.document = nil } }
        document.fetchClient.close()
    }
}

/// A proxy borrows request settings, never the target's JSContext. The
/// target document can cancel its transfers even on a different executor.
final class WindowFetchClient: Sendable {
    private struct State {
        var settings: (url: URL, base: URL, policy: ScriptPolicy)?
        var cancellations: [UUID: @Sendable () -> Void] = [:]
    }

    private let state = Mutex(State())

    var isActive: Bool { state.withLock { $0.settings != nil } }

    func update(url: URL, base: URL, policy: ScriptPolicy) {
        state.withLock { $0.settings = (url, base, policy) }
    }

    func settings() throws -> ScriptRequest.Settings {
        guard let snapshot = state.withLock({ $0.settings }) else {
            throw JSError.type("The document is no longer active")
        }
        return (snapshot.url, { URLRecord.parse(snapshot.base.absoluteString) }, snapshot.policy)
    }

    func start(
        _ operation: @escaping @Sendable () async -> Void,
        onClose: @escaping @Sendable () -> Void
    ) -> Task<Void, Never>? {
        let id = UUID()
        return state.withLock { value in
            guard value.settings != nil else { return nil }
            let task = Task {
                await operation()
                self.state.withLock { $0.cancellations[id] = nil }
            }
            value.cancellations[id] = {
                task.cancel()
                onClose()
            }
            return task
        }
    }

    func close() {
        let cancellations = state.withLock {
            let cancellations = $0.cancellations
            $0 = State()
            return cancellations
        }
        for cancel in cancellations.values { cancel() }
    }
}

final class WindowDocument: Sendable {
    let window: WindowIdentity
    let origin: WindowOrigin
    let fetchClient = WindowFetchClient()
    let inbox = DocumentInbox<WindowMessage>()
    let listening = Atomic(false)
    private let children = Mutex<[WindowIdentity]>([])
    private let outbox = Mutex<[(WindowDocument, WindowMessage)]>([])

    var frames: [WindowIdentity] {
        get { children.withLock { $0 }.filter { $0.active != nil } }
        set { children.withLock { $0 = newValue } }
    }

    init(window: WindowIdentity, origin: WindowOrigin) {
        self.window = window
        self.origin = origin
    }

    // Parser scripts may run on a separate task. Stage outbound messages until
    // each enclosing navigation commits, including scriptless intermediates.
    func send(_ message: WindowMessage, to target: WindowDocument, at time: ContinuousClock.Instant) {
        guard target.listening.load(ordering: .acquiring) else { return }
        var source = self
        while source !== target {
            if source.window.active !== source {
                source.outbox.withLock { $0.append((target, message)) }
                return
            }
            guard let embedder = source.window.embedder else { break }
            source = embedder
        }
        target.inbox.post(message, at: time)
    }

    func activate(at time: ContinuousClock.Instant) {
        window.activate(self)
        let pending = outbox.withLock {
            let messages = $0
            $0.removeAll()
            return messages
        }
        for (target, message) in pending { send(message, to: target, at: time) }
    }

}
