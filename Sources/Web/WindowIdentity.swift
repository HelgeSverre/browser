import Foundation
import JavaScript
import Networking
import Synchronization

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
        weak var context: AuxiliaryContext?
        weak var opener: WindowIdentity?
        weak var creator: WindowDocument?
        weak var firstNavigation: WindowDocument?
        var name: String
        var retired = false
        var disowned = false
        var auxiliaries: Set<ObjectIdentifier> = []
    }

    private let state: Mutex<State>

    init(embedder: WindowDocument? = nil, name: String = "") {
        parent = embedder?.window
        state = Mutex(State(embedder: embedder, name: name))
    }

    init(context: AuxiliaryContext, creator: WindowDocument? = nil, name: String = "") {
        parent = nil
        state = Mutex(State(context: context, opener: creator?.window, creator: creator, name: name))
    }

    /// HTML §7.3.1. The target name survives navigation, and scripts can change it.
    var name: String {
        get { state.withLock { $0.name } }
        set { state.withLock { $0.name = newValue } }
    }

    var context: AuxiliaryContext? { state.withLock { $0.context } }
    var opener: WindowIdentity? { state.withLock { $0.disowned ? nil : $0.opener } }
    var isClosed: Bool { state.withLock { $0.retired } }
    var isInitial: Bool { active?.initialHref != nil }
    var hasPeers: Bool { state.withLock { $0.opener != nil || !$0.auxiliaries.isEmpty } }

    func wasOpened(by source: WindowIdentity) -> Bool {
        state.withLock { $0.opener === source }
    }

    func connect() {
        let source = state.withLock { $0.opener }
        _ = source?.state.withLock { $0.auxiliaries.insert(ObjectIdentifier(self)) }
    }

    func disownOpener() {
        // Clearing window.opener leaves the creator's own reference and
        // listeners intact until the browsing context is actually retired.
        state.withLock { $0.disowned = true }
    }

    func retire() {
        let (old, opener, creator) = state.withLock {
            let links = ($0.document, $0.opener, $0.creator)
            $0.retired = true
            $0.document = nil
            $0.context = nil
            $0.opener = nil
            $0.creator = nil
            return links
        }
        old?.fetchClient.close()
        guard let opener else { return }
        _ = opener.state.withLock { $0.auxiliaries.remove(ObjectIdentifier(self)) }
        (creator ?? opener.active)?.inbox.post(.discard(self), at: .now)
    }

    /// Only the first navigation can reuse the initial blank Window's listeners.
    func didLoad(_ document: WindowDocument, at time: ContinuousClock.Instant) {
        let creator = state.withLock { state -> WindowDocument? in
            guard document === state.document, document === state.firstNavigation else { return nil }
            defer { state.creator = nil }
            return state.creator
        }
        guard let creator, creator.origin == document.origin, creator.window.active === creator else {
            return
        }
        creator.inbox.post(.load(self, document.id), at: time)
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
        let discard = state.withLock { state -> WindowDocument? in
            defer { state.document = document }
            if state.document?.initialHref != nil {
                state.firstNavigation = document
            } else if let first = state.firstNavigation, first === state.document, first !== document {
                // A replacement can commit while resources still delay the initial load.
                state.firstNavigation = nil
                defer { state.creator = nil }
                return state.creator
            }
            return nil
        }
        discard?.inbox.post(.discard(self), at: .now)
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
    enum Delivery: Sendable {
        case message(WindowMessage)
        case load(WindowIdentity, UUID)
        case discard(WindowIdentity)
    }

    var isClosed: Bool { hasRequestedClose(of: window) || window.isClosed }

    // Scripts run during preparation. Only the committed document can
    // relinquish its browsing context's relationship to the opener.
    private let disowned = Atomic(false)
    var opener: WindowIdentity? { disowned.load(ordering: .acquiring) ? nil : window.opener }

    func disownOpener() {
        disowned.store(true, ordering: .releasing)
        if window.active === self { window.disownOpener() }
    }

    let activation: WindowActivation
    let id = UUID()
    let initialHref: String?
    private let address = Mutex<URL?>(nil)
    var currentURL: URL? {
        get { address.withLock { $0 } }
        set { address.withLock { $0 = newValue } }
    }
    let commands = Mutex<[AuxiliaryCommand]>([])
    private let loaded = Atomic(false)
    let window: WindowIdentity
    let origin: WindowOrigin
    let fetchClient = WindowFetchClient()
    let inbox = DocumentInbox<Delivery>()
    let listening = Atomic(false)
    private let children = Mutex<[WindowIdentity]>([])
    private struct Outbox {
        var messages: [(WindowDocument, WindowMessage)] = []
        var disowned: [UUID: WindowDocument] = [:]
    }
    private let outbox = Mutex(Outbox())

    var frames: [WindowIdentity] {
        get { children.withLock { $0 }.filter { $0.active != nil } }
        set { children.withLock { $0 = newValue } }
    }

    init(window: WindowIdentity, origin: WindowOrigin, initialHref: String? = nil) {
        self.initialHref = initialHref
        activation = WindowActivation(
            hasBeenActive: window.active.map {
                $0.origin == origin && $0.activation.hasBeenActive
            } ?? false
        )
        self.window = window
        self.origin = origin
    }

    /// Serialized origin of the top-level document, which is the site the user sees. A frame can run
    /// before its page commits, so this follows the embedding documents and not what each window shows.
    var site: String {
        var document = self
        while document.window.parent != nil {
            guard let embedder = document.window.embedder else { return "null" }
            document = embedder
        }
        return document.origin.serialized
    }

    /// HTML §7.2.4. The serialized origins of the embedding documents, from the parent outwards.
    var ancestorOrigins: [String] {
        var origins: [String] = []
        var document = self
        while let embedder = document.window.embedder {
            origins.append(embedder.origin.serialized)
            document = embedder
        }
        return origins
    }

    // Parser scripts may run on a separate task. Stage outbound effects until
    // each enclosing navigation commits, including scriptless intermediates.
    private func pendingSource(to target: WindowDocument) -> WindowDocument? {
        var source = self
        while source !== target {
            if source.window.active !== source { return source }
            guard let embedder = source.window.embedder else { break }
            source = embedder
        }
        return nil
    }

    func opener(of target: WindowDocument) -> WindowIdentity? {
        // Pending writes are visible in the preparing document and its frames.
        var source = self
        while source !== target {
            if source.outbox.withLock({ $0.disowned[target.id] != nil }) { return nil }
            guard let embedder = source.window.embedder else { break }
            source = embedder
        }
        return target.opener
    }

    func disownOpener(of target: WindowDocument) {
        guard target.origin == origin else { return }
        if let pending = pendingSource(to: target) {
            pending.outbox.withLock { $0.disowned[target.id] = target }
        } else {
            target.disownOpener()
        }
    }

    func send(_ message: WindowMessage, to target: WindowDocument, at time: ContinuousClock.Instant) {
        guard target.listening.load(ordering: .acquiring) else { return }
        // A child belongs to this particular document, even before the
        // embedder commits. Only posts leaving that subtree need staging.
        if target.window.embedder !== self, let pending = pendingSource(to: target) {
            pending.outbox.withLock { $0.messages.append((target, message)) }
        } else {
            target.inbox.post(.message(message), at: time)
        }
    }

    func activate(at time: ContinuousClock.Instant) {
        window.activate(self)
        didActivate(at: time)
    }

    func didActivate(at time: ContinuousClock.Instant) {
        if disowned.load(ordering: .acquiring) { window.disownOpener() }
        let pending = outbox.withLock {
            let batch = $0
            $0 = Outbox()
            return batch
        }
        for target in pending.disowned.values { disownOpener(of: target) }
        for (target, message) in pending.messages { send(message, to: target, at: time) }
        flushCommands()
        if loaded.load(ordering: .acquiring) { window.didLoad(self, at: time) }
    }

    func didLoad(at time: ContinuousClock.Instant) {
        loaded.store(true, ordering: .releasing)
        window.didLoad(self, at: time)
    }

    func takeMessage(in bridge: ScriptBridge) throws -> WindowMessage? {
        switch inbox.take(before: nil)?.message {
        case .message(let message): return message
        case .load(let identity, let id) where identity.active?.id == id:
            try bridge.deliverAuxiliaryLoad(identity)
        case .load(let identity, _), .discard(let identity):
            bridge.discardAuxiliaryListeners(identity)
        case nil: break
        }
        return nil
    }

}
