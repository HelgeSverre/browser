import DOM
import Foundation
import JavaScript

/// Realm-local History state. Never put a live script object in a tab entry.
final class ScriptHistory {
    private enum Task {
        case traverse(Int)
        case notify(URL, URL, pop: Bool)
    }

    private let location: DocumentLocation
    private weak var context: JSContext?
    private weak var events: EventInterfaces?
    private var popPrototype: JSObject?
    private let popState: EventAttribute
    /// This browser shows no transition of its own while it traverses the history.
    private let hasTransition: EventAttribute
    private var cached: (revision: UInt64, value: JSValue)?
    private let now: @Sendable () -> ContinuousClock.Instant
    private var tasks: [(deadline: ContinuousClock.Instant, task: Task)] = []
    private var isInstalled = false
    var nextDeadline: ContinuousClock.Instant? { tasks.first?.deadline }

    init(
        location: DocumentLocation,
        context: JSContext,
        events: EventInterfaces,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.location = location
        self.context = context
        self.events = events
        self.now = now
        let popState = EventAttribute("state")
        let hasTransition = EventAttribute("hasUAVisualTransition")
        self.popState = popState
        self.hasTransition = hasTransition
        context.defineLazyGlobals(schema: LazyWebAPIs.popStateEvent) { [weak self] _ in
            _ = self?.ensurePopStateEvent()
        }
    }

    @discardableResult
    private func ensurePopStateEvent() -> JSObject? {
        if let popPrototype { return popPrototype }
        guard let context, let events else { return nil }
        let popState = self.popState
        let hasTransition = self.hasTransition
        let popInterface = context.installHostInterface(
            "PopStateEvent",
            length: 1,
            inheriting: events.eventPrototype
        ) { [weak context, weak events] object, arguments in
            guard let context, let events else { throw JSError.host("Context closed") }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            var transition = false
            var state = JSValue.null
            if case .object = options {
                transition = try context.property("hasUAVisualTransition", of: options).isTruthy
                let value = try context.property("state", of: options)
                if case .undefined = value {} else { state = value }
            }
            hasTransition.slot[object] = .boolean(transition)
            popState.slot[object] = state
        }
        popState.install(on: popInterface)
        hasTransition.install(on: popInterface)
        popPrototype = popInterface.prototype
        return popPrototype
    }

    func installLazy(in bridge: ScriptBridge) {
        bridge.context.defineLazyGlobals(schema: LazyWebAPIs.history) { [weak self, weak bridge] _ in
            guard let self, let bridge else { return }
            self.install(in: bridge)
        }
        location.fragmentChanged = { [weak self, weak bridge] old, new in
            guard let self, let bridge else { return }
            // Host-driven navigation enters the realm in a document task. A
            // Location setter is already in script and fires popstate inline.
            let synchronous = bridge.context.isExecuting
            enqueue(.notify(old, new, pop: !synchronous))
            if synchronous {
                do { try dispatchPopState(in: bridge) } catch { bridge.reportException(error) }
            }
        }
        for type in ["popstate", "hashchange"] {
            bridge.eventListeners.installHandler(type, on: bridge.window, target: bridge.windowTarget)
        }
    }

    func install(in bridge: ScriptBridge) {
        guard !isInstalled else { return }
        isInstalled = true
        let context = bridge.context
        _ = context.installHostInterface("History") { interface in
            let history = context.makeHostObject(prototype: interface.prototype)
            bridge.window.defineAccessor("history") { .object(history) }
            let checked = { [weak history, weak bridge] (receiver: JSValue) throws -> ScriptBridge in
                guard case .object(let object) = receiver, object === history, let bridge else {
                    throw JSError.type("Expected a History receiver")
                }
                return bridge
            }
            interface.getter("length") { .number(Double(try checked($0).location.history.length)) }
            interface.getter("state") { receiver in
                let bridge = try checked(receiver)
                return try bridge.history.state(in: bridge.context)
            }
            interface.accessor(
                "scrollRestoration",
                get: { receiver in
                    let bridge = try checked(receiver)
                    guard !bridge.isClosed else {
                        throw JSHostException("SecurityError", "The document is not fully active")
                    }
                    return .string(bridge.location.history.scrollRestoration.rawValue)
                },
                set: { receiver, value in
                    let bridge = try checked(receiver)
                    guard !bridge.isClosed else {
                        throw JSHostException("SecurityError", "The document is not fully active")
                    }
                    let raw = try bridge.context.string(value)
                    guard let mode = NavigationHistory.ScrollRestoration(rawValue: raw) else { return }
                    bridge.location.history.scrollRestoration = mode
                }
            )
            for name in ["pushState", "replaceState"] {
                interface.method(name, length: 2) { receiver, args in
                    let bridge = try checked(receiver)
                    try bridge.history.update(args, replace: name == "replaceState", in: bridge)
                    return .undefined
                }
            }
            for name in ["back", "forward", "go"] {
                interface.method(name, length: 0) { receiver, args in
                    let bridge = try checked(receiver)
                    let delta: Int
                    switch name {
                    case "back": delta = -1
                    case "forward": delta = 1
                    default: delta = Int(try bridge.context.int32(args.first ?? .undefined))
                    }
                    bridge.history.enqueue(.traverse(delta))
                    return .undefined
                }
            }
        }
    }

    private func state(in context: JSContext) throws -> JSValue {
        let history = location.history
        guard let clone = history.current?.state else { return .null }
        if let cached, cached.revision == history.revision { return cached.value }
        let value = try context.reconstructStructuredClone(clone)
        cached = (history.revision, value)
        return value
    }

    private func update(_ args: [JSValue], replace: Bool, in bridge: ScriptBridge) throws {
        let context = bridge.context
        guard args.count >= 2 else { throw JSError.type("History requires state and a title") }
        _ = try context.string(args[1])
        let address: String
        switch args.dropFirst(2).first {
        case nil, .null, .undefined: address = ""
        case let value?: address = try context.string(value)
        }
        do {
            try context.withStructuredClone(args[0], transfer: .sequence(.undefined)) { clone in
                var url = location.url
                if !address.isEmpty {
                    guard let current = URLRecord.parse(url.absoluteString),
                        let target = URLRecord.parse(address, base: bridge.documentBaseURL),
                        current.canRewrite(to: target),
                        let resolved = URL(string: target.href)
                    else { throw JSHostException("SecurityError", "Cannot rewrite the document URL") }
                    url = resolved
                }
                let state = try context.reconstructStructuredClone(clone)
                location.history.update(url, state: clone, replace: replace)
                cached = (location.history.revision, state)
            }
        } catch is JSStructuredCloneError {
            throw JSHostException("DataCloneError", "History state could not be cloned")
        }
    }

    private func enqueue(_ task: Task) {
        tasks.append((now(), task))
    }

    func didTraverse(from old: URL) {
        enqueue(.notify(old, location.url, pop: true))
    }

    func deliver(in bridge: ScriptBridge) throws {
        switch tasks.removeFirst().task {
        case .traverse(0):
            location.pending = .reload
        case .traverse(let delta):
            guard let target = location.history.entry(offset: delta) else { return }
            guard target.document == location.history.current?.document else {
                if target.url.isNavigable { location.pending = .traverse(target) }
                return
            }
            let old = location.url
            location.history.commit(target.url, replacing: target, restoring: true)
            location.restoreScroll()
            location.indicateTarget()
            try notify(from: old, to: target.url, pop: true, in: bridge)
        case .notify(let old, let new, let pop):
            try notify(from: old, to: new, pop: pop, in: bridge)
        }
    }

    private func dispatchPopState(in bridge: ScriptBridge) throws {
        guard bridge.eventListeners.observes("popstate"), let popPrototype = ensurePopStateEvent() else {
            return
        }
        let state = try state(in: bridge.context)
        let event = DOMEvent(type: "popstate")
        try bridge.events.dispatch(event, on: bridge.window, prototype: popPrototype) { object in
            popState.slot[object] = state
            hasTransition.slot[object] = .boolean(false)
        }
    }

    private func notify(from old: URL, to new: URL, pop: Bool, in bridge: ScriptBridge) throws {
        if pop { try dispatchPopState(in: bridge) }
        if old.fragment != new.fragment {
            try bridge.events.dispatchHashChange(on: bridge.window, from: old, to: new)
        }
    }
}
