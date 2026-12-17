/// The phase currently being dispatched for a DOM event.
public enum DOMEventPhase: Int, Sendable {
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

/// An opaque token that identifies a listener registered on one target.
public final class DOMEventListenerToken {
    fileprivate var removed = false
    fileprivate init() {}
}

private struct EventListener {
    let token = DOMEventListenerToken()
    let options: DOMEventListenerOptions
    let callback: (DOMEvent) -> Void
}

public enum DOMEventError: Error {
    case alreadyDispatching
}

package struct DOMEventModifiers: Sendable {
    package var metaKey = false
    package var shiftKey = false
    package var ctrlKey = false
    package var altKey = false
    package var additional: Set<String> = []

    package init() {}
}

/// Properties carried by mouse and keyboard-generated activation events.
package struct MouseEventDetails: Sendable {
    package var button = 0
    package var buttons = 0
    package var detail = 0
    package var clientX = 0.0
    package var clientY = 0.0
    package var modifiers = DOMEventModifiers()

    package init() {}
}

package struct KeyboardEventDetails: Sendable {
    package let key: String
    package let code: String
    package var location: UInt32 = 0
    package var charCode: UInt32 = 0
    package var keyCode: UInt32 = 0
    package var isRepeat = false
    package var isComposing = false
    package var modifiers = DOMEventModifiers()

    package init(key: String, code: String) {
        self.key = key
        self.code = code
    }
}

/// A mutable event object. It is deliberately independent of JavaScript and
/// rendering so host bindings can adapt it without retaining a script realm.
public final class DOMEvent {
    public private(set) var type: String
    public private(set) var bubbles: Bool
    public private(set) var cancelable: Bool
    package let created = ContinuousClock.now
    package var composed = false
    package var isTrusted = true
    package var initialized = true
    package fileprivate(set) var path: [DOMEventTarget] = []
    fileprivate var dispatchObjects: [AnyObject] = []
    package var mouse: MouseEventDetails?
    package var input: InputEventDetails?
    package var compositionData: String?
    package var clipboardData: DataTransfer?
    package var keyboard: KeyboardEventDetails?
    package var relatedTarget: DOMEventTarget?

    public fileprivate(set) var target: DOMEventTarget?
    public fileprivate(set) var currentTarget: DOMEventTarget?
    public fileprivate(set) var eventPhase: DOMEventPhase = .none
    public private(set) var defaultPrevented = false

    package fileprivate(set) var dispatching = false
    package fileprivate(set) var propagationStopped = false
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

    /// A wrapper created by one listener must survive until the last listener runs,
    /// even if no listener has saved a reference to it.
    package func retainDuringDispatch(_ object: AnyObject) {
        if dispatching { dispatchObjects.append(object) }
    }

    /// DOM's legacy event initialization keeps the original timestamp and composed flag.
    package func initialize(type: String, bubbles: Bool, cancelable: Bool) {
        guard !dispatching else { return }
        initialized = true
        isTrusted = false
        propagationStopped = false
        immediatePropagationStopped = false
        defaultPrevented = false
        target = nil
        self.type = type
        self.bubbles = bubbles
        self.cancelable = cancelable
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

/// Common event dispatch for tree nodes and the document's window.
public class DOMEventTarget {
    private var eventListeners: [String: [EventListener]] = [:]

    public init() {}

    func eventParent(for event: DOMEvent) -> DOMEventTarget? { nil }

    /// Registers a listener and returns a token for deterministic removal.
    @discardableResult
    public func addEventListener(
        _ type: String,
        options: DOMEventListenerOptions = .init(),
        _ listener: @escaping (DOMEvent) -> Void
    ) -> DOMEventListenerToken {
        let entry = EventListener(options: options, callback: listener)
        eventListeners[type, default: []].append(entry)
        return entry.token
    }

    public func removeEventListener(_ type: String, token: DOMEventListenerToken) {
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
    public func dispatchEvent(_ event: DOMEvent) throws(DOMEventError) -> Bool {
        try dispatchEvent(event, targetOverride: nil)
    }

    /// HTML's window load event exposes the document as its legacy target.
    @discardableResult
    package func dispatchEvent(_ event: DOMEvent, targetOverride: DOMEventTarget?) throws(DOMEventError)
        -> Bool
    {
        guard !event.dispatching else { throw .alreadyDispatching }
        // Listeners may change the tree during either traversal.
        var path: [DOMEventTarget] = [self]
        while let ancestor = path.last?.eventParent(for: event) { path.append(ancestor) }
        let control =
            event.type == "click" && event.mouse != nil
            ? Node.activationControl(on: path, bubbles: event.bubbles) : nil
        let activation = control.flatMap(Node.InputActivation.init)
        dispatchListeners(event, path: path, targetOverride: targetOverride)
        try activation?.finish(canceled: event.defaultPrevented)
        if !event.defaultPrevented, let control {
            if control.tag == "label" {
                if let associated = control.labeledControl, !path.contains(where: { $0 === associated }) {
                    try associated.click(forwardedFrom: event)
                }
            } else {
                try control.activateResetButton()
            }
        }
        return !event.defaultPrevented
    }

    private func dispatchListeners(_ event: DOMEvent, path: [DOMEventTarget], targetOverride: DOMEventTarget?)
    {
        event.dispatching = true
        event.target = targetOverride ?? self
        defer {
            event.path = []
            event.dispatchObjects = []
            event.currentTarget = nil
            event.eventPhase = .none
            event.propagationStopped = false
            event.immediatePropagationStopped = false
            event.dispatching = false
        }

        event.path = path

        for node in path.reversed() {
            if event.propagationStopped { break }
            node.invoke(event, phase: node === self ? .atTarget : .capturing, capture: true)
        }
        for node in path {
            if event.propagationStopped || (node !== self && !event.bubbles) { break }
            node.invoke(event, phase: node === self ? .atTarget : .bubbling, capture: false)
        }
    }

    private func invoke(_ event: DOMEvent, phase: DOMEventPhase, capture: Bool) {
        // Swift's array snapshot defers additions to the next invocation. Tokens
        // also mark removals in any active snapshot, including nested dispatch.
        guard let snapshot = eventListeners[event.type] else { return }
        event.currentTarget = self
        event.eventPhase = phase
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
