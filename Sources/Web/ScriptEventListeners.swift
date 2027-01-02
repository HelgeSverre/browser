import DOM
import JavaScript

/// Realm-local callback identities and IDL handlers for a set of DOM event targets.
/// The target owns dispatch order, capture, removal and once-only listeners.
final class ScriptEventListeners {
    private enum Key: Hashable {
        case listener(target: ObjectIdentifier, callback: ObjectIdentifier, capture: Bool)
        case handler(ObjectIdentifier)
    }

    private struct Registration {
        let target: DOMEventTarget
        let token: DOMEventListenerToken
        var value: JSValue
        var compile: (() -> JSValue?)?
        var abort: ListenerAbort?
    }

    private final class ListenerAbort: AbortAlgorithm {
        private let signal: JSValue
        private let removeListener: () -> Void

        init(signal: JSValue, removeListener: @escaping () -> Void) {
            self.signal = signal
            self.removeListener = removeListener
        }

        func visitReferences(_ graph: inout JSReferenceGraph) { graph.visit(signal) }

        func abort(reason: JSValue) { removeListener() }

        func detach() {
            if case .object(let object) = signal {
                (object.hostState as? ScriptAbortSignal)?.remove(self)
            }
        }
    }

    private unowned let context: JSContext
    private let invoke: (JSValue, DOMEvent, _ isHandler: Bool) -> Void
    // The scheduler checks for observation on each scroll. Index by event
    // type so that unrelated targets and event types do not require a scan.
    var didChange: (() -> Void)?
    /// Some targets start their underlying device only on a new registration.
    var didAdd: ((String) -> Void)?
    private var registrations: [String: [Key: Registration]] = [:] {
        didSet { didChange?() }
    }

    init(context: JSContext, invoke: @escaping (JSValue, DOMEvent, Bool) -> Void) {
        self.context = context
        self.invoke = invoke
    }

    deinit { removeAll() }

    func forSingleTarget() -> ScriptEventListeners {
        ScriptEventListeners(context: context, invoke: invoke)
    }

    func visitActiveNodes(_ visit: (Node) -> Void) {
        for group in registrations.values {
            for registration in group.values {
                if let node = registration.target as? Node { visit(node) }
            }
        }
    }

    var hasAny: Bool { !registrations.isEmpty }

    func observes(_ type: String) -> Bool {
        registrations[type] != nil
    }

    @discardableResult
    private func remove(_ key: Key, for type: String) -> Registration? {
        let removed = registrations[type]?.removeValue(forKey: key)
        removed?.abort?.detach()
        if registrations[type]?.isEmpty == true { registrations[type] = nil }
        return removed
    }

    /// A wrapper-owned target must report callbacks, including closures that
    /// capture the wrapper. DOM dispatch closures hold only the lookup key.
    func visitReferences(_ graph: inout JSReferenceGraph) {
        for group in registrations.values {
            for registration in group.values {
                graph.visit(registration.value)
                graph.visit(record: registration.abort)
            }
        }
    }

    func update(_ arguments: [JSValue], on target: DOMEventTarget, adding: Bool) throws {
        guard arguments.count >= 2 else { throw JSError.type("Missing event type or listener") }
        try update(
            arguments[1],
            for: try context.string(arguments[0]),
            on: target,
            adding: adding,
            options: arguments.dropFirst(2).first ?? .undefined
        )
    }

    func update(
        _ value: JSValue,
        for type: String,
        on target: DOMEventTarget,
        adding: Bool,
        options input: JSValue = .undefined
    ) throws {
        // Convert the nullable callback before reading the options dictionary.
        // A null listener still requires all arguments to be valid.
        let listener: JSObject?
        switch value {
        case .null, .undefined: listener = nil
        case .object(let object): listener = object
        default: throw JSError.type("Expected a listener")
        }
        var options = DOMEventListenerOptions()
        var abortSignal: (value: JSValue, source: ScriptAbortSignal)?
        if case .object = input {
            options.capture = try context.property("capture", of: input).isTruthy
            if adding {
                options.once = try context.property("once", of: input).isTruthy
                options.passive = try context.property("passive", of: input).isTruthy
                switch try context.property("signal", of: input) {
                case .undefined: break
                case let signal:
                    abortSignal = (signal, try ScriptAbortSignal.require(signal, in: context))
                }
            }
        } else {
            options.capture = input.isTruthy
        }
        guard let listener else { return }
        let key = Key.listener(
            target: ObjectIdentifier(target),
            callback: ObjectIdentifier(listener),
            capture: options.capture
        )
        guard adding else {
            if let removed = remove(key, for: type) {
                target.removeEventListener(type, token: removed.token)
            }
            return
        }
        guard abortSignal?.source.aborted != true, registrations[type]?[key] == nil else { return }
        let token = target.addEventListener(type, options: options) { [weak self] event in
            guard let self, let registration = registrations[type]?[key] else { return }
            // Even looking up the listener's method can reenter dispatch.
            if options.once { remove(key, for: type) }
            invoke(registration.value, event, false)
        }
        var registration = Registration(target: target, token: token, value: value)
        if let abortSignal {
            // A removed or once-only listener can be registered again under the same key.
            let abort = ListenerAbort(signal: abortSignal.value) { [weak self] in
                guard let self, registrations[type]?[key]?.token === token,
                    let removed = remove(key, for: type)
                else { return }
                removed.target.removeEventListener(type, token: token)
            }
            try abortSignal.source.add(abort)
            registration.abort = abort
        }
        registrations[type, default: [:]][key] = registration
        didAdd?(type)
    }

    func installHandler(_ type: String, on object: JSObject, target: DOMEventTarget) {
        object.defineAccessor(
            "on" + type,
            getter: { [weak self, weak target] in
                guard let self, let target else { return .null }
                return handler(type, on: target)
            },
            setter: { [weak self, weak target] value in
                guard let self, let target else { return }
                setHandler(type, on: target, to: value)
            }
        )
    }

    func handler(_ type: String, on target: DOMEventTarget) -> JSValue {
        let key = Key.handler(ObjectIdentifier(target))
        guard var registration = registrations[type]?[key] else { return .null }
        if let compile = registration.compile {
            // Report a syntax error only once. Its error event can reenter
            // this getter or replace the handler before compilation returns.
            registration.compile = nil
            registrations[type]?[key] = registration
            guard let value = compile() else {
                // A windowless document keeps the source pending.
                registrations[type]?[key]?.compile = compile
                return .null
            }
            if case .object = value { registrations[type]?[key]?.value = value }
            return value
        }
        return registration.value
    }

    func setHandler(_ type: String, on target: DOMEventTarget, to value: JSValue) {
        guard case .object = value else {
            let key = Key.handler(ObjectIdentifier(target))
            if let old = remove(key, for: type) {
                target.removeEventListener(type, token: old.token)
            }
            return
        }
        activate(type, on: target, value: value)
        didAdd?(type)
    }

    func setContentHandler(_ type: String, on target: DOMEventTarget, compile: @escaping () -> JSValue?) {
        activate(type, on: target, value: .null, compile: compile)
    }

    private func activate(
        _ type: String,
        on target: DOMEventTarget,
        value: JSValue,
        compile: (() -> JSValue?)? = nil
    ) {
        // Replacing a handler keeps its position among registered listeners.
        let key = Key.handler(ObjectIdentifier(target))
        let token =
            registrations[type]?[key]?.token
            ?? target.addEventListener(type) { [weak self, weak target] event in
                guard let self, let target else { return }
                let value = handler(type, on: target)
                guard value.isCallable else { return }
                invoke(value, event, true)
            }
        registrations[type, default: [:]][key] = Registration(
            target: target,
            token: token,
            value: value,
            compile: compile
        )
    }

    func removeAll() {
        for (type, group) in registrations {
            for registration in group.values {
                registration.abort?.detach()
                registration.target.removeEventListener(type, token: registration.token)
            }
        }
        registrations.removeAll()
    }
}
