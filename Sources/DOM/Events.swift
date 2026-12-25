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
    weak var wheelDocument: Node?
}

public enum DOMEventError: Error {
    case alreadyDispatching
}

extension Node {
    /// DOM §4.8. Follow hosts only for trees that do not contain the
    /// observer. Assigned slots do not change a node's tree scope.
    package func retargeted(against observer: DOMEventTarget?) -> Node {
        var target = self
        while true {
            let root = target.root(composed: false)
            guard root.shadowOptions != nil, let host = root.documentFragmentHost else { return target }
            var current = observer as? Node
            while let node = current {
                if node === root { return target }
                current = node.parent ?? (node.shadowOptions == nil ? nil : node.documentFragmentHost)
            }
            target = host
        }
    }
}

/// Snapshot both tree boundaries and adjusted targets before any listener
/// can move a node, remove a slot or detach the host.
private struct EventPathItem {
    let current: DOMEventTarget
    let target: DOMEventTarget
    let related: DOMEventTarget?
    let atTarget: Bool
    let inShadowTree: Bool
    let closedRoot: Bool
    let closedSlot: Bool

    var clearsTargets: Bool {
        (target as? Node)?.root(composed: false).shadowOptions != nil
            || (related as? Node)?.root(composed: false).shadowOptions != nil
    }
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
    package var screenX = 0.0
    package var screenY = 0.0
    package var movementX = 0.0
    package var movementY = 0.0
    package var modifiers = DOMEventModifiers()
    /// When the input happened. Nil for an event that no native input caused.
    package var time: ContinuousClock.Instant?
    /// Earlier moves, oldest first, that this one replaced while they waited for the document.
    package var mergedMoves: [MouseEventDetails] = []

    package init() {}
}

/// UI Events §5.2. The fields a WheelEvent adds to its mouse details.
package struct WheelEventDetails: Sendable {
    package var deltaX = 0.0
    package var deltaY = 0.0
    package var deltaZ = 0.0
    package var deltaMode: UInt32 = 0

    package init(deltaX: Double = 0, deltaY: Double = 0, deltaZ: Double = 0, deltaMode: UInt32 = 0) {
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.deltaZ = deltaZ
        self.deltaMode = deltaMode
    }
}

/// Pointer Events §4.1. The fields a PointerEvent adds to its mouse details.
package struct PointerEventDetails: Sendable {
    package var pointerId = 0
    package var width = 1.0
    package var height = 1.0
    package var pressure = 0.0
    package var tangentialPressure = 0.0
    package var tiltX = 0
    package var tiltY = 0
    package var twist = 0
    package var altitudeAngle = Double.pi / 2
    package var azimuthAngle = 0.0
    package var pointerType = ""
    package var isPrimary = false

    package init() {}

    /// Pointer Events §4.2. A click from a keyboard or a script comes from no pointer.
    package static var withoutPointer: PointerEventDetails {
        var details = PointerEventDetails()
        details.pointerId = -1
        return details
    }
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
    /// When the key moved. Nil for a key that no native input caused.
    package var time: ContinuousClock.Instant?

    package init(key: String, code: String) {
        self.key = key
        self.code = code
        self.keyCode = Self.legacyKeyCode(key: key, code: code)
    }

    private static func legacyKeyCode(key: String, code: String) -> UInt32 {
        switch key {
        case "Backspace": return 8
        case "Tab": return 9
        case "Enter": return 13
        case "Shift": return 16
        case "Control": return 17
        case "Alt": return 18
        case "Escape": return 27
        case " ": return 32
        case "PageUp": return 33
        case "PageDown": return 34
        case "End": return 35
        case "Home": return 36
        case "ArrowLeft": return 37
        case "ArrowUp": return 38
        case "ArrowRight": return 39
        case "ArrowDown": return 40
        case "Delete": return 46
        default: break
        }
        if key.count == 1, let scalar = key.unicodeScalars.first {
            let value = scalar.value
            if (0x30...0x39).contains(value) { return value }
            if (0x41...0x5A).contains(value) { return value }
            if (0x61...0x7A).contains(value) { return value - 32 }
        }
        switch code {
        case "Enter", "NumpadEnter": return 13
        case "Space": return 32
        default: return 0
        }
    }
}

/// CSS Animations 1 §4.2 fields carried by AnimationEvent.
package struct AnimationEventDetails: Sendable {
    package var animationName: String
    package var elapsedTime: Double
    package var pseudoElement: String

    package init(animationName: String = "", elapsedTime: Double = 0.0, pseudoElement: String = "") {
        self.animationName = animationName
        self.elapsedTime = elapsedTime
        self.pseudoElement = pseudoElement
    }
}

/// CSS Transitions 1 §5 fields carried by TransitionEvent.
package struct TransitionEventDetails: Sendable {
    package var propertyName: String
    package var elapsedTime: Double
    package var pseudoElement: String

    package init(propertyName: String = "", elapsedTime: Double = 0.0, pseudoElement: String = "") {
        self.propertyName = propertyName
        self.elapsedTime = elapsedTime
        self.pseudoElement = pseudoElement
    }
}

/// Web Animations 1 §6.12 fields carried by AnimationPlaybackEvent.
package struct AnimationPlaybackEventDetails: Sendable {
    package var currentTime: Double?
    package var timelineTime: Double?

    package init(currentTime: Double? = nil, timelineTime: Double? = nil) {
        self.currentTime = currentTime
        self.timelineTime = timelineTime
    }
}

/// CSSOM View §4.2 fields carried by MediaQueryListEvent.
package struct MediaQueryListEventDetails: Sendable {
    package var media: String
    package var matches: Bool

    package init(media: String = "", matches: Bool = false) {
        self.media = media
        self.matches = matches
    }
}

/// The separate toggle state machines an element can take part in.
package enum ToggleKind { case details, dialog, popover }

/// HTML §6.12.1. The change a ToggleEvent reports and the element that caused it.
package struct ToggleEventDetails {
    package var oldState: String
    package var newState: String
    package var source: Node?

    package init(oldState: String = "", newState: String = "", source: Node? = nil) {
        self.oldState = oldState
        self.newState = newState
        self.source = source
    }
}

/// HTML §4.10.6. The request that a button sends to its command target.
package struct CommandEventDetails {
    package var command: DOMString
    package var source: Node?

    package init(command: DOMString = "", source: Node? = nil) {
        self.command = command
        self.source = source
    }
}

/// A mutable event object. It is deliberately independent of JavaScript and
/// rendering so host bindings can adapt it without retaining a script realm.
public final class DOMEvent {
    public private(set) var type: String
    public private(set) var bubbles: Bool
    public private(set) var cancelable: Bool
    /// DOM §2.5. The time of the input that caused the event, or else of its creation.
    package var created = ContinuousClock.now
    package var composed = false
    package var isTrusted = true
    package var initialized = true
    fileprivate var path: [EventPathItem] = []
    fileprivate var dispatchObjects: [AnyObject] = []
    private var samples: [DOMEvent]?
    package var mouse: MouseEventDetails?
    package var wheel: WheelEventDetails?
    package var pointer: PointerEventDetails?
    package var input: InputEventDetails?
    package var compositionData: String?
    package var clipboardData: DataTransfer?
    package var dragData: DataTransfer?
    package var keyboard: KeyboardEventDetails?
    package var animation: AnimationEventDetails?
    package var transition: TransitionEventDetails?
    package var animationPlayback: AnimationPlaybackEventDetails?
    package var mediaQueryList: MediaQueryListEventDetails?
    package var toggle: ToggleEventDetails?
    package var command: CommandEventDetails?
    package var isFocusEvent = false
    package var relatedTarget: DOMEventTarget?
    package weak var submitter: Node?

    public fileprivate(set) var target: DOMEventTarget?
    public fileprivate(set) var currentTarget: DOMEventTarget?
    package fileprivate(set) var currentTargetInShadowTree = false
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

    /// DOM §2.2. Count closed-tree transitions relative to the current
    /// invocation. Crossing back out through a slot reveals light children.
    package func composedPath() -> [DOMEventTarget] {
        guard let index = path.firstIndex(where: { $0.current === currentTarget }) else { return [] }
        var result: [DOMEventTarget] = []
        var level = 0
        var visible = 0
        for item in path[..<index].reversed() {
            if item.closedRoot { level += 1 }
            if level <= visible { result.append(item.current) }
            if item.closedSlot {
                level -= 1
                visible = min(level, visible)
            }
        }
        result.reverse()
        result.append(path[index].current)
        level = 0
        visible = 0
        for item in path[(index + 1)...] {
            if item.closedSlot { level += 1 }
            if level <= visible { result.append(item.current) }
            if item.closedRoot {
                level -= 1
                visible = min(level, visible)
            }
        }
        return result
    }

    /// A wrapper created by one listener must survive until the last listener runs,
    /// even if no listener has saved a reference to it.
    package func retainDuringDispatch(_ object: AnyObject) {
        if dispatching { dispatchObjects.append(object) }
    }

    /// Pointer Events §4.3. The samples that a trusted pointermove stands for, ending with its own.
    package func coalescedEvents() -> [DOMEvent] {
        guard isTrusted, type == "pointermove", let mouse else { return [] }
        let events = samples ?? Self.samples(of: mouse).map(sample)
        samples = events
        for event in events { event.target = target }
        return events
    }

    private static func samples(of mouse: MouseEventDetails) -> [MouseEventDetails] {
        var last = mouse
        last.mergedMoves = []
        if let previous = mouse.mergedMoves.last {
            last.movementX = mouse.clientX - previous.clientX
            last.movementY = mouse.clientY - previous.clientY
        }
        return mouse.mergedMoves + [last]
    }

    private func sample(_ mouse: MouseEventDetails) -> DOMEvent {
        let event = DOMEvent(type: type)
        event.created = mouse.time ?? created
        event.composed = composed
        event.mouse = mouse
        event.mouse?.button = -1
        event.mouse?.detail = 0
        event.pointer = pointer
        return event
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
    private var wheelListenerCount = 0
    private var nonPassiveWheelListenerCount = 0
    private var documentWheelListenerCount = 0
    private var documentNonPassiveWheelListenerCount = 0

    package var hasWheelListeners: Bool { wheelListenerCount > 0 }
    package var hasNonPassiveWheelListeners: Bool { nonPassiveWheelListenerCount > 0 }
    package var hasDocumentWheelListeners: Bool { documentWheelListenerCount > 0 }
    package var hasDocumentNonPassiveWheelListeners: Bool { documentNonPassiveWheelListenerCount > 0 }

    public init() {}

    deinit {
        guard wheelListenerCount > 0 else { return }
        for type in ["wheel", "mousewheel"] {
            guard let listeners = eventListeners[type] else { continue }
            for listener in listeners where !listener.token.removed {
                if let document = listener.wheelDocument {
                    document.documentWheelListenerCount -= 1
                    if !listener.options.passive { document.documentNonPassiveWheelListenerCount -= 1 }
                }
            }
        }
    }

    private static func isWheelEventType(_ type: String) -> Bool {
        type == "wheel" || type == "mousewheel"
    }

    package weak var parentEventTarget: DOMEventTarget?

    func eventParent(for event: DOMEvent, originRoot: Node?) -> DOMEventTarget? { parentEventTarget }

    private func eventPath(_ event: DOMEvent, overriding targetOverride: DOMEventTarget?) -> [EventPathItem] {
        let origin = self as? Node
        let originRoot = origin?.root(composed: false)
        let related = event.relatedTarget as? Node
        var path: [EventPathItem] = []
        var target = targetOverride ?? self
        var adjusted: DOMEventTarget? = related?.retargeted(against: self) ?? event.relatedTarget
        var current: DOMEventTarget? = self
        var tree = originRoot
        var previous: Node?
        while let observer = current {
            let node = observer as? Node
            let slot = previous?.assignedSlot === observer
            if slot || previous?.shadowOptions != nil {
                tree = node?.root(composed: false)
                if let origin { target = origin.retargeted(against: observer) }
                if let related { adjusted = related.retargeted(against: observer) }
            }
            let atTarget = path.isEmpty || target === observer
            if atTarget && adjusted === observer && (!path.isEmpty || event.relatedTarget !== observer) {
                break
            }
            // A composed submit event stops where the form and submitter
            // retarget to the same host. Always include the dispatch target.
            if atTarget, !path.isEmpty, event.submitter?.retargeted(against: observer) === target {
                break
            }
            path.append(
                EventPathItem(
                    current: observer,
                    target: target,
                    related: adjusted,
                    atTarget: atTarget,
                    inShadowTree: tree?.shadowOptions != nil,
                    closedRoot: node?.shadowOptions?.mode == .closed,
                    closedSlot: slot && tree?.shadowOptions?.mode == .closed
                )
            )
            previous = node
            current = observer.eventParent(for: event, originRoot: originRoot)
        }
        return path
    }

    /// Registers a listener and returns a token for deterministic removal.
    @discardableResult
    public func addEventListener(
        _ type: String,
        options: DOMEventListenerOptions = .init(),
        _ listener: @escaping (DOMEvent) -> Void
    ) -> DOMEventListenerToken {
        var entry = EventListener(options: options, callback: listener)
        if Self.isWheelEventType(type) {
            wheelListenerCount += 1
            if !options.passive { nonPassiveWheelListenerCount += 1 }
            if let document = (self as? Node)?.nodeDocument {
                document.documentWheelListenerCount += 1
                if !options.passive { document.documentNonPassiveWheelListenerCount += 1 }
                entry.wheelDocument = document
            }
        }
        eventListeners[type, default: []].append(entry)
        return entry.token
    }

    public func removeEventListener(_ type: String, token: DOMEventListenerToken) {
        guard let list = eventListeners[type],
            let entry = list.first(where: { $0.token === token && !$0.token.removed })
        else { return }
        entry.token.removed = true
        if Self.isWheelEventType(type) {
            wheelListenerCount -= 1
            if !entry.options.passive { nonPassiveWheelListenerCount -= 1 }
            if let document = entry.wheelDocument {
                document.documentWheelListenerCount -= 1
                if !entry.options.passive { document.documentNonPassiveWheelListenerCount -= 1 }
            }
        }
        discardRemovedListeners(for: type)
    }

    package func hasEventListeners(for type: String) -> Bool {
        eventListeners[type]?.contains(where: { !$0.token.removed }) == true
    }

    package func hasEventListenersOnPath(for event: DOMEvent) -> Bool {
        eventPath(event, overriding: nil).contains { $0.current.hasEventListeners(for: event.type) }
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
        let path = eventPath(event, overriding: targetOverride)
        let control =
            event.type == "click" && event.mouse != nil
            ? Node.activationControl(on: path.map(\.current), bubbles: event.bubbles) : nil
        let activation = control.flatMap(Node.InputActivation.init)
        let node = event.isTrusted ? self as? Node : nil
        let measured = node.flatMap { ($0.nodeDocument ?? $0).measureDispatch?(event, $0) }
        dispatchListeners(event, path: path)
        measured?()
        try activation?.finish(canceled: event.defaultPrevented, byUser: event.isTrusted)
        if !event.defaultPrevented, let control {
            if control.tag == "label" {
                if let associated = control.labeledControl,
                    !path.contains(where: { $0.current === associated })
                {
                    try associated.click(forwardedFrom: event)
                }
            } else if control.tag == "summary" {
                control.activateDisclosureSummary()
            } else {
                try control.activateFormButton(from: self as? Node)
            }
        }
        return !event.defaultPrevented
    }

    private func dispatchListeners(_ event: DOMEvent, path: [EventPathItem]) {
        event.dispatching = true
        let clear = path.last(where: \.atTarget)?.clearsTargets == true
        defer {
            if clear {
                event.target = nil
                event.relatedTarget = nil
            }
            event.path = []
            event.dispatchObjects = []
            event.currentTarget = nil
            event.currentTargetInShadowTree = false
            event.eventPhase = .none
            event.propagationStopped = false
            event.immediatePropagationStopped = false
            event.dispatching = false
        }

        event.path = path

        for item in path.reversed() {
            item.current.invoke(event, item: item, capture: true)
        }
        for item in path where item.atTarget || event.bubbles {
            item.current.invoke(event, item: item, capture: false)
        }
    }

    private func invoke(_ event: DOMEvent, item: EventPathItem, capture: Bool) {
        event.target = item.target
        event.relatedTarget = item.related
        // Swift's array snapshot defers additions to the next invocation. Tokens
        // also mark removals in any active snapshot, including nested dispatch.
        guard !event.propagationStopped, let snapshot = eventListeners[event.type] else { return }
        event.currentTarget = self
        event.currentTargetInShadowTree = item.inShadowTree
        event.eventPhase = item.atTarget ? .atTarget : (capture ? .capturing : .bubbling)
        var removedOnce = false
        for listener in snapshot where listener.options.capture == capture && !listener.token.removed {
            if listener.options.once {
                listener.token.removed = true
                if Self.isWheelEventType(event.type) {
                    wheelListenerCount -= 1
                    if !listener.options.passive { nonPassiveWheelListenerCount -= 1 }
                    if let document = listener.wheelDocument {
                        document.documentWheelListenerCount -= 1
                        if !listener.options.passive { document.documentNonPassiveWheelListenerCount -= 1 }
                    }
                }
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
