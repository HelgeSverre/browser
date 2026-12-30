import DOM
import Foundation
import JavaScript

/// WHATWG HTML Navigation API (`window.navigation`, `Navigation`, `NavigateEvent`,
/// `NavigationHistoryEntry`, `NavigationDestination`, `NavigationCurrentEntryChangeEvent`,
/// `NavigationTransition`, `NavigationActivation`, `NavigationPrecommitController`).
final class ScriptNavigation {
    static func isActivation(_ object: JSObject) -> Bool { object.hostState is ActivationState }

    enum NavigationType: String, Sendable {
        case push
        case replace
        case reload
        case traverse
    }

    private final class EntryState {
        var entry: NavigationHistory.Entry
        let currentDocumentID: UUID?

        init(entry: NavigationHistory.Entry, currentDocumentID: UUID?) {
            self.entry = entry
            self.currentDocumentID = currentDocumentID
        }

        static func require(_ receiver: JSValue) throws -> EntryState {
            guard case .object(let object) = receiver, let state = object.hostState as? EntryState else {
                throw JSError.type("Expected a NavigationHistoryEntry")
            }
            return state
        }
    }

    private final class DestinationState {
        var url: String
        let key: String
        let id: String
        let index: Int
        let sameDocument: Bool
        var stateClone: JSStructuredClone?

        init(
            url: String,
            key: String,
            id: String,
            index: Int,
            sameDocument: Bool,
            stateClone: JSStructuredClone?
        ) {
            self.url = url
            self.key = key
            self.id = id
            self.index = index
            self.sameDocument = sameDocument
            self.stateClone = stateClone
        }

        static func require(_ receiver: JSValue) throws -> DestinationState {
            guard case .object(let object) = receiver, let state = object.hostState as? DestinationState
            else {
                throw JSError.type("Expected a NavigationDestination")
            }
            return state
        }
    }

    private final class NavigateEventState {
        let navigationType: NavigationType
        let destination: JSObject
        let destinationState: DestinationState
        let canIntercept: Bool
        let userInitiated: Bool
        let hashChange: Bool
        let signalObject: JSObject
        let signal: ScriptAbortSignal
        let info: JSValue
        var isDispatching = false
        var intercepted = false
        var precommitHandlers: [JSValue] = []
        var handlers: [JSValue] = []
        var focusReset: String?
        var scrollBehavior: String?

        init(
            navigationType: NavigationType,
            destination: JSObject,
            destinationState: DestinationState,
            canIntercept: Bool,
            userInitiated: Bool,
            hashChange: Bool,
            signalObject: JSObject,
            signal: ScriptAbortSignal,
            info: JSValue
        ) {
            self.navigationType = navigationType
            self.destination = destination
            self.destinationState = destinationState
            self.canIntercept = canIntercept
            self.userInitiated = userInitiated
            self.hashChange = hashChange
            self.signalObject = signalObject
            self.signal = signal
            self.info = info
        }
    }

    private final class CurrentEntryChangeState {
        let navigationType: NavigationType?
        let from: JSObject

        init(navigationType: NavigationType?, from: JSObject) {
            self.navigationType = navigationType
            self.from = from
        }
    }

    private final class TransitionState: JSReferenceHolder {
        var navigationType: NavigationType
        let from: JSObject
        let committed: JSHostPromise
        let finished: JSHostPromise

        init(
            navigationType: NavigationType,
            from: JSObject,
            committed: JSHostPromise,
            finished: JSHostPromise
        ) {
            self.navigationType = navigationType
            self.from = from
            self.committed = committed
            self.finished = finished
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(.object(from))
            graph.visit(committed)
            graph.visit(finished)
        }

        static func require(_ receiver: JSValue) throws -> TransitionState {
            guard case .object(let object) = receiver, let state = object.hostState as? TransitionState
            else {
                throw JSError.type("Expected a NavigationTransition")
            }
            return state
        }
    }

    private final class PrecommitControllerState {
        weak var pending: PendingCommit?

        init(pending: PendingCommit) {
            self.pending = pending
        }

        static func require(_ receiver: JSValue) throws -> PrecommitControllerState {
            guard case .object(let object) = receiver,
                let state = object.hostState as? PrecommitControllerState
            else {
                throw JSError.type("Expected a NavigationPrecommitController")
            }
            return state
        }
    }

    private final class PendingCommit: JSReferenceHolder {
        var targetURL: URL
        var navigationType: NavigationType
        var replace: Bool
        var stateClone: JSStructuredClone?
        let targetEntry: NavigationHistory.Entry?
        let oldObject: JSObject
        let destinationObject: JSObject
        let destinationState: DestinationState
        let transitionState: TransitionState
        let controllerObject: JSObject
        var postCommitHandlers: [JSValue]
        var isPrecommitActive = true

        init(
            targetURL: URL,
            navigationType: NavigationType,
            replace: Bool,
            stateClone: JSStructuredClone?,
            targetEntry: NavigationHistory.Entry?,
            oldObject: JSObject,
            destinationObject: JSObject,
            destinationState: DestinationState,
            transitionState: TransitionState,
            controllerObject: JSObject,
            postCommitHandlers: [JSValue]
        ) {
            self.targetURL = targetURL
            self.navigationType = navigationType
            self.replace = replace
            self.stateClone = stateClone
            self.targetEntry = targetEntry
            self.oldObject = oldObject
            self.destinationObject = destinationObject
            self.destinationState = destinationState
            self.transitionState = transitionState
            self.controllerObject = controllerObject
            self.postCommitHandlers = postCommitHandlers
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(.object(oldObject))
            graph.visit(.object(destinationObject))
            graph.visit(.object(controllerObject))
            postCommitHandlers.claimStorage()
            for handler in postCommitHandlers {
                graph.visit(handler)
            }
        }
    }

    private final class ActivationState: JSReferenceHolder {
        let from: JSObject?
        let entry: JSObject
        let navigationType: NavigationType

        init(from: JSObject?, entry: JSObject, navigationType: NavigationType) {
            self.from = from
            self.entry = entry
            self.navigationType = navigationType
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            if let from { graph.visit(.object(from)) }
            graph.visit(.object(entry))
        }

        static func require(_ receiver: JSValue) throws -> ActivationState {
            guard case .object(let object) = receiver, let state = object.hostState as? ActivationState
            else {
                throw JSError.type("Expected a NavigationActivation")
            }
            return state
        }
    }

    private final class ActiveTransition: JSReferenceHolder {
        let transitionObject: JSObject
        let transitionCommitted: JSHostPromise
        let transitionFinished: JSHostPromise
        let resultCommitted: JSHostPromise
        let resultFinished: JSHostPromise
        var entry: JSObject?
        let signalObject: JSObject
        let signal: ScriptAbortSignal
        let navigationObject: JSObject
        var pendingCommit: PendingCommit?
        var committed = false
        var settled = false

        init(
            transitionObject: JSObject,
            transitionCommitted: JSHostPromise,
            transitionFinished: JSHostPromise,
            resultCommitted: JSHostPromise,
            resultFinished: JSHostPromise,
            entry: JSObject?,
            signalObject: JSObject,
            signal: ScriptAbortSignal,
            navigationObject: JSObject,
            pendingCommit: PendingCommit? = nil
        ) {
            self.transitionObject = transitionObject
            self.transitionCommitted = transitionCommitted
            self.transitionFinished = transitionFinished
            self.resultCommitted = resultCommitted
            self.resultFinished = resultFinished
            self.entry = entry
            self.signalObject = signalObject
            self.signal = signal
            self.navigationObject = navigationObject
            self.pendingCommit = pendingCommit
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(.object(transitionObject))
            graph.visit(transitionCommitted)
            graph.visit(transitionFinished)
            graph.visit(resultCommitted)
            graph.visit(resultFinished)
            if let entry { graph.visit(.object(entry)) }
            graph.visit(.object(signalObject))
            graph.visit(.object(navigationObject))
            if let pendingCommit { graph.visit(record: pendingCommit) }
        }
    }

    private final class NavigationHostState: ScriptEventTarget {
        let target: DOMEventTarget
        let listeners: ScriptEventListeners
        var activeTransition: ActiveTransition?
        var activationObject: JSObject?

        init(target: DOMEventTarget, listeners: ScriptEventListeners) {
            self.target = target
            self.listeners = listeners
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            listeners.visitReferences(&graph)
            if let activeTransition {
                graph.visit(record: activeTransition)
            }
            if let activationObject {
                graph.visit(.object(activationObject))
            }
        }
    }

    private let location: DocumentLocation
    private let context: JSContext
    private let events: EventInterfaces
    private weak var bridge: ScriptBridge?

    private let target = DOMEventTarget()
    private var hostState: NavigationHostState?
    private var navigationObject: JSObject?
    private var entryPrototype: JSObject?
    private weak var currentEntryObject: JSObject?
    private var destinationPrototype: JSObject?
    private var navigateEventPrototype: JSObject?
    private var currentEntryChangePrototype: JSObject?
    private var transitionPrototype: JSObject?
    private var activationPrototype: JSObject?
    private var precommitControllerPrototype: JSObject?

    private let navigateStates = NSMapTable<JSObject, NavigateEventState>.weakToStrongObjects()
    private let changeStates = NSMapTable<JSObject, CurrentEntryChangeState>.weakToStrongObjects()

    init(location: DocumentLocation, context: JSContext, events: EventInterfaces) {
        self.location = location
        self.context = context
        self.events = events
    }

    private var isInstalled = false

    func installLazy(in bridge: ScriptBridge) {
        self.bridge = bridge
        bridge.context.defineLazyGlobals(schema: LazyWebAPIs.navigation) { [weak self, weak bridge] _ in
            guard let self, let bridge else { return }
            self.install(in: bridge)
        }
    }

    func install(in bridge: ScriptBridge) {
        guard !isInstalled else { return }
        isInstalled = true
        self.bridge = bridge
        let context = bridge.context
        let events = bridge.events

        entryPrototype = context.installHostInterface(
            "NavigationHistoryEntry",
            inheriting: events.targetPrototype
        ) { [weak self] interface in
            interface.getter("key") { .string(try EntryState.require($0).entry.key.uuidString) }
            interface.getter("id") { .string(try EntryState.require($0).entry.id.uuidString) }
            interface.getter("url") { .string(try EntryState.require($0).entry.url.absoluteString) }
            interface.getter("index") { receiver in
                let state = try EntryState.require(receiver)
                guard let self else { return .number(-1) }
                let idx = self.location.history.index(ofKey: state.entry.key)
                if let idx, self.location.history.entry(at: idx)?.id == state.entry.id {
                    return .number(Double(idx))
                }
                return .number(-1)
            }
            interface.getter("sameDocument") { receiver in
                let state = try EntryState.require(receiver)
                return .boolean(state.entry.document == state.currentDocumentID)
            }
            interface.method("getState", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let state = try EntryState.require(receiver)
                guard let clone = state.entry.navigationState else { return .undefined }
                return try context.reconstructStructuredClone(clone)
            }
            interface.accessor(
                "ondispose",
                get: { [weak bridge] receiver in
                    guard let bridge, case .object(let object) = receiver,
                        let endpoint = object.eventTarget
                    else { return .null }
                    return bridge.eventListeners.handler("dispose", on: endpoint)
                },
                set: { [weak bridge] receiver, value in
                    guard let bridge, case .object(let object) = receiver,
                        let endpoint = object.eventTarget
                    else { return }
                    bridge.eventListeners.setHandler("dispose", on: endpoint, to: value)
                }
            )
        }

        destinationPrototype = context.installHostInterface("NavigationDestination") { interface in
            interface.getter("url") { .string(try DestinationState.require($0).url) }
            interface.getter("key") { .string(try DestinationState.require($0).key) }
            interface.getter("id") { .string(try DestinationState.require($0).id) }
            interface.getter("index") { .number(Double(try DestinationState.require($0).index)) }
            interface.getter("sameDocument") { .boolean(try DestinationState.require($0).sameDocument) }
            interface.method("getState", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let state = try DestinationState.require(receiver)
                guard let clone = state.stateClone else { return .undefined }
                return try context.reconstructStructuredClone(clone)
            }
        }

        let navigateStates = self.navigateStates
        let navigateInterface = context.installHostInterface(
            "NavigateEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { [weak events, weak context] object, arguments in
            guard let events, let context else { throw JSError.host("Context closed") }
            let options = try events.initializeConstructedEvent(object, arguments: arguments)
            if case .object = options {
                let rawNavType = try context.property("navigationType", of: options)
                let navType: NavigationType
                if case .undefined = rawNavType {
                    navType = .push
                } else {
                    let text = try context.string(rawNavType)
                    guard let parsed = NavigationType(rawValue: text) else {
                        throw JSError.type("Invalid navigationType '\(text)'")
                    }
                    navType = parsed
                }
                let destValue = try context.property("destination", of: options)
                let destState = try DestinationState.require(destValue)
                guard case .object(let destObject) = destValue else {
                    throw JSError.type("NavigateEvent requires a NavigationDestination")
                }
                let signalValue = try context.property("signal", of: options)
                guard case .object(let signalObject) = signalValue,
                    let signal = signalObject.hostState as? ScriptAbortSignal
                else {
                    throw JSError.type("NavigateEvent requires an AbortSignal")
                }
                let canIntercept = try context.property("canIntercept", of: options).isTruthy
                let userInitiated = try context.property("userInitiated", of: options).isTruthy
                let hashChange = try context.property("hashChange", of: options).isTruthy
                let info = try context.property("info", of: options)
                navigateStates.setObject(
                    NavigateEventState(
                        navigationType: navType,
                        destination: destObject,
                        destinationState: destState,
                        canIntercept: canIntercept,
                        userInitiated: userInitiated,
                        hashChange: hashChange,
                        signalObject: signalObject,
                        signal: signal,
                        info: info
                    ),
                    forKey: object
                )
            }
        }
        func requireNavigateState(_ receiver: JSValue) throws -> NavigateEventState {
            guard case .object(let object) = receiver, let s = navigateStates.object(forKey: object) else {
                throw JSError.type("Expected a NavigateEvent")
            }
            return s
        }
        navigateInterface.getter("navigationType") {
            .string(try requireNavigateState($0).navigationType.rawValue)
        }
        navigateInterface.getter("destination") { .object(try requireNavigateState($0).destination) }
        navigateInterface.getter("canIntercept") { .boolean(try requireNavigateState($0).canIntercept) }
        navigateInterface.getter("userInitiated") { .boolean(try requireNavigateState($0).userInitiated) }
        navigateInterface.getter("hashChange") { .boolean(try requireNavigateState($0).hashChange) }
        navigateInterface.getter("signal") { .object(try requireNavigateState($0).signalObject) }
        navigateInterface.getter("formData") { receiver in
            _ = try requireNavigateState(receiver)
            return .null
        }
        navigateInterface.getter("downloadRequest") { receiver in
            _ = try requireNavigateState(receiver)
            return .null
        }
        navigateInterface.getter("info") { try requireNavigateState($0).info }
        navigateInterface.getter("hasUAVisualTransition") { receiver in
            _ = try requireNavigateState(receiver)
            return .boolean(false)
        }
        navigateInterface.getter("sourceElement") { receiver in
            _ = try requireNavigateState(receiver)
            return .null
        }
        navigateInterface.method("intercept", length: 0) { [weak context] receiver, arguments in
            let event = try EventInterfaces.event(receiver)
            let s = try requireNavigateState(receiver)

            var precommitHandler: JSValue?
            var handler: JSValue?
            var focusReset: String?
            var scrollBehavior: String?

            if let context, let first = arguments.first {
                switch first {
                case .undefined, .null:
                    break
                case .object(let options):
                    let precommitValue = try context.property("precommitHandler", of: .object(options))
                    if case .undefined = precommitValue {
                    } else {
                        _ = try context.callback(from: precommitValue)
                        precommitHandler = precommitValue
                    }
                    let handlerValue = try context.property("handler", of: .object(options))
                    if case .undefined = handlerValue {
                    } else {
                        _ = try context.callback(from: handlerValue)
                        handler = handlerValue
                    }
                    let focusValue = try context.property("focusReset", of: .object(options))
                    if case .undefined = focusValue {
                    } else {
                        let parsed = try context.string(focusValue)
                        guard parsed == "after-transition" || parsed == "manual" else {
                            throw JSError.type("Invalid focusReset value '\(parsed)'")
                        }
                        focusReset = parsed
                    }
                    let scrollValue = try context.property("scroll", of: .object(options))
                    if case .undefined = scrollValue {
                    } else {
                        let parsed = try context.string(scrollValue)
                        guard parsed == "after-transition" || parsed == "manual" else {
                            throw JSError.type("Invalid scroll value '\(parsed)'")
                        }
                        scrollBehavior = parsed
                    }
                default:
                    throw JSError.type("NavigateEvent.intercept options must be an object")
                }
            }

            guard s.canIntercept else {
                throw JSHostException("SecurityError", "Cannot intercept a cross-origin navigation")
            }
            guard event.cancelable, s.isDispatching, !event.defaultPrevented else {
                throw JSHostException("InvalidStateError", "Cannot intercept this navigation")
            }

            s.intercepted = true
            if let precommitHandler { s.precommitHandlers.append(precommitHandler) }
            if let handler { s.handlers.append(handler) }
            if let focusReset { s.focusReset = focusReset }
            if let scrollBehavior { s.scrollBehavior = scrollBehavior }
            return .undefined
        }
        navigateInterface.method("scroll", length: 0) { receiver, _ in
            let s = try requireNavigateState(receiver)
            guard s.intercepted, s.isDispatching else {
                throw JSHostException("InvalidStateError", "scroll() requires an intercepted navigation")
            }
            return .undefined
        }
        navigateEventPrototype = navigateInterface.prototype

        let changeStates = self.changeStates
        let changeInterface = context.installHostInterface(
            "NavigationCurrentEntryChangeEvent",
            length: 2,
            inheriting: events.eventPrototype
        ) { [weak events] object, arguments in
            guard let events else { throw JSError.host("Context closed") }
            _ = try events.initializeConstructedEvent(object, arguments: arguments)
        }
        func requireChangeState(_ receiver: JSValue) throws -> CurrentEntryChangeState {
            guard case .object(let object) = receiver, let s = changeStates.object(forKey: object) else {
                throw JSError.type("Expected a NavigationCurrentEntryChangeEvent")
            }
            return s
        }
        changeInterface.getter("navigationType") {
            try requireChangeState($0).navigationType.map { .string($0.rawValue) } ?? .null
        }
        changeInterface.getter("from") { .object(try requireChangeState($0).from) }
        currentEntryChangePrototype = changeInterface.prototype

        transitionPrototype = context.installHostInterface("NavigationTransition") { interface in
            interface.getter("navigationType") {
                .string(try TransitionState.require($0).navigationType.rawValue)
            }
            interface.getter("from") { .object(try TransitionState.require($0).from) }
            interface.getter("committed") { try TransitionState.require($0).committed.value }
            interface.getter("finished") { try TransitionState.require($0).finished.value }
        }

        precommitControllerPrototype = context.installHostInterface("NavigationPrecommitController") {
            [weak self, weak context] interface in
            interface.method("redirect", length: 1) { receiver, arguments in
                let controller = try PrecommitControllerState.require(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                try self.redirectPrecommit(controller: controller, arguments: arguments, in: context)
                return .undefined
            }
            interface.method("addHandler", length: 1) { receiver, arguments in
                let controller = try PrecommitControllerState.require(receiver)
                guard let context else { throw JSError.host("Context closed") }
                guard let first = arguments.first else {
                    throw JSError.type("NavigationPrecommitController.addHandler requires a handler function")
                }
                _ = try context.callback(from: first)
                guard let pending = controller.pending, pending.isPrecommitActive else {
                    throw JSHostException(
                        "InvalidStateError",
                        "Cannot add a handler after navigation has committed or aborted"
                    )
                }
                pending.postCommitHandlers.append(first)
                return .undefined
            }
        }

        activationPrototype = context.installHostInterface("NavigationActivation") { interface in
            interface.getter("from") { try ActivationState.require($0).from.map(JSValue.object) ?? .null }
            interface.getter("entry") { .object(try ActivationState.require($0).entry) }
            interface.getter("navigationType") {
                .string(try ActivationState.require($0).navigationType.rawValue)
            }
        }

        let navPrototype = context.installHostInterface(
            "Navigation",
            inheriting: events.targetPrototype
        ) { [weak self] interface in
            func requireNav(_ receiver: JSValue) throws -> ScriptNavigation {
                guard let self, case .object(let object) = receiver, object === self.navigationObject else {
                    throw JSError.type("Expected a Navigation receiver")
                }
                return self
            }
            interface.getter("currentEntry") { receiver in
                let nav = try requireNav(receiver)
                guard let current = nav.location.history.current else { return .null }
                return .object(try nav.makeEntry(current))
            }
            interface.getter("transition") { receiver in
                let nav = try requireNav(receiver)
                return nav.hostState?.activeTransition.map { .object($0.transitionObject) } ?? .null
            }
            interface.getter("activation") { receiver in
                let nav = try requireNav(receiver)
                return nav.hostState?.activationObject.map(JSValue.object) ?? .null
            }
            interface.getter("canGoBack") { receiver in
                .boolean(try requireNav(receiver).canGoBack())
            }
            interface.getter("canGoForward") { receiver in
                .boolean(try requireNav(receiver).canGoForward())
            }
            interface.method("entries", length: 0) { receiver, _ in
                let nav = try requireNav(receiver)
                let list = try nav.sameOriginEntries().map { pair in
                    JSValue.object(try nav.makeEntry(pair.entry))
                }
                return try nav.context.makeArray(list)
            }
            interface.method("updateCurrentEntry", length: 1) { receiver, arguments in
                try requireNav(receiver).updateCurrentEntry(arguments)
                return .undefined
            }
            interface.method("navigate", length: 1) { receiver, arguments in
                try requireNav(receiver).navigate(arguments)
            }
            interface.method("reload", length: 0) { receiver, arguments in
                try requireNav(receiver).reload(arguments)
            }
            interface.method("traverseTo", length: 1) { receiver, arguments in
                try requireNav(receiver).traverseTo(arguments)
            }
            interface.method("back", length: 0) { receiver, arguments in
                try requireNav(receiver).traverse(offset: -1, arguments: arguments)
            }
            interface.method("forward", length: 0) { receiver, arguments in
                try requireNav(receiver).traverse(offset: 1, arguments: arguments)
            }
        }
        let state = NavigationHostState(target: target, listeners: events.listeners.forSingleTarget())
        state.activationObject = try? makeInitialActivation()
        hostState = state
        let navObject = context.makeHostObject(prototype: navPrototype)
        navObject.hostState = state
        navigationObject = navObject
        for type in ["navigate", "navigatesuccess", "navigateerror", "currententrychange"] {
            state.listeners.installHandler(type, on: navObject, target: target)
        }
        bridge.window.defineAccessor("navigation") { [weak navObject] in
            navObject.map(JSValue.object) ?? .undefined
        }
    }

    /// HTML §7.4. Build both entries in the outgoing realm. A redirect through
    /// another origin must not expose even the final same-origin URL here.
    func swapActivation(for destination: Page) throws -> JSValue {
        guard let bridge, bridge.windowDocument.origin == destination.windowDocument.origin,
            let target = destination.swapEntry, let current = location.history.current
        else { return .null }
        install(in: bridge)
        guard let activationPrototype else { return .null }
        let from = try makeEntry(current)
        let type = destination.swapType
        let entry = type == .reload ? from : try makeEntry(target)
        let object = context.makeHostObject(prototype: activationPrototype)
        object.hostState = ActivationState(from: from, entry: entry, navigationType: type)
        return .object(object)
    }

    private func makeInitialActivation() throws -> JSObject? {
        guard let current = location.history.current, let activationPrototype else { return nil }
        let entryObject = try makeEntry(current)
        let fromObject: JSObject?
        if let previous = location.history.previous, matchesCSPOrigin(previous.url, current.url) {
            fromObject = try makeEntry(previous)
        } else {
            fromObject = nil
        }
        let navigationType: NavigationType = location.history.next != nil ? .traverse : .push
        let object = context.makeHostObject(prototype: activationPrototype)
        object.hostState = ActivationState(
            from: fromObject,
            entry: entryObject,
            navigationType: navigationType
        )
        return object
    }

    private func makeEntry(_ entry: NavigationHistory.Entry) throws -> JSObject {
        guard let prototype = entryPrototype else { throw JSError.host("Navigation not installed") }
        let current = location.history.current
        if entry == current, let cached = currentEntryObject,
            (cached.hostState as? EntryState)?.entry == entry
        {
            return cached
        }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = EntryState(entry: entry, currentDocumentID: current?.document)
        if entry == current { currentEntryObject = object }
        return object
    }

    private func sameOriginEntries() -> [(index: Int, entry: NavigationHistory.Entry)] {
        let all = location.history.allEntries
        let current = location.history.currentIndex
        guard all.indices.contains(current) else { return [] }
        let origin = all[current].url
        var start = current
        while start > 0 && matchesCSPOrigin(all[start - 1].url, origin) { start -= 1 }
        var end = current
        while end + 1 < all.count && matchesCSPOrigin(all[end + 1].url, origin) { end += 1 }
        return (start...end).map { ($0, all[$0]) }
    }

    private func canGoBack() -> Bool {
        let current = location.history.currentIndex
        return sameOriginEntries().contains { $0.index < current }
    }

    private func canGoForward() -> Bool {
        let current = location.history.currentIndex
        return sameOriginEntries().contains { $0.index > current }
    }

    private func makeResult(committed: JSHostPromise, finished: JSHostPromise) throws -> JSValue {
        let object = try context.makeObject()
        object["committed"] = committed.value
        object["finished"] = finished.value
        return .object(object)
    }

    private func rejectedResult(error: Error) throws -> JSValue {
        let committed = try context.makePromise()
        let finished = try context.makePromise()
        try context.reject(committed, because: error)
        try context.reject(finished, because: error)
        return try makeResult(committed: committed, finished: finished)
    }

    private func cloneState(from value: JSValue?) throws -> JSStructuredClone? {
        guard let value else { return nil }
        if case .undefined = value { return nil }
        var captured: JSStructuredClone?
        do {
            try context.withStructuredClone(value, transfer: .sequence(.undefined)) { clone in
                captured = clone
            }
        } catch is JSStructuredCloneError {
            throw JSHostException("DataCloneError", "Navigation state could not be cloned")
        }
        return captured
    }

    private func updateCurrentEntry(_ arguments: [JSValue]) throws {
        guard let first = arguments.first, case .object(let options) = first else {
            throw JSError.type("updateCurrentEntry requires an options dictionary")
        }
        let stateValue = try context.property("state", of: .object(options))
        if case .undefined = stateValue {
            throw JSError.type("updateCurrentEntry requires a state property")
        }
        guard let oldEntry = location.history.current else { return }
        let oldObject = try makeEntry(oldEntry)
        let clone = try cloneState(from: stateValue)
        location.history.updateCurrentNavigationState(clone)
        if let current = location.history.current, current == oldEntry {
            (oldObject.hostState as? EntryState)?.entry = current
        }
        try dispatchCurrentEntryChange(from: oldObject, navigationType: nil)
    }

    private func dispatchCurrentEntryChange(from oldObject: JSObject, navigationType: NavigationType?) throws
    {
        guard let navigationObject, let prototype = currentEntryChangePrototype else { return }
        let event = DOMEvent(type: "currententrychange", bubbles: false)
        try events.dispatch(event, on: navigationObject, prototype: prototype) { object in
            changeStates.setObject(
                CurrentEntryChangeState(navigationType: navigationType, from: oldObject),
                forKey: object
            )
        }
    }

    private func dispatchSimple(_ type: String) throws {
        guard let navigationObject else { return }
        try events.dispatch(DOMEvent(type: type, bubbles: false), on: navigationObject)
    }

    private func abortActiveTransition() {
        guard let ongoing = hostState?.activeTransition, !ongoing.settled else { return }
        ongoing.settled = true
        ongoing.pendingCommit?.isPrecommitActive = false
        ongoing.pendingCommit = nil
        hostState?.activeTransition = nil
        let abortError = JSHostException("AbortError", "Navigation was aborted")
        let reason = (try? context.rejectionValue(for: abortError)) ?? .undefined
        try? ongoing.signal.abort(
            reason,
            object: ongoing.signalObject,
            in: context,
            events: events
        )
        try? dispatchSimple("navigateerror")
        if !ongoing.committed {
            try? context.reject(ongoing.transitionCommitted, because: abortError)
            try? context.reject(ongoing.resultCommitted, because: abortError)
        }
        try? context.reject(ongoing.transitionFinished, because: abortError)
        try? context.reject(ongoing.resultFinished, because: abortError)
    }

    private func finishTransition(_ active: ActiveTransition) {
        guard !active.settled else { return }
        active.settled = true
        if hostState?.activeTransition === active {
            hostState?.activeTransition = nil
        }
        try? dispatchSimple("navigatesuccess")
        try? context.resolve(active.transitionFinished, with: .undefined)
        if let entry = active.entry {
            try? context.resolve(active.resultFinished, with: .object(entry))
        } else {
            try? context.resolve(active.resultFinished, with: .undefined)
        }
    }

    private func failTransition(_ active: ActiveTransition, error: Error) {
        guard !active.settled else { return }
        active.settled = true
        active.pendingCommit?.isPrecommitActive = false
        active.pendingCommit = nil
        if hostState?.activeTransition === active {
            hostState?.activeTransition = nil
        }
        let reason = (try? context.rejectionValue(for: error)) ?? .undefined
        try? active.signal.abort(
            reason,
            object: active.signalObject,
            in: context,
            events: events
        )
        try? dispatchSimple("navigateerror")
        if !active.committed {
            try? context.reject(active.transitionCommitted, because: error)
            try? context.reject(active.resultCommitted, because: error)
        }
        try? context.reject(active.transitionFinished, because: error)
        try? context.reject(active.resultFinished, because: error)
    }

    private func redirectPrecommit(
        controller: PrecommitControllerState,
        arguments: [JSValue],
        in context: JSContext
    ) throws {
        guard let first = arguments.first else {
            throw JSError.type("NavigationPrecommitController.redirect requires a URL")
        }
        let rawURL = try context.string(first)

        var historyMode = "auto"
        var hasState = false
        var newStateClone: JSStructuredClone?
        if arguments.count > 1 {
            let options = arguments[1]
            switch options {
            case .undefined, .null:
                break
            case .object(let dict):
                let modeValue = try context.property("history", of: .object(dict))
                if case .undefined = modeValue {
                } else {
                    let parsed = try context.string(modeValue)
                    guard parsed == "auto" || parsed == "push" || parsed == "replace" else {
                        throw JSError.type("Invalid history behavior '\(parsed)'")
                    }
                    historyMode = parsed
                }
                let stateValue = try context.property("state", of: .object(dict))
                if case .undefined = stateValue {
                } else {
                    hasState = true
                    newStateClone = try cloneState(from: stateValue)
                }
            default:
                throw JSError.type("NavigationPrecommitController.redirect options must be an object")
            }
        }

        guard let pending = controller.pending, pending.isPrecommitActive else {
            throw JSHostException(
                "InvalidStateError",
                "Cannot redirect after navigation has committed or aborted"
            )
        }
        guard pending.navigationType == .push || pending.navigationType == .replace else {
            throw JSHostException(
                "InvalidStateError",
                "Cannot redirect a \(pending.navigationType.rawValue) navigation"
            )
        }
        guard let bridge, let resolved = URLRecord.parse(rawURL, base: bridge.documentBaseURL),
            let newURL = URL(string: resolved.href)
        else {
            throw JSHostException("SyntaxError", "Invalid redirect URL")
        }
        guard matchesCSPOrigin(newURL, location.url) else {
            throw JSHostException("SecurityError", "Cannot redirect to a cross-origin URL")
        }

        pending.targetURL = newURL
        pending.destinationState.url = newURL.absoluteString
        if historyMode == "push" {
            pending.navigationType = .push
            pending.replace = false
            pending.transitionState.navigationType = .push
        } else if historyMode == "replace" {
            pending.navigationType = .replace
            pending.replace = true
            pending.transitionState.navigationType = .replace
        }
        if hasState {
            pending.stateClone = newStateClone
            pending.destinationState.stateClone = newStateClone
        }
    }

    private func commitPendingNavigation(_ active: ActiveTransition, pending: PendingCommit) {
        guard !active.settled, !active.committed else { return }
        pending.isPrecommitActive = false
        active.pendingCommit = nil

        if pending.navigationType == .traverse, let targetEntry = pending.targetEntry {
            location.history.commit(targetEntry.url, replacing: targetEntry, restoring: true)
        } else {
            location.history.updateNavigation(
                pending.targetURL,
                state: pending.stateClone,
                replace: pending.replace
            )
        }
        guard let updated = location.history.current else {
            failTransition(active, error: JSHostException("InvalidStateError", "No active entry"))
            return
        }
        do {
            let updatedObject = try makeEntry(updated)
            active.entry = updatedObject
            active.committed = true
            try dispatchCurrentEntryChange(from: pending.oldObject, navigationType: pending.navigationType)
            try context.resolve(active.transitionCommitted, with: .undefined)
            try context.resolve(active.resultCommitted, with: .object(updatedObject))
            runPostCommitHandlers(pending.postCommitHandlers, for: active)
        } catch {
            failTransition(active, error: error)
        }
    }

    private final class PromiseBarrier {
        var remaining: Int
        init(_ count: Int) { self.remaining = count }
    }

    private func runPostCommitHandlers(_ handlers: [JSValue], for active: ActiveTransition) {
        guard !active.settled else { return }
        guard !handlers.isEmpty else {
            finishTransition(active)
            return
        }

        var asyncOutcomes: [(value: JSValue, isNativePromise: Bool)] = []
        for handler in handlers {
            if active.settled { return }
            let outcome: JSValue
            do {
                let callback = try context.callback(from: handler)
                outcome = try context.invokeCallback(
                    callback,
                    this: .object(active.navigationObject),
                    arguments: []
                )
            } catch {
                failTransition(active, error: error)
                return
            }
            if active.settled { return }
            if case .object = outcome {
                if let thenProp = try? context.property("then", of: outcome),
                    (try? context.callback(from: thenProp)) != nil
                {
                    asyncOutcomes.append((outcome, false))
                }
            }
        }

        guard !asyncOutcomes.isEmpty else {
            finishTransition(active)
            return
        }

        let barrier = PromiseBarrier(asyncOutcomes.count)
        for item in asyncOutcomes {
            if active.settled { return }
            do {
                try context.observePromise(item.value, retaining: active) { [weak self] result in
                    guard let self, !active.settled else { return }
                    switch result {
                    case .success:
                        barrier.remaining -= 1
                        if barrier.remaining == 0 {
                            self.finishTransition(active)
                        }
                    case .failure(let error):
                        self.failTransition(active, error: error)
                    }
                }
            } catch {
                failTransition(active, error: error)
                return
            }
        }
    }

    private func navigate(_ arguments: [JSValue]) throws -> JSValue {
        guard let first = arguments.first else {
            throw JSError.type("navigation.navigate requires a URL")
        }
        let rawURL = try context.string(first)
        guard let bridge, let resolved = URLRecord.parse(rawURL, base: bridge.documentBaseURL),
            let targetURL = URL(string: resolved.href)
        else {
            return try rejectedResult(error: JSHostException("SyntaxError", "Invalid navigation URL"))
        }
        var historyMode = "auto"
        var stateClone: JSStructuredClone?
        var info: JSValue = .undefined
        if let options = arguments.dropFirst().first, case .object(let dict) = options {
            let modeValue = try context.property("history", of: .object(dict))
            if case .undefined = modeValue {} else { historyMode = try context.string(modeValue) }
            let stateValue = try context.property("state", of: .object(dict))
            stateClone = try cloneState(from: stateValue)
            info = try context.property("info", of: .object(dict))
        }
        let currentURL = location.url
        let sameOrigin = matchesCSPOrigin(targetURL, currentURL)
        let isHashChange =
            targetURL.hasSameDocumentURL(as: currentURL)
            && targetURL.fragment != currentURL.fragment
        let isReplace = historyMode == "replace" || (historyMode == "auto" && targetURL == currentURL)
        let navigationType: NavigationType = isReplace ? .replace : .push
        return try runNavigation(
            url: targetURL,
            navigationType: navigationType,
            canIntercept: sameOrigin,
            hashChange: isHashChange,
            stateClone: stateClone,
            info: info,
            key: isReplace ? (location.history.current?.key.uuidString ?? "") : "",
            id: "",
            index: -1,
            replace: isReplace,
            targetEntry: nil
        )
    }

    private func reload(_ arguments: [JSValue]) throws -> JSValue {
        guard let current = location.history.current else {
            return try rejectedResult(error: JSHostException("InvalidStateError", "No active entry"))
        }
        var stateClone = current.navigationState
        var info: JSValue = .undefined
        if let options = arguments.first, case .object(let dict) = options {
            let stateValue = try context.property("state", of: .object(dict))
            if case .undefined = stateValue {} else { stateClone = try cloneState(from: stateValue) }
            info = try context.property("info", of: .object(dict))
        }
        return try runNavigation(
            url: current.url,
            navigationType: .reload,
            canIntercept: true,
            hashChange: false,
            stateClone: stateClone,
            info: info,
            key: current.key.uuidString,
            id: current.id.uuidString,
            index: location.history.currentIndex,
            replace: true,
            targetEntry: current
        )
    }

    private func traverseTo(_ arguments: [JSValue]) throws -> JSValue {
        guard let first = arguments.first else {
            throw JSError.type("navigation.traverseTo requires a key")
        }
        let keyString = try context.string(first)
        guard let uuid = UUID(uuidString: keyString),
            let position = location.history.index(ofKey: uuid),
            let target = location.history.entry(at: position),
            sameOriginEntries().contains(where: { $0.index == position })
        else {
            return try rejectedResult(error: JSHostException("InvalidStateError", "Unknown history key"))
        }
        var info: JSValue = .undefined
        if let options = arguments.dropFirst().first, case .object(let dict) = options {
            info = try context.property("info", of: .object(dict))
        }
        return try runTraverse(target: target, position: position, info: info)
    }

    private func traverse(offset: Int, arguments: [JSValue]) throws -> JSValue {
        let targetIndex = location.history.currentIndex + offset
        guard let target = location.history.entry(at: targetIndex),
            sameOriginEntries().contains(where: { $0.index == targetIndex })
        else {
            return try rejectedResult(error: JSHostException("InvalidStateError", "Cannot traverse"))
        }
        var info: JSValue = .undefined
        if let options = arguments.first, case .object(let dict) = options {
            info = try context.property("info", of: .object(dict))
        }
        return try runTraverse(target: target, position: targetIndex, info: info)
    }

    private func runTraverse(
        target: NavigationHistory.Entry,
        position: Int,
        info: JSValue
    ) throws -> JSValue {
        let sameDoc = target.document == location.history.current?.document
        let hashChange =
            sameDoc && target.url.hasSameDocumentURL(as: location.url)
            && target.url.fragment != location.url.fragment
        return try runNavigation(
            url: target.url,
            navigationType: .traverse,
            canIntercept: sameDoc,
            hashChange: hashChange,
            stateClone: target.navigationState,
            info: info,
            key: target.key.uuidString,
            id: target.id.uuidString,
            index: position,
            replace: false,
            targetEntry: target
        )
    }

    private func runNavigation(
        url targetURL: URL,
        navigationType: NavigationType,
        canIntercept: Bool,
        hashChange: Bool,
        stateClone: JSStructuredClone?,
        info: JSValue,
        key: String,
        id: String,
        index: Int,
        replace: Bool,
        targetEntry: NavigationHistory.Entry?
    ) throws -> JSValue {
        guard let navigationObject,
            let destinationPrototype,
            let navigateEventPrototype,
            let transitionPrototype,
            let precommitControllerPrototype,
            let oldEntry = location.history.current
        else {
            return try rejectedResult(error: JSHostException("InvalidStateError", "Navigation closed"))
        }
        let oldObject = try makeEntry(oldEntry)
        let destinationState = DestinationState(
            url: targetURL.absoluteString,
            key: key,
            id: id,
            index: index,
            sameDocument: canIntercept,
            stateClone: stateClone
        )
        let destinationObject = context.makeHostObject(prototype: destinationPrototype)
        destinationObject.hostState = destinationState
        let (signalObject, signal) = ScriptAbortSignal.make(in: context, events: events)
        let state = NavigateEventState(
            navigationType: navigationType,
            destination: destinationObject,
            destinationState: destinationState,
            canIntercept: canIntercept,
            userInitiated: false,
            hashChange: hashChange,
            signalObject: signalObject,
            signal: signal,
            info: info
        )
        let event = DOMEvent(type: "navigate", bubbles: false, cancelable: true)
        state.isDispatching = true
        defer { state.isDispatching = false }
        try events.dispatch(event, on: navigationObject, prototype: navigateEventPrototype) { object in
            navigateStates.setObject(state, forKey: object)
        }
        state.isDispatching = false

        let committed = try context.makePromise()
        let finished = try context.makePromise()

        if event.defaultPrevented && !state.intercepted {
            let abortError = JSHostException("AbortError", "Navigation was aborted")
            let reason = (try? context.rejectionValue(for: abortError)) ?? .undefined
            try? signal.abort(reason, object: signalObject, in: context, events: events)
            try dispatchSimple("navigateerror")
            try context.reject(committed, because: abortError)
            try context.reject(finished, because: abortError)
            return try makeResult(committed: committed, finished: finished)
        }

        if state.intercepted {
            abortActiveTransition()

            let transitionCommitted = try context.makePromise(handled: true)
            let transitionFinished = try context.makePromise(handled: true)
            let transitionState = TransitionState(
                navigationType: navigationType,
                from: oldObject,
                committed: transitionCommitted,
                finished: transitionFinished
            )
            let transitionObject = context.makeHostObject(prototype: transitionPrototype)
            transitionObject.hostState = transitionState

            if state.precommitHandlers.isEmpty {
                // Commit synchronously when no precommitHandler was registered.
                if navigationType == .traverse, let targetEntry {
                    location.history.commit(targetEntry.url, replacing: targetEntry, restoring: true)
                } else {
                    location.history.updateNavigation(targetURL, state: stateClone, replace: replace)
                }
                guard let updated = location.history.current else {
                    let err = JSHostException("InvalidStateError", "No active entry")
                    try context.reject(committed, because: err)
                    try context.reject(finished, because: err)
                    return try makeResult(committed: committed, finished: finished)
                }
                let updatedObject = try makeEntry(updated)
                let active = ActiveTransition(
                    transitionObject: transitionObject,
                    transitionCommitted: transitionCommitted,
                    transitionFinished: transitionFinished,
                    resultCommitted: committed,
                    resultFinished: finished,
                    entry: updatedObject,
                    signalObject: signalObject,
                    signal: signal,
                    navigationObject: navigationObject
                )
                active.committed = true
                hostState?.activeTransition = active

                try dispatchCurrentEntryChange(from: oldObject, navigationType: navigationType)
                try context.resolve(transitionCommitted, with: .undefined)
                try context.resolve(committed, with: .object(updatedObject))

                runPostCommitHandlers(state.handlers, for: active)
                return try makeResult(committed: committed, finished: finished)
            }

            // Defer history commit until all precommitHandler promises settle.
            let controllerObject = context.makeHostObject(prototype: precommitControllerPrototype)
            let pending = PendingCommit(
                targetURL: targetURL,
                navigationType: navigationType,
                replace: replace,
                stateClone: stateClone,
                targetEntry: targetEntry,
                oldObject: oldObject,
                destinationObject: destinationObject,
                destinationState: destinationState,
                transitionState: transitionState,
                controllerObject: controllerObject,
                postCommitHandlers: state.handlers
            )
            controllerObject.hostState = PrecommitControllerState(pending: pending)

            let active = ActiveTransition(
                transitionObject: transitionObject,
                transitionCommitted: transitionCommitted,
                transitionFinished: transitionFinished,
                resultCommitted: committed,
                resultFinished: finished,
                entry: nil,
                signalObject: signalObject,
                signal: signal,
                navigationObject: navigationObject,
                pendingCommit: pending
            )
            hostState?.activeTransition = active

            var outcomes: [JSValue] = []
            outcomes.reserveCapacity(state.precommitHandlers.count)
            for handler in state.precommitHandlers {
                if active.settled { break }
                do {
                    let callback = try context.callback(from: handler)
                    let outcome = try context.invokeCallback(
                        callback,
                        this: .object(navigationObject),
                        arguments: [.object(controllerObject)]
                    )
                    outcomes.append(outcome)
                } catch {
                    failTransition(active, error: error)
                    return try makeResult(committed: committed, finished: finished)
                }
            }
            if active.settled {
                return try makeResult(committed: committed, finished: finished)
            }

            let barrier = PromiseBarrier(outcomes.count)
            for outcome in outcomes {
                if active.settled { break }
                do {
                    try context.observePromise(outcome, retaining: active) { [weak self] result in
                        guard let self, !active.settled else { return }
                        switch result {
                        case .success:
                            barrier.remaining -= 1
                            if barrier.remaining == 0 {
                                self.commitPendingNavigation(active, pending: pending)
                            }
                        case .failure(let error):
                            self.failTransition(active, error: error)
                        }
                    }
                } catch {
                    failTransition(active, error: error)
                    return try makeResult(committed: committed, finished: finished)
                }
            }
            return try makeResult(committed: committed, finished: finished)
        }

        // Not intercepted and not canceled.
        abortActiveTransition()
        if canIntercept && hashChange {
            if navigationType == .traverse, let targetEntry {
                location.history.commit(targetEntry.url, replacing: targetEntry, restoring: true)
            } else {
                location.history.updateNavigation(targetURL, state: stateClone, replace: replace)
            }
            if let updated = location.history.current {
                let updatedObject = try makeEntry(updated)
                try dispatchCurrentEntryChange(from: oldObject, navigationType: navigationType)
                try dispatchSimple("navigatesuccess")
                try context.resolve(committed, with: .object(updatedObject))
                try context.resolve(finished, with: .object(updatedObject))
            }
        } else if navigationType == .reload {
            location.pending = .reload
        } else if navigationType == .traverse, let targetEntry {
            location.pending = .traverse(targetEntry)
        } else if targetURL.isNetworkNavigable {
            location.pending = .navigate(targetURL)
        }
        return try makeResult(committed: committed, finished: finished)
    }
}
