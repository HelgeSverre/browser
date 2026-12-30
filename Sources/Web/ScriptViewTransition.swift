import DOM
import JavaScript

/// Same-Document View Transitions API (CSS View Transitions Level 1 & Level 2).
final class ScriptViewTransitions {
    static func isViewTransition(_ object: JSObject) -> Bool { object.hostState is ViewTransitionState }

    private static let activeTransitionSlot = JSHostSlot("activeViewTransition")

    private weak var bridge: ScriptBridge?
    private var transitionPrototype: JSObject?
    private var typeSetPrototype: JSObject?
    private weak var activeState: ViewTransitionState?
    private var isClosed = false

    func install(in bridge: ScriptBridge) {
        self.bridge = bridge
        let context = bridge.context
        typeSetPrototype = installTypeSetInterface(in: context)
        transitionPrototype = installTransitionInterface(in: context)
    }

    func activeTransitionObject(in bridge: ScriptBridge) -> JSValue {
        guard !isClosed, let activeState, activeState.phase != .done,
            let documentWrapper = bridge.cachedWrapper(for: bridge.document),
            let stored = Self.activeTransitionSlot[documentWrapper]
        else { return .null }
        return stored
    }

    func startViewTransition(
        on owner: Node,
        callbackOptions: JSValue?,
        in bridge: ScriptBridge
    ) throws -> JSValue {
        let context = bridge.context
        let (updateCallback, updateCallbackValue, types) = try parseCallbackOptions(
            callbackOptions,
            in: context
        )

        let transitionObject = try makeTransitionObject(
            updateCallback: updateCallback,
            updateCallbackValue: updateCallbackValue,
            types: types,
            in: bridge
        )
        guard let state = transitionObject.hostState as? ViewTransitionState else {
            throw JSError.host("Failed to initialize ViewTransition state")
        }

        // CSS View Transitions 1 §4.3: inactive or hidden documents immediately skip.
        if owner !== bridge.document || isClosed || bridge.isClosed || bridge.isDetached
            || bridge.documentHidden
        {
            let reason = JSHostException(
                "InvalidStateError",
                "View transitions cannot run on an inactive or hidden document"
            )
            skipTransition(state, reason: reason, runCallbackIfPending: !isClosed && !bridge.isClosed)
            return .object(transitionObject)
        }

        // CSS View Transitions 1 §4.3 step 4: skip any active transition before installing the new one.
        if let existing = activeState, existing.phase != .done {
            let reason = JSHostException(
                "AbortError",
                "View transition was skipped because a new view transition started"
            )
            skipTransition(existing, reason: reason, runCallbackIfPending: true)
        }

        setActive(state, object: transitionObject, in: bridge)
        scheduleUpdateCallback(state, in: bridge)
        return .object(transitionObject)
    }

    func documentDidBecomeHidden() {
        guard let activeState, activeState.phase != .done else { return }
        let reason = JSHostException(
            "InvalidStateError",
            "View transition was skipped because the document became hidden"
        )
        skipTransition(activeState, reason: reason, runCallbackIfPending: true)
    }

    func close() {
        isClosed = true
        if let activeState {
            activeState.phase = .done
            activeState.clearCallback()
        }
        clearActive()
    }

    // MARK: - Interface installation

    private func installTypeSetInterface(in context: JSContext) -> JSObject {
        let iterator = context.makeHostIteratorPrototype("ViewTransitionTypeSet Iterator")
        iterator.method("next", length: 0) { [weak context] receiver, _ in
            guard case .object(let object) = receiver,
                let cursor = object.hostState as? ViewTransitionTypeSetCursor
            else {
                throw JSError.type("Expected a ViewTransitionTypeSet iterator")
            }
            guard let context else { return .undefined }
            let result = try context.makeObject()
            guard let entry = cursor.set?.next(after: cursor.last) else {
                cursor.set = nil
                result["value"] = .undefined
                result["done"] = .boolean(true)
                return .object(result)
            }
            cursor.last = entry.number
            let name = JSValue.domString(entry.value)
            result["value"] = cursor.pairs ? try context.makeArray([name, name]) : name
            result["done"] = .boolean(false)
            return .object(result)
        }
        let iteratorPrototype = iterator.prototype

        return context.installHostInterface("ViewTransitionTypeSet") { [weak context] interface in
            func requireSet(_ receiver: JSValue) throws -> ViewTransitionTypeSetState {
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ViewTransitionTypeSetState
                else {
                    throw JSError.type("Expected a ViewTransitionTypeSet")
                }
                return state
            }
            func requireStringArgument(_ arguments: [JSValue], in context: JSContext) throws -> DOMString {
                guard let first = arguments.first else {
                    throw JSError.type("Missing view transition type")
                }
                return try context.domString(first)
            }

            interface.getter("size") { receiver in
                .number(Double(try requireSet(receiver).count))
            }
            interface.method("add", length: 1) { receiver, arguments in
                let set = try requireSet(receiver)
                guard let context else { return .undefined }
                let value = try requireStringArgument(arguments, in: context)
                set.add(value)
                return receiver
            }
            interface.method("has", length: 1) { receiver, arguments in
                let set = try requireSet(receiver)
                guard let context else { return .undefined }
                let value = try requireStringArgument(arguments, in: context)
                return .boolean(set.contains(value))
            }
            interface.method("delete", length: 1) { receiver, arguments in
                let set = try requireSet(receiver)
                guard let context else { return .undefined }
                let value = try requireStringArgument(arguments, in: context)
                return .boolean(set.remove(value))
            }
            interface.method("clear", length: 0) { receiver, _ in
                try requireSet(receiver).removeAll()
                return .undefined
            }
            for name in ["entries", "values"] {
                interface.method(name, length: 0) { receiver, _ in
                    let set = try requireSet(receiver)
                    guard let context else { return .undefined }
                    let object = context.makeHostObject(prototype: iteratorPrototype)
                    object.hostState = ViewTransitionTypeSetCursor(set, pairs: name == "entries")
                    return .object(object)
                }
            }
            interface.prototype["keys"] = interface.prototype["values"]
            context?.installIterator(on: interface.prototype, method: "values")
            interface.method("forEach", length: 1) { receiver, arguments in
                let set = try requireSet(receiver)
                guard let context else { return .undefined }
                let callback = try context.callback(from: arguments.first ?? .undefined)
                let thisArg = arguments.count > 1 ? arguments[1] : .undefined
                var last: UInt64 = 0
                while let entry = set.next(after: last) {
                    try context.hostIterationStep()
                    last = entry.number
                    let value = JSValue.domString(entry.value)
                    _ = try context.invokeCallback(
                        callback,
                        this: thisArg,
                        arguments: [value, value, receiver]
                    )
                }
                return .undefined
            }
        }
    }

    private func installTransitionInterface(in context: JSContext) -> JSObject {
        context.installHostInterface("ViewTransition") { [weak self] interface in
            func requireTransition(_ receiver: JSValue) throws -> ViewTransitionState {
                guard case .object(let object) = receiver,
                    let state = object.hostState as? ViewTransitionState
                else {
                    throw JSError.type("Expected a ViewTransition")
                }
                return state
            }

            interface.getter("updateCallbackDone") { receiver in
                try requireTransition(receiver).updateCallbackDone.value
            }
            interface.getter("ready") { receiver in
                try requireTransition(receiver).ready.value
            }
            interface.getter("finished") { receiver in
                try requireTransition(receiver).finished.value
            }
            interface.getter("types") { receiver in
                .object(try requireTransition(receiver).typesObject)
            }
            interface.method("skipTransition", length: 0) { receiver, _ in
                let state = try requireTransition(receiver)
                guard let self, !self.isClosed else { return .undefined }
                if state.phase != .done {
                    let reason = JSHostException(
                        "AbortError",
                        "View transition was skipped via skipTransition()"
                    )
                    self.skipTransition(state, reason: reason, runCallbackIfPending: true)
                }
                return .undefined
            }
        }
    }

    // MARK: - Option parsing & object construction

    private func parseCallbackOptions(
        _ value: JSValue?,
        in context: JSContext
    ) throws -> (JSCallback?, JSValue?, [DOMString]) {
        guard let value else { return (nil, nil, []) }
        switch value {
        case .undefined, .null:
            return (nil, nil, [])
        case .object:
            if let callback = try? context.callback(from: value) {
                return (callback, value, [])
            }
            let updateValue = try context.property("update", of: value)
            let callback: JSCallback?
            let callbackValue: JSValue?
            switch updateValue {
            case .undefined, .null:
                callback = nil
                callbackValue = nil
            default:
                callback = try context.callback(from: updateValue)
                callbackValue = updateValue
            }

            let typesValue = try context.property("types", of: value)
            let types: [DOMString]
            switch typesValue {
            case .undefined, .null:
                types = []
            default:
                types = try context.iterate(typesValue).map { try context.domString($0) }
            }
            return (callback, callbackValue, types)
        default:
            throw JSError.type("ViewTransition callbackOptions must be a function or options object")
        }
    }

    private func makeTransitionObject(
        updateCallback: JSCallback?,
        updateCallbackValue: JSValue?,
        types: [DOMString],
        in bridge: ScriptBridge
    ) throws -> JSObject {
        let context = bridge.context
        guard let transitionPrototype, let typeSetPrototype else {
            throw JSError.host("ViewTransition interfaces are not installed")
        }
        let typesObject = context.makeHostObject(prototype: typeSetPrototype)
        let typeSetState = ViewTransitionTypeSetState(initial: types)
        typesObject.hostState = typeSetState

        // CSS View Transitions 1 §4.2: ready and updateCallbackDone start marked handled.
        let updateCallbackDone = try context.makePromise(handled: true)
        let ready = try context.makePromise(handled: true)
        let finished = try context.makePromise(handled: false)

        let state = ViewTransitionState(
            updateCallbackDone: updateCallbackDone,
            ready: ready,
            finished: finished,
            typesObject: typesObject,
            updateCallback: updateCallback,
            updateCallbackValue: updateCallbackValue
        )
        let object = context.makeHostObject(prototype: transitionPrototype)
        object.hostState = state
        return object
    }

    // MARK: - Lifecycle state machine

    private func setActive(_ state: ViewTransitionState, object: JSObject, in bridge: ScriptBridge) {
        activeState = state
        if let documentWrapper = bridge.cachedWrapper(for: bridge.document) {
            Self.activeTransitionSlot[documentWrapper] = .object(object)
        }
    }

    private func clearActive(ifMatching state: ViewTransitionState? = nil) {
        if let state, activeState !== state { return }
        activeState = nil
        if let bridge, let documentWrapper = bridge.cachedWrapper(for: bridge.document) {
            Self.activeTransitionSlot[documentWrapper] = nil
        }
    }

    private func scheduleUpdateCallback(_ state: ViewTransitionState, in bridge: ScriptBridge) {
        guard !state.callbackScheduled else { return }
        state.callbackScheduled = true
        try? bridge.context.enqueueMicrotask { [weak self, state] in
            guard let self, !self.isClosed, let bridge = self.bridge, !bridge.isClosed
            else { return }
            self.callUpdateCallback(state, in: bridge)
        }
    }

    private func callUpdateCallback(_ state: ViewTransitionState, in bridge: ScriptBridge) {
        guard !state.callbackInvoked else { return }
        state.callbackInvoked = true
        if state.phase == .pendingCapture {
            state.phase = .updateCallbackCalled
        }

        let callback = state.takeCallback()
        let context = bridge.context
        let returnedValue: JSValue
        if let callback {
            do {
                returnedValue = try context.invokeCallback(callback, this: .undefined, arguments: [])
            } catch {
                settleUpdateCallbackFailure(state, error: error, in: bridge)
                return
            }
        } else {
            returnedValue = .undefined
        }

        do {
            try context.observePromise(returnedValue, retaining: state) { [weak self, weak state] outcome in
                guard let self, let state, !self.isClosed, let bridge = self.bridge, !bridge.isClosed
                else { return }
                switch outcome {
                case .success:
                    self.settleUpdateCallbackSuccess(state, in: bridge)
                case .failure(let error):
                    self.settleUpdateCallbackFailure(state, error: error, in: bridge)
                }
            }
        } catch {
            settleUpdateCallbackFailure(state, error: error, in: bridge)
        }
    }

    private func settleUpdateCallbackSuccess(_ state: ViewTransitionState, in bridge: ScriptBridge) {
        guard !state.updateCallbackDoneSettled else { return }
        state.updateCallbackDoneSettled = true
        let context = bridge.context
        try? context.resolve(state.updateCallbackDone, with: .undefined)

        if state.phase == .done {
            // Skipped before or during the update callback: finished resolves now.
            resolveFinished(state, in: context)
            return
        }

        state.phase = .animating
        if !state.readySettled {
            state.readySettled = true
            try? context.resolve(state.ready, with: .undefined)
        }

        // Complete the visual transition on the next microtask turn so `ready.then(...)`
        // observes `document.activeViewTransition === transition` and can call `skipTransition()`.
        try? context.enqueueMicrotask { [weak self, state] in
            guard let self, !self.isClosed, let bridge = self.bridge, !bridge.isClosed
            else { return }
            guard state.phase == .animating else { return }
            state.phase = .done
            self.clearActive(ifMatching: state)
            self.resolveFinished(state, in: bridge.context)
        }
    }

    private func settleUpdateCallbackFailure(
        _ state: ViewTransitionState,
        error: any Error,
        in bridge: ScriptBridge
    ) {
        guard !state.updateCallbackDoneSettled else { return }
        state.updateCallbackDoneSettled = true
        let context = bridge.context
        try? context.reject(state.updateCallbackDone, because: error)

        if state.phase != .done {
            state.phase = .done
            clearActive(ifMatching: state)
            if !state.readySettled {
                state.readySettled = true
                try? context.reject(state.ready, because: error)
            }
        }

        if !state.finishedSettled {
            state.finishedSettled = true
            try? context.reject(state.finished, because: error)
        }
    }

    private func skipTransition(
        _ state: ViewTransitionState,
        reason: any Error,
        runCallbackIfPending: Bool
    ) {
        guard state.phase != .done else { return }
        let previousPhase = state.phase
        state.phase = .done
        clearActive(ifMatching: state)

        guard let bridge, !bridge.isClosed else {
            state.clearCallback()
            return
        }
        let context = bridge.context

        if !state.readySettled {
            state.readySettled = true
            try? context.reject(state.ready, because: reason)
        }

        if previousPhase == .animating {
            resolveFinished(state, in: context)
        } else if previousPhase == .pendingCapture {
            if runCallbackIfPending {
                scheduleUpdateCallback(state, in: bridge)
            } else {
                state.clearCallback()
            }
        }
        // If previousPhase == .updateCallbackCalled, `finished` settles when `updateCallbackDone` settles.
    }

    private func resolveFinished(_ state: ViewTransitionState, in context: JSContext) {
        guard !state.finishedSettled else { return }
        state.finishedSettled = true
        try? context.resolve(state.finished, with: .undefined)
    }
}

private final class ViewTransitionState: JSReferenceHolder {
    enum Phase {
        case pendingCapture
        case updateCallbackCalled
        case animating
        case done
    }

    var phase: Phase = .pendingCapture
    var callbackScheduled = false
    var callbackInvoked = false
    var updateCallbackDoneSettled = false
    var readySettled = false
    var finishedSettled = false

    let updateCallbackDone: JSHostPromise
    let ready: JSHostPromise
    let finished: JSHostPromise
    let typesObject: JSObject
    private var updateCallback: JSCallback?
    private var updateCallbackValue: JSValue?

    init(
        updateCallbackDone: JSHostPromise,
        ready: JSHostPromise,
        finished: JSHostPromise,
        typesObject: JSObject,
        updateCallback: JSCallback?,
        updateCallbackValue: JSValue?
    ) {
        self.updateCallbackDone = updateCallbackDone
        self.ready = ready
        self.finished = finished
        self.typesObject = typesObject
        self.updateCallback = updateCallback
        self.updateCallbackValue = updateCallbackValue
    }

    func takeCallback() -> JSCallback? {
        let callback = updateCallback
        updateCallback = nil
        updateCallbackValue = nil
        return callback
    }

    func clearCallback() {
        updateCallback = nil
        updateCallbackValue = nil
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(updateCallbackDone)
        graph.visit(ready)
        graph.visit(finished)
        graph.visit(.object(typesObject))
        graph.visit(updateCallbackValue)
    }
}

private final class ViewTransitionTypeSetState {
    struct Entry {
        let number: UInt64
        let value: DOMString
    }

    private var entries: [Entry] = []
    private var nextNumber: UInt64 = 1

    init(initial: [DOMString]) {
        for value in initial {
            add(value)
        }
    }

    var count: Int { entries.count }

    func contains(_ value: DOMString) -> Bool {
        entries.contains(where: { $0.value == value })
    }

    func add(_ value: DOMString) {
        guard !contains(value) else { return }
        entries.append(Entry(number: nextNumber, value: value))
        nextNumber += 1
    }

    @discardableResult
    func remove(_ value: DOMString) -> Bool {
        guard let index = entries.firstIndex(where: { $0.value == value }) else { return false }
        entries.remove(at: index)
        return true
    }

    func removeAll() {
        entries.removeAll()
    }

    func next(after last: UInt64) -> Entry? {
        entries.first(where: { $0.number > last })
    }
}

private final class ViewTransitionTypeSetCursor {
    weak var set: ViewTransitionTypeSetState?
    let pairs: Bool
    var last: UInt64 = 0

    init(_ set: ViewTransitionTypeSetState, pairs: Bool) {
        self.set = set
        self.pairs = pairs
    }
}

extension ScriptBridge {
    func installDocumentViewTransitions(on prototype: JSHostInterface) {
        prototype.getter("activeViewTransition") { [weak self] receiver in
            guard let self else { return .null }
            let owner = try wrappedParent(receiver, as: .document)
            guard owner === document else { return .null }
            return viewTransitions.activeTransitionObject(in: self)
        }
        prototype.method("startViewTransition", length: 0) { [weak self] receiver, arguments in
            guard let self else { return .undefined }
            let owner = try wrappedParent(receiver, as: .document)
            return try viewTransitions.startViewTransition(
                on: owner,
                callbackOptions: arguments.first,
                in: self
            )
        }
    }
}
