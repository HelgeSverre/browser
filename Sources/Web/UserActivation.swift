import Synchronization

/// HTML §6.4. A Window retains sticky activation after its most recent
/// transient activation has expired or been consumed.
final class WindowActivation: Sendable {
    private struct State {
        var hasBeenActive: Bool
        var timestamp: ContinuousClock.Instant?
        var observers: [@Sendable () -> Void] = []
    }

    private let state: Mutex<State>
    // The top window serializes notifications and consumption across frames.
    fileprivate let tree = Mutex<Void>(())

    init(hasBeenActive: Bool = false) {
        state = Mutex(State(hasBeenActive: hasBeenActive))
    }

    var hasBeenActive: Bool { state.withLock { $0.hasBeenActive } }

    func isActive(at time: ContinuousClock.Instant) -> Bool {
        guard let timestamp = state.withLock({ $0.timestamp }) else { return false }
        // HTML leaves the duration to the user agent.
        return timestamp <= time && time < timestamp + .seconds(5)
    }

    /// Calls the observer once the window has been active, on whichever thread
    /// reports the activation.
    func observeFirst(_ observer: @escaping @Sendable () -> Void) {
        let hasBeenActive = state.withLock { state in
            if !state.hasBeenActive { state.observers.append(observer) }
            return state.hasBeenActive
        }
        if hasBeenActive { observer() }
    }

    fileprivate func notify(at time: ContinuousClock.Instant) {
        let observers = state.withLock { state in
            defer { state = State(hasBeenActive: true, timestamp: time) }
            return state.observers
        }
        for observer in observers { observer() }
    }

    fileprivate func consume() {
        state.withLock { $0.timestamp = nil }
    }
}

extension WindowDocument {
    func notifyActivation(_ input: DocumentInput.Action, at time: ContinuousClock.Instant) {
        guard input.triggersActivation, let top = window.top.active else { return }
        top.activation.tree.withLock { _ in
            guard let ancestors = activeAncestors(upTo: top) else { return }
            for ancestor in ancestors { ancestor.activation.notify(at: time) }
            forEachWindow { document in
                if document.origin == origin { document.activation.notify(at: time) }
            }
        }
    }

    /// An accepted request consumes activation throughout the entire page,
    /// including siblings and cross-origin frames that missed the notification.
    func consumeActivation(at time: ContinuousClock.Instant) -> Bool {
        guard let top = window.top.active else { return false }
        return top.activation.tree.withLock { _ in
            guard activation.isActive(at: time), activeAncestors(upTo: top) != nil else { return false }
            top.forEachWindow { $0.activation.consume() }
            return true
        }
    }

    // A frame can still be active in its own browsing context after an
    // enclosing navigation has replaced the document containing it.
    private func activeAncestors(upTo top: WindowDocument) -> [WindowDocument]? {
        var ancestors = [WindowDocument]()
        var current = self
        while current.window.active === current {
            if current === top { return ancestors }
            guard let parent = current.window.embedder else { break }
            ancestors.append(parent)
            current = parent
        }
        return nil
    }

    private func forEachWindow(_ visit: (WindowDocument) -> Void) {
        var pending = [self]
        while let document = pending.popLast() {
            visit(document)
            pending.append(contentsOf: document.frames.compactMap(\.active))
        }
    }
}
