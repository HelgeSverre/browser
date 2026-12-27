import DOM
import Foundation
import JavaScript

/// Lifecycle state of an HTML §6.10.2 `CloseWatcher`.
enum CloseWatcherState: Equatable {
    case active
    case destroyed
}

/// Abort subscription connecting an `AbortSignal` to a `ScriptCloseWatcher` without
/// creating a strong reference cycle between the signal and the watcher.
private final class CloseWatcherAbortAlgorithm: AbortAlgorithm {
    weak var watcher: ScriptCloseWatcher?

    init(_ watcher: ScriptCloseWatcher) {
        self.watcher = watcher
    }

    func abort(reason: JSValue) throws {
        watcher?.destroy()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {}
}

/// Host state for one `CloseWatcher` instance.
final class ScriptCloseWatcher: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    fileprivate weak var object: JSObject?
    private weak var manager: CloseWatcherManager?
    private weak var events: EventInterfaces?
    private weak var signal: ScriptAbortSignal?
    private var abortAlgorithm: CloseWatcherAbortAlgorithm?
    private(set) var state: CloseWatcherState
    private var isRunningCancelAction = false

    fileprivate init(
        object: JSObject,
        manager: CloseWatcherManager,
        events: EventInterfaces,
        active: Bool
    ) {
        self.object = object
        self.manager = manager
        self.events = events
        self.listeners = events.listeners.forSingleTarget()
        self.state = active ? .active : .destroyed
    }

    fileprivate func attach(to signal: ScriptAbortSignal) throws {
        let algorithm = CloseWatcherAbortAlgorithm(self)
        self.signal = signal
        self.abortAlgorithm = algorithm
        try signal.add(algorithm)
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    /// HTML §6.10.2 "request to close a close watcher".
    /// Returns `true` if the watcher closed or was already inactive, `false` if canceled.
    @discardableResult
    func requestToClose(canPreventClose: Bool) throws -> Bool {
        guard state == .active, !isRunningCancelAction, let object, let events else { return true }
        isRunningCancelAction = true
        defer { isRunningCancelAction = false }

        let cancelEvent = DOMEvent(type: "cancel", bubbles: false, cancelable: canPreventClose)
        try events.dispatch(cancelEvent, on: object)

        if cancelEvent.defaultPrevented {
            return false
        }
        if state == .active {
            try close()
        }
        return true
    }

    /// HTML §6.10.2 "close a close watcher".
    func close() throws {
        guard state == .active, let object, let events else { return }
        try withExtendedLifetime(object) {
            destroy()
            try events.dispatch(DOMEvent(type: "close", bubbles: false, cancelable: false), on: object)
        }
    }

    /// HTML §6.10.2 "destroy a close watcher".
    func destroy() {
        guard state == .active else { return }
        state = .destroyed
        if let algorithm = abortAlgorithm {
            signal?.remove(algorithm)
        }
        abortAlgorithm = nil
        signal = nil
        manager?.remove(self)
    }
}

/// HTML §6.10.2 per-Window close watcher manager.
///
/// Tracks active close watchers in LIFO groups and gates cancelability on
/// user activation so pages cannot indefinitely trap close requests.
final class CloseWatcherManager: JSReferenceHolder {
    private struct Entry {
        let watcher: ScriptCloseWatcher
        let object: JSObject
    }

    private weak var bridge: ScriptBridge?
    private var groups: [[Entry]] = []
    private var allowedNumberOfGroups = 1
    private var nextUserInteractionAllowsANewGroup = true

    init(bridge: ScriptBridge) {
        self.bridge = bridge
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        for group in groups {
            for entry in group {
                graph.visit(.object(entry.object))
            }
        }
    }

    func notifyUserActivation() {
        guard nextUserInteractionAllowsANewGroup else { return }
        allowedNumberOfGroups += 1
        nextUserInteractionAllowsANewGroup = false
    }

    func establish(_ watcher: ScriptCloseWatcher, object: JSObject) {
        let entry = Entry(watcher: watcher, object: object)
        if groups.count < allowedNumberOfGroups || groups.isEmpty {
            groups.append([entry])
        } else {
            groups[groups.count - 1].append(entry)
        }
        nextUserInteractionAllowsANewGroup = true
    }

    func remove(_ watcher: ScriptCloseWatcher) {
        for groupIndex in stride(from: groups.count - 1, through: 0, by: -1) {
            if let watcherIndex = groups[groupIndex].firstIndex(where: { $0.watcher === watcher }) {
                groups[groupIndex].remove(at: watcherIndex)
                if groups[groupIndex].isEmpty {
                    groups.remove(at: groupIndex)
                }
                break
            }
        }
    }

    /// HTML §6.10.2 "process close watchers" triggered by a user close request (e.g. Escape).
    /// Returns `true` if at least one active close watcher processed the request.
    func processCloseRequest() throws -> Bool {
        guard let bridge, let group = groups.last, !group.isEmpty else { return false }
        let now = bridge.timers.now()
        let hasTransientActivation = bridge.windowDocument.activation.isActive(at: now)
        let canPreventClose = groups.count < allowedNumberOfGroups && hasTransientActivation

        var processed = false
        var wasCanceled = false
        for entry in group.reversed() {
            guard entry.watcher.state == .active else { continue }
            processed = true
            let proceeded = try entry.watcher.requestToClose(canPreventClose: canPreventClose)
            if !proceeded {
                wasCanceled = true
                _ = bridge.windowDocument.consumeActivation(at: now)
                break
            }
        }
        if processed, !wasCanceled, allowedNumberOfGroups > 1 {
            allowedNumberOfGroups -= 1
        }
        return processed
    }
}

extension ScriptBridge {
    private static let closeWatcherManagerSlot = JSHostSlot("closeWatcherManager")

    private var closeWatcherManager: CloseWatcherManager? {
        guard case .object(let holder) = Self.closeWatcherManagerSlot[window] else { return nil }
        return holder.hostState as? CloseWatcherManager
    }

    func notifyCloseWatcherActivation() {
        closeWatcherManager?.notifyUserActivation()
    }

    func processCloseWatcherRequest() throws -> Bool {
        try closeWatcherManager?.processCloseRequest() ?? false
    }

    func installCloseWatcher() {
        let manager = CloseWatcherManager(bridge: self)
        let holder = context.makeHostObject(prototype: events.targetPrototype)
        holder.hostState = manager
        Self.closeWatcherManagerSlot[window] = .object(holder)

        let interface = context.installHostInterface(
            "CloseWatcher",
            length: 0,
            inheriting: events.targetPrototype
        ) { [weak self, weak manager] object, arguments in
            guard let self, let manager else { throw JSError.host("CloseWatcher realm closed") }
            let signal = try Self.parseCloseWatcherSignal(arguments.first, in: context)
            let startsActive = signal?.aborted != true
            let watcher = ScriptCloseWatcher(
                object: object,
                manager: manager,
                events: events,
                active: startsActive
            )
            object.hostState = watcher
            guard startsActive else { return }
            manager.establish(watcher, object: object)
            if let signal {
                try watcher.attach(to: signal)
            }
        }

        interface.method("requestClose", length: 0) { receiver, _ in
            let watcher = try Self.requireCloseWatcher(receiver)
            // HTML §6.10.2: `requestClose()` requests to close with requireHistoryActionActivation = false.
            try watcher.requestToClose(canPreventClose: true)
            return .undefined
        }
        interface.method("close", length: 0) { receiver, _ in
            let watcher = try Self.requireCloseWatcher(receiver)
            try watcher.close()
            return .undefined
        }
        interface.method("destroy", length: 0) { receiver, _ in
            let watcher = try Self.requireCloseWatcher(receiver)
            watcher.destroy()
            return .undefined
        }

        for type in ["cancel", "close"] {
            interface.accessor(
                "on" + type,
                get: { receiver in
                    let watcher = try Self.requireCloseWatcher(receiver)
                    return watcher.listeners.handler(type, on: watcher.target)
                },
                set: { receiver, value in
                    let watcher = try Self.requireCloseWatcher(receiver)
                    watcher.listeners.setHandler(type, on: watcher.target, to: value)
                }
            )
        }
    }

    private static func requireCloseWatcher(_ receiver: JSValue) throws -> ScriptCloseWatcher {
        guard case .object(let object) = receiver,
            let watcher = object.hostState as? ScriptCloseWatcher
        else {
            throw JSError.type("Expected a CloseWatcher receiver")
        }
        return watcher
    }

    private static func parseCloseWatcherSignal(
        _ value: JSValue?,
        in context: JSContext
    ) throws -> ScriptAbortSignal? {
        switch value {
        case nil, .undefined, .null:
            return nil
        case .object:
            let raw = try context.property("signal", of: value!)
            if case .undefined = raw { return nil }
            return try ScriptAbortSignal.require(raw, in: context)
        default:
            throw JSError.type("CloseWatcherOptions must be an object")
        }
    }
}
