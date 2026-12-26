import DOM
import Foundation
import JavaScript

/// WHATWG HTML Navigation API (`window.navigation`, `Navigation`, `NavigateEvent`,
/// `NavigationHistoryEntry`, `NavigationDestination`, `NavigationCurrentEntryChangeEvent`).
final class ScriptNavigation {
    private final class EntryState {
        let entry: NavigationHistory.Entry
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
        let url: String
        let key: String
        let id: String
        let index: Int
        let sameDocument: Bool
        let stateClone: JSStructuredClone?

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
        let navigationType: String
        let destination: JSObject
        let canIntercept: Bool
        let userInitiated: Bool
        let hashChange: Bool
        let signalObject: JSObject
        let signal: ScriptAbortSignal
        let info: JSValue
        var isDispatching = false
        var intercepted = false
        var handler: JSValue?
        var focusReset: String?
        var scrollBehavior: String?

        init(
            navigationType: String,
            destination: JSObject,
            canIntercept: Bool,
            userInitiated: Bool,
            hashChange: Bool,
            signalObject: JSObject,
            signal: ScriptAbortSignal,
            info: JSValue
        ) {
            self.navigationType = navigationType
            self.destination = destination
            self.canIntercept = canIntercept
            self.userInitiated = userInitiated
            self.hashChange = hashChange
            self.signalObject = signalObject
            self.signal = signal
            self.info = info
        }
    }

    private final class CurrentEntryChangeState {
        let navigationType: String?
        let from: JSObject

        init(navigationType: String?, from: JSObject) {
            self.navigationType = navigationType
            self.from = from
        }
    }

    private final class NavigateStateHolder: JSReferenceHolder {
        let committed: JSHostPromise
        let finished: JSHostPromise
        let entry: JSObject
        let signalObject: JSObject
        let signal: ScriptAbortSignal
        let navigationObject: JSObject

        init(
            committed: JSHostPromise,
            finished: JSHostPromise,
            entry: JSObject,
            signalObject: JSObject,
            signal: ScriptAbortSignal,
            navigationObject: JSObject
        ) {
            self.committed = committed
            self.finished = finished
            self.entry = entry
            self.signalObject = signalObject
            self.signal = signal
            self.navigationObject = navigationObject
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(committed)
            graph.visit(finished)
            graph.visit(JSValue.object(entry))
            graph.visit(JSValue.object(signalObject))
            graph.visit(JSValue.object(navigationObject))
        }
    }

    private let location: DocumentLocation
    private let context: JSContext
    private let events: EventInterfaces
    private weak var bridge: ScriptBridge?

    private let target = DOMEventTarget()
    private var navigationObject: JSObject?
    private var entryPrototype: JSObject?
    private var destinationPrototype: JSObject?
    private var navigateEventPrototype: JSObject?
    private var currentEntryChangePrototype: JSObject?

    private let navigateStates = NSMapTable<JSObject, NavigateEventState>.weakToStrongObjects()
    private let changeStates = NSMapTable<JSObject, CurrentEntryChangeState>.weakToStrongObjects()

    init(location: DocumentLocation, context: JSContext, events: EventInterfaces) {
        self.location = location
        self.context = context
        self.events = events
    }

    func install(in bridge: ScriptBridge) {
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
        ) { [weak events] object, arguments in
            guard let events else { throw JSError.host("Context closed") }
            _ = try events.initializeConstructedEvent(object, arguments: arguments)
        }
        func requireNavigateState(_ receiver: JSValue) throws -> NavigateEventState {
            guard case .object(let object) = receiver, let s = navigateStates.object(forKey: object) else {
                throw JSError.type("Expected a NavigateEvent")
            }
            return s
        }
        navigateInterface.getter("navigationType") { .string(try requireNavigateState($0).navigationType) }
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
            guard s.canIntercept else {
                throw JSHostException("SecurityError", "Cannot intercept a cross-origin navigation")
            }
            guard event.cancelable, s.isDispatching else {
                throw JSHostException("InvalidStateError", "Cannot intercept this navigation")
            }
            s.intercepted = true
            if let context, let first = arguments.first, case .object(let options) = first {
                let handlerValue = try context.property("handler", of: .object(options))
                if case .object = handlerValue {
                    s.handler = handlerValue
                } else if case .undefined = handlerValue {
                } else {
                    throw JSError.type("handler must be a function")
                }
                let focusReset = try context.property("focusReset", of: .object(options))
                if case .undefined = focusReset {} else { s.focusReset = try context.string(focusReset) }
                let scroll = try context.property("scroll", of: .object(options))
                if case .undefined = scroll {} else { s.scrollBehavior = try context.string(scroll) }
            }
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
            try requireChangeState($0).navigationType.map(JSValue.string) ?? .null
        }
        changeInterface.getter("from") { .object(try requireChangeState($0).from) }
        currentEntryChangePrototype = changeInterface.prototype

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
                _ = try requireNav(receiver)
                return .null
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
        let navObject = context.makeHostObject(prototype: navPrototype)
        navObject.hostState = target
        navigationObject = navObject
        for type in ["navigate", "navigatesuccess", "navigateerror", "currententrychange"] {
            bridge.eventListeners.installHandler(type, on: navObject, target: target)
        }
        bridge.window.defineAccessor("navigation") { [weak navObject] in
            navObject.map(JSValue.object) ?? .undefined
        }
    }

    private func makeEntry(_ entry: NavigationHistory.Entry) throws -> JSObject {
        guard let prototype = entryPrototype else { throw JSError.host("Navigation not installed") }
        let object = context.makeHostObject(prototype: prototype)
        object.hostState = EntryState(entry: entry, currentDocumentID: location.history.current?.document)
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
        try dispatchCurrentEntryChange(from: oldObject, navigationType: nil)
    }

    private func dispatchCurrentEntryChange(from oldObject: JSObject, navigationType: String?) throws {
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
        let navigationType = isReplace ? "replace" : "push"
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
            navigationType: "reload",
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
            navigationType: "traverse",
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
        navigationType: String,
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
            let oldEntry = location.history.current
        else {
            return try rejectedResult(error: JSHostException("InvalidStateError", "Navigation closed"))
        }
        let oldObject = try makeEntry(oldEntry)
        let destinationObject = context.makeHostObject(prototype: destinationPrototype)
        destinationObject.hostState = DestinationState(
            url: targetURL.absoluteString,
            key: key,
            id: id,
            index: index,
            sameDocument: canIntercept,
            stateClone: stateClone
        )
        let (signalObject, signal) = ScriptAbortSignal.make(in: context, events: events)
        let state = NavigateEventState(
            navigationType: navigationType,
            destination: destinationObject,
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
            // Update URL and history without loading a document.
            if navigationType == "traverse", let targetEntry {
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
            try dispatchCurrentEntryChange(from: oldObject, navigationType: navigationType)
            try context.resolve(committed, with: .object(updatedObject))

            if let handler = state.handler {
                let outcome: JSValue
                do {
                    let callback = try context.callback(from: handler)
                    outcome = try context.invokeCallback(
                        callback,
                        this: .object(navigationObject),
                        arguments: []
                    )
                } catch {
                    let reason = (try? context.rejectionValue(for: error)) ?? .undefined
                    try? signal.abort(reason, object: signalObject, in: context, events: events)
                    try dispatchSimple("navigateerror")
                    try context.reject(finished, because: error)
                    return try makeResult(committed: committed, finished: finished)
                }
                if case .object = outcome {
                    let holder = NavigateStateHolder(
                        committed: committed,
                        finished: finished,
                        entry: updatedObject,
                        signalObject: signalObject,
                        signal: signal,
                        navigationObject: navigationObject
                    )
                    do {
                        try context.observeNativePromise(outcome, retaining: holder) { [weak self] result in
                            guard let self else { return }
                            switch result {
                            case .success:
                                try? self.dispatchSimple("navigatesuccess")
                                try? self.context.resolve(holder.finished, with: .object(holder.entry))
                            case .failure(let error):
                                let reason = (try? self.context.rejectionValue(for: error)) ?? .undefined
                                try? holder.signal.abort(
                                    reason,
                                    object: holder.signalObject,
                                    in: self.context,
                                    events: self.events
                                )
                                try? self.dispatchSimple("navigateerror")
                                try? self.context.reject(holder.finished, because: error)
                            }
                        }
                    } catch {
                        // Non-promise object return value completes synchronously.
                        try dispatchSimple("navigatesuccess")
                        try context.resolve(finished, with: .object(updatedObject))
                    }
                } else {
                    try dispatchSimple("navigatesuccess")
                    try context.resolve(finished, with: .object(updatedObject))
                }
            } else {
                try dispatchSimple("navigatesuccess")
                try context.resolve(finished, with: .object(updatedObject))
            }
            return try makeResult(committed: committed, finished: finished)
        }

        // Not intercepted and not canceled.
        if canIntercept && hashChange {
            if navigationType == "traverse", let targetEntry {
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
        } else if navigationType == "reload" {
            location.pending = .reload
        } else if navigationType == "traverse", let targetEntry {
            location.pending = .traverse(targetEntry)
        } else if targetURL.isNetworkNavigable {
            location.pending = .navigate(targetURL)
        }
        return try makeResult(committed: committed, finished: finished)
    }
}
