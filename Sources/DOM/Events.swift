/// The phase currently being dispatched for a DOM event.
public enum DOMEventPhase: Sendable {
    case none
    case capturing
    case atTarget
    case bubbling
}

/// Options controlling how an event listener participates in dispatch.
public struct DOMEventListenerOptions: Sendable {
    public var capture: Bool
    public var once: Bool
    public var passive: Bool

    public init(capture: Bool = false, once: Bool = false, passive: Bool = false) {
        self.capture = capture
        self.once = once
        self.passive = passive
    }
}

/// An opaque token that identifies a listener registered on one node.
public final class DOMEventListenerToken {
    fileprivate var removed = false
    fileprivate init() {}
}

struct EventListener {
    let token = DOMEventListenerToken()
    let options: DOMEventListenerOptions
    let callback: (DOMEvent) -> Void
}

public enum DOMEventError: Error {
    case alreadyDispatching
}

/// A mutable event object. It is deliberately independent of JavaScript and
/// rendering so host bindings can adapt it without retaining a script realm.
public final class DOMEvent {
    public let type: String
    public let bubbles: Bool
    public let cancelable: Bool

    public fileprivate(set) var target: Node?
    public fileprivate(set) var currentTarget: Node?
    public fileprivate(set) var eventPhase: DOMEventPhase = .none
    public private(set) var defaultPrevented = false

    fileprivate var dispatching = false
    fileprivate var propagationStopped = false
    fileprivate var immediatePropagationStopped = false
    fileprivate var passiveListener = false

    public init(type: String, bubbles: Bool = false, cancelable: Bool = false) {
        self.type = type
        self.bubbles = bubbles
        self.cancelable = cancelable
    }

    public func stopPropagation() {
        propagationStopped = true
    }

    public func stopImmediatePropagation() {
        propagationStopped = true
        immediatePropagationStopped = true
    }

    public func preventDefault() {
        guard cancelable, !passiveListener else { return }
        defaultPrevented = true
    }
}

public extension Node {
    /// Registers a listener and returns a token for deterministic removal.
    @discardableResult
    func addEventListener(
        _ type: String,
        options: DOMEventListenerOptions = .init(),
        _ listener: @escaping (DOMEvent) -> Void
    ) -> DOMEventListenerToken {
        let entry = EventListener(options: options, callback: listener)
        eventListeners[type, default: []].append(entry)
        return entry.token
    }

    func removeEventListener(_ type: String, token: DOMEventListenerToken) {
        guard eventListeners[type]?.contains(where: { $0.token === token }) == true else { return }
        token.removed = true
        discardRemovedListeners(for: type)
    }

    private func discardRemovedListeners(for type: String) {
        eventListeners[type]?.removeAll { $0.token.removed }
        if eventListeners[type]?.isEmpty == true { eventListeners[type] = nil }
    }

    /// Returns false on cancellation. Dispatching the same active event is an invalid state.
    @discardableResult
    func dispatchEvent(_ event: DOMEvent) throws(DOMEventError) -> Bool {
        guard !event.dispatching else { throw .alreadyDispatching }
        event.dispatching = true
        event.target = self
        defer {
            event.currentTarget = nil
            event.eventPhase = .none
            event.propagationStopped = false
            event.immediatePropagationStopped = false
            event.dispatching = false
        }

        // Listeners may change the tree during either traversal.
        var path = [self]
        while let ancestor = path.last?.parent { path.append(ancestor) }

        for node in path.reversed() {
            if event.propagationStopped { break }
            node.invoke(event, capture: true)
        }
        for node in path {
            if event.propagationStopped || (node !== self && !event.bubbles) { break }
            node.invoke(event, capture: false)
        }
        return !event.defaultPrevented
    }

    private func invoke(_ event: DOMEvent, capture: Bool) {
        // Swift's array snapshot defers additions to the next invocation. Tokens
        // also mark removals in any active snapshot, including nested dispatch.
        guard let snapshot = eventListeners[event.type] else { return }
        event.currentTarget = self
        event.eventPhase = self === event.target ? .atTarget : (capture ? .capturing : .bubbling)
        var removedOnce = false
        for listener in snapshot where listener.options.capture == capture && !listener.token.removed {
            if listener.options.once {
                listener.token.removed = true
                removedOnce = true
            }
            event.passiveListener = listener.options.passive
            listener.callback(event)
            event.passiveListener = false
            if event.immediatePropagationStopped { break }
        }
        if removedOnce { discardRemovedListeners(for: event.type) }
    }
}
