import DOM
import Foundation
import JavaScript
import Networking

// MARK: - Realm Entry Points

extension ScriptIndexedDB {
    func openDatabase(name: String, version: UInt64?, in context: JSContext) throws -> JSObject {
        let storageKey = try requireStorageKey()
        let request = IDBRequestState(isOpenRequest: true, source: .null, transaction: nil, events: events!)
        let requestObject = makeRequestObject(request, isOpen: true, in: context)
        request.jsObject = requestObject
        retainActive(requestObject)

        let startOpen: () -> Void = { [weak self, weak context, weak request] in
            guard let self, let context, let request else { return }
            self.performOpen(
                name: name,
                requestedVersion: version,
                storageKey: storageKey,
                request: request,
                in: context
            )
        }

        timers?.queueTask(for: self) { _ in
            startOpen()
        }
        return requestObject
    }

    func deleteDatabase(name: String, in context: JSContext) throws -> JSObject {
        let storageKey = try requireStorageKey()
        let request = IDBRequestState(isOpenRequest: true, source: .null, transaction: nil, events: events!)
        let requestObject = makeRequestObject(request, isOpen: true, in: context)
        request.jsObject = requestObject
        retainActive(requestObject)

        timers?.queueTask(for: self) { [weak self, weak context, weak request] _ in
            guard let self, let context, let request else { return }
            self.performDelete(name: name, storageKey: storageKey, request: request, in: context)
        }
        return requestObject
    }

    private func performOpen(
        name: String,
        requestedVersion: UInt64?,
        storageKey: LocalStorage.Key,
        request: IDBRequestState,
        in context: JSContext
    ) {
        let existing: IDBDatabaseSnapshot?
        do {
            existing = try IDBStorageRegistry.shared.database(for: storageKey, name: name)
        } catch {
            failOpenRequest(request, with: error, in: context)
            return
        }

        let oldVersion = existing?.version ?? 0
        let targetVersion: UInt64
        if let requestedVersion {
            if oldVersion > requestedVersion {
                failOpenRequest(
                    request,
                    with: IDBEngineError.version(
                        "The requested version (\(requestedVersion)) is less than the existing version (\(oldVersion))."
                    ),
                    in: context
                )
                return
            }
            targetVersion = requestedVersion
        } else {
            targetVersion = oldVersion == 0 ? 1 : oldVersion
        }

        // Upgrade needed when creating a new DB or increasing version.
        if targetVersion > oldVersion {
            let others = activeOtherConnections(named: name)
            for other in others {
                if let targetObj = other.jsObject {
                    dispatchVersionChangeEvent(
                        "versionchange",
                        on: targetObj,
                        oldVersion: oldVersion,
                        newVersion: targetVersion
                    )
                }
            }
            let remaining = activeOtherConnections(named: name)
            if !remaining.isEmpty {
                if let reqObj = request.jsObject {
                    dispatchVersionChangeEvent(
                        "blocked",
                        on: reqObj,
                        oldVersion: oldVersion,
                        newVersion: targetVersion
                    )
                }
                enqueueBlockedOperation(name: name) { [weak self, weak context, weak request] in
                    guard let self, let context, let request else { return }
                    self.performOpen(
                        name: name,
                        requestedVersion: requestedVersion,
                        storageKey: storageKey,
                        request: request,
                        in: context
                    )
                }
                return
            }

            // Proceed with upgrade.
            let preUpgradeSnapshot = existing ?? IDBDatabaseSnapshot(name: name, version: 0)
            var upgradeSnapshot = existing ?? IDBDatabaseSnapshot(name: name, version: targetVersion)
            upgradeSnapshot.version = targetVersion

            let connection = IDBDatabaseConnection(
                manager: self,
                storageKey: storageKey,
                name: name,
                version: targetVersion,
                snapshot: upgradeSnapshot,
                events: events!
            )
            let dbObject = makeDatabaseObject(connection, in: context)
            connection.jsObject = dbObject
            trackConnection(connection)

            let tx = IDBTransactionState(
                manager: self,
                connection: connection,
                mode: .versionchange,
                durability: "default",
                scope: upgradeSnapshot.objectStoreNames,
                originalSnapshot: preUpgradeSnapshot,
                workingSnapshot: upgradeSnapshot,
                hadExistingDatabase: existing != nil,
                openRequest: request,
                events: events!
            )
            let txObject = makeTransactionObject(tx, in: context)
            tx.jsObject = txObject
            retainActive(txObject)
            connection.versionchangeTransaction = tx
            connection.enqueueTransaction(tx)

            request.result = .object(dbObject)
            request.error = .null
            request.transaction = .object(txObject)
            request.readyState = "done"

            tx.active = true
            if let reqObj = request.jsObject {
                dispatchVersionChangeEvent(
                    "upgradeneeded",
                    on: reqObj,
                    oldVersion: oldVersion,
                    newVersion: targetVersion
                )
            }
            tx.scheduleDeactivate()
            return
        }

        // Open at existing version (no upgrade).
        let snapshot = existing ?? IDBDatabaseSnapshot(name: name, version: targetVersion)
        let connection = IDBDatabaseConnection(
            manager: self,
            storageKey: storageKey,
            name: name,
            version: targetVersion,
            snapshot: snapshot,
            events: events!
        )
        let dbObject = makeDatabaseObject(connection, in: context)
        connection.jsObject = dbObject
        trackConnection(connection)

        request.readyState = "done"
        request.result = .object(dbObject)
        request.error = .null
        request.transaction = nil
        let reqObj = request.jsObject
        defer { releaseActive(reqObj) }
        if let reqObj, let events {
            try? events.dispatch(DOMEvent(type: "success"), on: reqObj)
        }
    }

    private func performDelete(
        name: String,
        storageKey: LocalStorage.Key,
        request: IDBRequestState,
        in context: JSContext
    ) {
        let existing: IDBDatabaseSnapshot?
        do {
            existing = try IDBStorageRegistry.shared.database(for: storageKey, name: name)
        } catch {
            failOpenRequest(request, with: error, in: context)
            return
        }

        guard let existing else {
            request.readyState = "done"
            request.result = .undefined
            request.error = .null
            let reqObj = request.jsObject
            defer { releaseActive(reqObj) }
            if let reqObj {
                dispatchVersionChangeEvent("success", on: reqObj, oldVersion: 0, newVersion: nil)
            }
            return
        }

        let oldVersion = existing.version
        let others = activeOtherConnections(named: name)
        for other in others {
            if let targetObj = other.jsObject {
                dispatchVersionChangeEvent(
                    "versionchange",
                    on: targetObj,
                    oldVersion: oldVersion,
                    newVersion: nil
                )
            }
        }
        let remaining = activeOtherConnections(named: name)
        if !remaining.isEmpty {
            if let reqObj = request.jsObject {
                dispatchVersionChangeEvent("blocked", on: reqObj, oldVersion: oldVersion, newVersion: nil)
            }
            enqueueBlockedOperation(name: name) { [weak self, weak context, weak request] in
                guard let self, let context, let request else { return }
                self.performDelete(name: name, storageKey: storageKey, request: request, in: context)
            }
            return
        }

        do {
            try IDBStorageRegistry.shared.deleteDatabase(for: storageKey, name: name)
        } catch {
            failOpenRequest(request, with: error, in: context)
            return
        }

        request.readyState = "done"
        request.result = .undefined
        request.error = .null
        let reqObj = request.jsObject
        defer { releaseActive(reqObj) }
        if let reqObj {
            dispatchVersionChangeEvent("success", on: reqObj, oldVersion: oldVersion, newVersion: nil)
        }
    }

    private func failOpenRequest(_ request: IDBRequestState, with error: any Error, in context: JSContext) {
        request.readyState = "done"
        request.result = .undefined
        request.transaction = nil
        request.error = (try? domExceptionValue(for: error, in: context)) ?? .null
        let reqObj = request.jsObject
        defer { releaseActive(reqObj) }
        if let reqObj, let events {
            let event = DOMEvent(type: "error", bubbles: true, cancelable: true)
            try? events.dispatch(event, on: reqObj)
        }
    }
}

// MARK: - Core State Types

final class IDBRequestState: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    let isOpenRequest: Bool
    weak var jsObject: JSObject?
    var readyState = "pending"
    var result: JSValue = .undefined
    var error: JSValue = .null
    var source: JSValue
    var transaction: JSValue?

    init(isOpenRequest: Bool, source: JSValue, transaction: JSValue?, events: EventInterfaces) {
        self.isOpenRequest = isOpenRequest
        self.source = source
        self.transaction = transaction
        self.listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        graph.visit(result)
        graph.visit(error)
        graph.visit(source)
        if let transaction { graph.visit(transaction) }
    }
}

final class IDBDatabaseConnection: ScriptEventTarget {
    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var manager: ScriptIndexedDB?
    weak var jsObject: JSObject?
    let storageKey: LocalStorage.Key
    let name: String
    var version: UInt64
    var snapshot: IDBDatabaseSnapshot
    var isClosed = false
    var closePending = false
    weak var versionchangeTransaction: IDBTransactionState?
    private weak var runningTransaction: IDBTransactionState?
    private var queuedTransactions: [IDBTransactionState] = []

    init(
        manager: ScriptIndexedDB,
        storageKey: LocalStorage.Key,
        name: String,
        version: UInt64,
        snapshot: IDBDatabaseSnapshot,
        events: EventInterfaces
    ) {
        self.manager = manager
        self.storageKey = storageKey
        self.name = name
        self.version = version
        self.snapshot = snapshot
        self.listeners = events.listeners.forSingleTarget()
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
    }

    func enqueueTransaction(_ tx: IDBTransactionState) {
        if runningTransaction == nil {
            runningTransaction = tx
            tx.isReadyToRun = true
        } else {
            tx.isReadyToRun = false
            queuedTransactions.append(tx)
        }
    }

    func transactionDidFinish(_ tx: IDBTransactionState) {
        if runningTransaction === tx {
            runningTransaction = nil
            while !queuedTransactions.isEmpty {
                let next = queuedTransactions.removeFirst()
                if next.finished { continue }
                runningTransaction = next
                if next.mode != .versionchange {
                    refreshSnapshotFromRegistry()
                    next.originalSnapshot = snapshot
                    next.workingSnapshot = snapshot
                }
                next.isReadyToRun = true
                next.resumeExecution()
                return
            }
        } else {
            queuedTransactions.removeAll { $0 === tx }
        }
        if runningTransaction == nil && queuedTransactions.isEmpty && closePending && !isClosed {
            isClosed = true
            manager?.notifyConnectionClosed(name: name)
        }
    }

    func requestClose() {
        guard !closePending && !isClosed else { return }
        closePending = true
        if runningTransaction == nil && queuedTransactions.isEmpty {
            isClosed = true
            manager?.notifyConnectionClosed(name: name)
        }
    }

    func teardown() {
        closePending = true
        isClosed = true
        versionchangeTransaction = nil
        runningTransaction = nil
        queuedTransactions.removeAll()
    }

    func refreshSnapshotFromRegistry() {
        if let latest = try? IDBStorageRegistry.shared.database(for: storageKey, name: name) {
            snapshot = latest
            version = latest.version
        }
    }
}

enum IDBTransactionMode: String {
    case readonly
    case readwrite
    case versionchange
}

final class IDBTransactionState: ScriptEventTarget {
    struct QueuedOp {
        let request: IDBRequestState?
        let requestObject: JSObject?
        let execute: (JSContext) -> Void
    }

    let target = DOMEventTarget()
    let listeners: ScriptEventListeners
    weak var manager: ScriptIndexedDB?
    weak var jsObject: JSObject?
    let connection: IDBDatabaseConnection
    let mode: IDBTransactionMode
    let durability: String
    var scope: [String]
    var originalSnapshot: IDBDatabaseSnapshot
    var workingSnapshot: IDBDatabaseSnapshot
    let hadExistingDatabase: Bool
    weak var openRequest: IDBRequestState?

    var error: JSValue = .null
    var active = true
    var isReadyToRun = true
    var finished = false
    var aborted = false
    var committing = false
    private var queue: [QueuedOp] = []
    private var pumpScheduled = false
    private var deactivateGeneration: UInt64 = 0
    private var executingCallback = false

    // Deleted store names inside this versionchange transaction.
    var deletedStores: Set<IDBExactName> = []
    // Object store / index handle cache is not needed since handles read metadata dynamically.

    init(
        manager: ScriptIndexedDB,
        connection: IDBDatabaseConnection,
        mode: IDBTransactionMode,
        durability: String,
        scope: [String],
        originalSnapshot: IDBDatabaseSnapshot,
        workingSnapshot: IDBDatabaseSnapshot,
        hadExistingDatabase: Bool,
        openRequest: IDBRequestState?,
        events: EventInterfaces
    ) {
        self.manager = manager
        self.connection = connection
        self.mode = mode
        self.durability = durability
        self.scope = scope.sorted { IDBKey.compareUTF16($0, $1) < 0 }
        self.originalSnapshot = originalSnapshot
        self.workingSnapshot = workingSnapshot
        self.hadExistingDatabase = hadExistingDatabase
        self.openRequest = openRequest
        self.listeners = events.listeners.forSingleTarget()
        self.target.parentEventTarget = connection.target
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        listeners.visitReferences(&graph)
        graph.visit(error)
    }

    func requireActive() throws {
        guard !finished && !aborted && !committing else {
            throw JSHostException("TransactionInactiveError", "The transaction has finished.")
        }
        guard active else {
            throw JSHostException("TransactionInactiveError", "The transaction is not active.")
        }
    }

    func requireWritable() throws {
        guard mode != .readonly else {
            throw JSHostException("ReadOnlyError", "The transaction is read-only.")
        }
    }

    func enqueue(
        request: IDBRequestState?,
        requestObject: JSObject? = nil,
        _ execute: @escaping (JSContext) -> Void
    ) {
        queue.append(QueuedOp(request: request, requestObject: requestObject, execute: execute))
        schedulePump()
    }

    func scheduleDeactivate() {
        guard let timers = manager?.timers else { return }
        deactivateGeneration &+= 1
        let gen = deactivateGeneration
        timers.queueTask(for: self) { [weak self] _ in
            guard let self, !self.finished else { return }
            if self.deactivateGeneration == gen {
                self.active = false
            }
            self.maybeFinish()
        }
    }

    func resumeExecution() {
        guard isReadyToRun, !finished else { return }
        if aborted {
            if let context = manager?.context {
                finishAbort(in: context)
            }
            return
        }
        if !queue.isEmpty {
            schedulePump()
        } else {
            maybeFinish()
        }
    }

    private func schedulePump() {
        guard isReadyToRun, !pumpScheduled, !finished, let timers = manager?.timers else { return }
        pumpScheduled = true
        timers.queueTask(for: self) { [weak self] context in
            guard let self else { return }
            self.pumpScheduled = false
            self.runNext(in: context)
        }
    }

    private func runNext(in context: JSContext) {
        guard isReadyToRun, !finished else { return }
        if aborted {
            finishAbort(in: context)
            return
        }
        guard !queue.isEmpty else {
            maybeFinish()
            return
        }
        let op = queue.removeFirst()
        executingCallback = true
        active = true
        op.execute(context)
        executingCallback = false
        if aborted {
            finishAbort(in: context)
            return
        }
        if !queue.isEmpty {
            schedulePump()
        }
        scheduleDeactivate()
    }

    func maybeFinish() {
        guard isReadyToRun, !finished, !executingCallback, queue.isEmpty else { return }
        if aborted {
            if let context = manager?.context {
                finishAbort(in: context)
            }
            return
        }
        guard !active || committing else { return }
        commitNow()
    }

    func commit() throws {
        guard !finished && !aborted && !committing else {
            throw JSHostException(
                "InvalidStateError",
                "The transaction cannot be committed in its current state."
            )
        }
        active = false
        committing = true
        guard isReadyToRun else { return }
        if queue.isEmpty {
            manager?.timers?.queueTask(for: self) { [weak self] _ in
                self?.maybeFinish()
            }
        } else {
            schedulePump()
        }
    }

    private func commitNow() {
        guard !finished else { return }
        active = false

        if mode == .readwrite || mode == .versionchange {
            do {
                try IDBStorageRegistry.shared.commitSnapshot(workingSnapshot, for: connection.storageKey)
                connection.snapshot = workingSnapshot
                connection.version = workingSnapshot.version
            } catch {
                if let context = manager?.context {
                    abortWithError(
                        (try? manager?.domExceptionValue(for: error, in: context)) ?? .null,
                        in: context
                    )
                }
                return
            }
        }

        finished = true

        if mode == .versionchange {
            connection.versionchangeTransaction = nil
            if let req = openRequest {
                req.transaction = nil
            }
        }

        let txObj = jsObject
        let openReqObj = mode == .versionchange ? openRequest?.jsObject : nil
        defer {
            manager?.releaseActive(txObj)
            if let openReqObj { manager?.releaseActive(openReqObj) }
            connection.transactionDidFinish(self)
        }

        if let txObj, let events = manager?.events {
            try? events.dispatch(DOMEvent(type: "complete"), on: txObj)
        }

        if mode == .versionchange, let req = openRequest, let reqObj = req.jsObject,
            let events = manager?.events
        {
            req.readyState = "done"
            req.result = connection.jsObject.map(JSValue.object) ?? .undefined
            req.error = .null
            req.transaction = nil
            try? events.dispatch(DOMEvent(type: "success"), on: reqObj)
        }
    }

    func abortExplicitly(in context: JSContext) throws {
        guard !finished && !aborted else {
            throw JSHostException("InvalidStateError", "The transaction has already finished or aborted.")
        }
        aborted = true
        active = false
        // Per W3C IndexedDB 3.0 §2.7, explicit abort leaves tx.error === null.
        error = .null
        manager?.timers?.queueTask(for: self) { [weak self] ctx in
            self?.finishAbort(in: ctx)
        }
    }

    func abortWithError(_ jsError: JSValue, in context: JSContext) {
        guard !finished && !aborted else { return }
        aborted = true
        active = false
        error = jsError
        manager?.timers?.queueTask(for: self) { [weak self] ctx in
            self?.finishAbort(in: ctx)
        }
    }

    private func finishAbort(in context: JSContext) {
        guard !finished else { return }
        finished = true
        active = false

        let txObj = jsObject
        let openReqObj = mode == .versionchange ? openRequest?.jsObject : nil
        defer {
            manager?.releaseActive(txObj)
            if let openReqObj { manager?.releaseActive(openReqObj) }
            connection.transactionDidFinish(self)
        }

        let pending = queue
        queue.removeAll()

        let pendingError =
            (try? context.rejectionValue(
                for: JSHostException("AbortError", "The transaction was aborted.")
            )) ?? .null

        for op in pending {
            if let req = op.request {
                req.readyState = "done"
                req.result = .undefined
                req.error = pendingError
                if let reqObj = req.jsObject {
                    _ = dispatchBubblingEvent("error", bubbles: true, cancelable: false, from: reqObj)
                }
            }
        }

        // Roll back working state.
        workingSnapshot = originalSnapshot
        if mode == .versionchange {
            connection.snapshot = originalSnapshot
            connection.version = originalSnapshot.version
            connection.versionchangeTransaction = nil
            connection.closePending = true
            connection.isClosed = true
            manager?.notifyConnectionClosed(name: connection.name)
        }

        if let txObj, let events = manager?.events {
            let ev = DOMEvent(type: "abort", bubbles: true, cancelable: false)
            try? events.dispatch(ev, on: txObj)
        }

        if mode == .versionchange, let req = openRequest, let reqObj = req.jsObject {
            req.readyState = "done"
            req.result = .undefined
            req.transaction = nil
            switch error {
            case .null, .undefined:
                req.error = pendingError
            default:
                req.error = error
            }
            try? manager?.events?.dispatch(
                DOMEvent(type: "error", bubbles: true, cancelable: true),
                on: reqObj
            )
        }
    }

    @discardableResult
    func dispatchBubblingEvent(
        _ type: String,
        bubbles: Bool,
        cancelable: Bool,
        from reqObj: JSObject
    ) -> Bool {
        guard let events = manager?.events else { return false }
        let event = DOMEvent(type: type, bubbles: bubbles, cancelable: cancelable)
        try? events.dispatch(event, on: reqObj)
        return event.defaultPrevented
    }

    func succeedRequest(_ request: IDBRequestState, with value: JSValue) {
        request.readyState = "done"
        request.result = value
        request.error = .null
        if let reqObj = request.jsObject, let events = manager?.events {
            try? events.dispatch(DOMEvent(type: "success"), on: reqObj)
        }
    }

    func failRequest(_ request: IDBRequestState, with error: any Error, in context: JSContext) {
        let jsError = (try? manager?.domExceptionValue(for: error, in: context)) ?? .null
        request.readyState = "done"
        request.result = .undefined
        request.error = jsError
        if let reqObj = request.jsObject {
            let prevented = dispatchBubblingEvent("error", bubbles: true, cancelable: true, from: reqObj)
            if !prevented {
                abortWithError(jsError, in: context)
            }
        } else {
            abortWithError(jsError, in: context)
        }
    }
}

final class IDBObjectStoreHandle {
    let transaction: IDBTransactionState
    var name: String

    init(transaction: IDBTransactionState, name: String) {
        self.transaction = transaction
        self.name = name
    }

    func requireMetadata() throws -> IDBObjectStoreMetadata {
        if transaction.deletedStores.contains(IDBExactName(name)) {
            throw JSHostException("InvalidStateError", "Object store '\(name)' has been deleted.")
        }
        guard let meta = transaction.workingSnapshot.objectStoreMetadata(named: name) else {
            throw JSHostException("InvalidStateError", "Object store '\(name)' no longer exists.")
        }
        return meta
    }
}

final class IDBIndexHandle {
    let objectStore: IDBObjectStoreHandle
    var name: String

    init(objectStore: IDBObjectStoreHandle, name: String) {
        self.objectStore = objectStore
        self.name = name
    }

    var transaction: IDBTransactionState { objectStore.transaction }

    func requireMetadata() throws -> IDBIndexMetadata {
        _ = try objectStore.requireMetadata()
        guard
            let meta = transaction.workingSnapshot.indexMetadata(
                storeName: objectStore.name,
                indexName: name
            )
        else {
            throw JSHostException("InvalidStateError", "Index '\(name)' no longer exists.")
        }
        return meta
    }
}

final class IDBCursorHandle: JSReferenceHolder {
    let transaction: IDBTransactionState
    let source: IDBCursorSource
    let sourceObject: JSObject
    let direction: IDBCursorDirection
    let range: IDBKeyRangeValue?
    let keyOnly: Bool
    weak var request: IDBRequestState?
    weak var jsObject: JSObject?

    var currentKey: JSValue = .undefined
    var currentPrimaryKey: JSValue = .undefined
    var currentValue: JSValue = .undefined
    var position: IDBKey?
    var objectStorePosition: IDBKey?
    var gotValue = false

    init(
        transaction: IDBTransactionState,
        source: IDBCursorSource,
        sourceObject: JSObject,
        direction: IDBCursorDirection,
        range: IDBKeyRangeValue?,
        keyOnly: Bool,
        request: IDBRequestState
    ) {
        self.transaction = transaction
        self.source = source
        self.sourceObject = sourceObject
        self.direction = direction
        self.range = range
        self.keyOnly = keyOnly
        self.request = request
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        graph.visit(.object(sourceObject))
        graph.visit(currentKey)
        graph.visit(currentPrimaryKey)
        graph.visit(currentValue)
    }

    func applyStep(_ step: IDBCursorStep?, in context: JSContext) throws -> Bool {
        guard let step, let manager = transaction.manager else {
            gotValue = false
            return false
        }
        position = step.key
        objectStorePosition = step.primaryKey
        currentKey = try manager.jsValue(from: step.key, in: context)
        currentPrimaryKey = try manager.jsValue(from: step.primaryKey, in: context)
        if !keyOnly {
            currentValue = try manager.deserializeValue(step.value, in: context)
        }
        gotValue = true
        return true
    }
}

// MARK: - Interface Installation

extension ScriptIndexedDB {
    func makeRequestObject(_ state: IDBRequestState, isOpen: Bool, in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: isOpen ? openDBRequestPrototype : requestPrototype)
        object.hostState = state
        events?.registerTarget(object, for: state.target)
        return object
    }

    func makeDatabaseObject(_ conn: IDBDatabaseConnection, in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: databasePrototype)
        object.hostState = conn
        events?.registerTarget(object, for: conn.target)
        return object
    }

    func makeTransactionObject(_ tx: IDBTransactionState, in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: transactionPrototype)
        object.hostState = tx
        events?.registerTarget(object, for: tx.target)
        return object
    }

    func makeObjectStoreObject(_ handle: IDBObjectStoreHandle, in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: objectStorePrototype)
        object.hostState = handle
        return object
    }

    func makeIndexObject(_ handle: IDBIndexHandle, in context: JSContext) -> JSObject {
        let object = context.makeHostObject(prototype: indexPrototype)
        object.hostState = handle
        return object
    }

    func makeCursorObject(_ handle: IDBCursorHandle, in context: JSContext) -> JSObject {
        let proto = handle.keyOnly ? cursorPrototype! : cursorWithValuePrototype!
        let object = context.makeHostObject(prototype: proto)
        object.hostState = handle
        handle.jsObject = object
        return object
    }

    private static func installEventHandlers(
        _ types: [String],
        on interface: JSHostInterface,
        require: @escaping (JSValue) throws -> any ScriptEventTarget
    ) {
        for type in types {
            interface.accessor(
                "on" + type,
                get: { receiver in
                    let state = try require(receiver)
                    return state.listeners.handler(type, on: state.target)
                },
                set: { receiver, value in
                    let state = try require(receiver)
                    state.listeners.setHandler(type, on: state.target, to: value)
                }
            )
        }
    }

    func installRequestInterfaces(in context: JSContext, events: EventInterfaces) {
        func requireRequest(_ receiver: JSValue) throws -> IDBRequestState {
            guard case .object(let object) = receiver,
                let state = object.hostState as? IDBRequestState
            else {
                throw JSError.type("Illegal invocation: expected an IDBRequest receiver")
            }
            return state
        }

        requestPrototype = context.installHostInterface("IDBRequest", inheriting: events.targetPrototype) {
            interface in
            interface.getter("result") { receiver in
                let req = try requireRequest(receiver)
                guard req.readyState == "done" else {
                    throw JSHostException("InvalidStateError", "The request has not finished.")
                }
                return req.result
            }
            interface.getter("error") { receiver in
                let req = try requireRequest(receiver)
                guard req.readyState == "done" else {
                    throw JSHostException("InvalidStateError", "The request has not finished.")
                }
                return req.error
            }
            interface.getter("source") { try requireRequest($0).source }
            interface.getter("transaction") { try requireRequest($0).transaction ?? .null }
            interface.getter("readyState") { .string(try requireRequest($0).readyState) }
            Self.installEventHandlers(["success", "error"], on: interface) { try requireRequest($0) }
        }

        func requireOpenRequest(_ receiver: JSValue) throws -> IDBRequestState {
            let req = try requireRequest(receiver)
            guard req.isOpenRequest else {
                throw JSError.type("Illegal invocation: expected an IDBOpenDBRequest receiver")
            }
            return req
        }

        openDBRequestPrototype = context.installHostInterface(
            "IDBOpenDBRequest",
            inheriting: requestPrototype
        ) { interface in
            Self.installEventHandlers(["blocked", "upgradeneeded"], on: interface) {
                try requireOpenRequest($0)
            }
        }
    }

    func installDatabaseInterface(in context: JSContext, events: EventInterfaces) {
        func requireDB(_ receiver: JSValue) throws -> IDBDatabaseConnection {
            guard case .object(let object) = receiver,
                let state = object.hostState as? IDBDatabaseConnection
            else {
                throw JSError.type("Illegal invocation: expected an IDBDatabase receiver")
            }
            return state
        }

        databasePrototype = context.installHostInterface("IDBDatabase", inheriting: events.targetPrototype) {
            [weak self, weak context] interface in
            interface.getter("name") { .string(try requireDB($0).name) }
            interface.getter("version") { .number(Double(try requireDB($0).version)) }
            interface.getter("objectStoreNames") { [weak self, weak context] receiver in
                let db = try requireDB(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                return .object(
                    self.stringLists.make(
                        {
                            if let tx = db.versionchangeTransaction {
                                return tx.workingSnapshot.objectStoreNames
                            }
                            return db.snapshot.objectStoreNames
                        },
                        in: context
                    )
                )
            }
            Self.installEventHandlers(["abort", "close", "error", "versionchange"], on: interface) {
                try requireDB($0)
            }
            interface.method("createObjectStore", length: 1) {
                [weak self, weak context] receiver, arguments in
                let db = try requireDB(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                guard let tx = db.versionchangeTransaction else {
                    throw JSHostException(
                        "InvalidStateError",
                        "createObjectStore can only be called during a versionchange transaction."
                    )
                }
                try tx.requireActive()
                guard let first = arguments.first else {
                    throw JSError.type("IDBDatabase.createObjectStore requires a name argument")
                }
                let storeName = try context.string(first)
                var keyPath: IDBKeyPath?
                var autoIncrement = false
                if let options = arguments.dropFirst().first, case .object = options {
                    let rawKeyPath = try context.property("keyPath", of: options)
                    keyPath = try self.idbKeyPath(from: rawKeyPath, in: context)
                    autoIncrement = try context.property("autoIncrement", of: options).isTruthy
                }
                do {
                    try tx.workingSnapshot.createObjectStore(
                        name: storeName,
                        keyPath: keyPath,
                        autoIncrement: autoIncrement
                    )
                } catch {
                    throw self.domException(for: error)
                }
                let exact = IDBExactName(storeName)
                tx.deletedStores.remove(exact)
                if !tx.scope.contains(where: { IDBExactName($0) == exact }) {
                    tx.scope.append(storeName)
                    tx.scope.sort { IDBKey.compareUTF16($0, $1) < 0 }
                }
                return .object(
                    self.makeObjectStoreObject(
                        IDBObjectStoreHandle(transaction: tx, name: storeName),
                        in: context
                    )
                )
            }
            interface.method("deleteObjectStore", length: 1) {
                [weak self, weak context] receiver, arguments in
                let db = try requireDB(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                guard let tx = db.versionchangeTransaction else {
                    throw JSHostException(
                        "InvalidStateError",
                        "deleteObjectStore can only be called during a versionchange transaction."
                    )
                }
                try tx.requireActive()
                guard let first = arguments.first else {
                    throw JSError.type("IDBDatabase.deleteObjectStore requires a name argument")
                }
                let storeName = try context.string(first)
                do {
                    try tx.workingSnapshot.deleteObjectStore(name: storeName)
                } catch {
                    throw self.domException(for: error)
                }
                let exact = IDBExactName(storeName)
                tx.deletedStores.insert(exact)
                tx.scope.removeAll { IDBExactName($0) == exact }
                return .undefined
            }
            interface.method("transaction", length: 1) { [weak self, weak context] receiver, arguments in
                let db = try requireDB(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                guard let first = arguments.first else {
                    throw JSError.type("IDBDatabase.transaction requires storeNames")
                }
                guard !db.isClosed && !db.closePending else {
                    throw JSHostException("InvalidStateError", "The database connection is closing.")
                }
                if db.versionchangeTransaction != nil {
                    throw JSHostException(
                        "InvalidStateError",
                        "A versionchange transaction is running."
                    )
                }
                var storeNames: [String] = []
                if self.isArray(first, in: context) {
                    let rawLen = try context.property("length", of: first)
                    let count = Int(try Self.toUnsignedLongLong(rawLen, in: context))
                    storeNames.reserveCapacity(count)
                    for i in 0..<count {
                        let item = try context.property(String(i), of: first)
                        storeNames.append(try context.string(item))
                    }
                } else {
                    storeNames.append(try context.string(first))
                }
                guard !storeNames.isEmpty else {
                    throw JSHostException("InvalidAccessError", "The storeNames sequence is empty.")
                }
                let mode: IDBTransactionMode
                if let modeArg = arguments.dropFirst().first, !modeArg.isUndefined {
                    let modeStr = try context.string(modeArg)
                    switch modeStr {
                    case "readonly": mode = .readonly
                    case "readwrite": mode = .readwrite
                    default:
                        throw JSError.type("Invalid transaction mode '\(modeStr)'")
                    }
                } else {
                    mode = .readonly
                }
                var durability = "default"
                if let optArg = arguments.dropFirst(2).first, case .object = optArg {
                    let rawDur = try context.property("durability", of: optArg)
                    if !rawDur.isUndefined {
                        let d = try context.string(rawDur)
                        guard d == "default" || d == "strict" || d == "relaxed" else {
                            throw JSError.type("Invalid durability '\(d)'")
                        }
                        durability = d
                    }
                }

                // Refresh snapshot so cross-realm commits (e.g. DedicatedWorker) are visible.
                db.refreshSnapshotFromRegistry()
                let existingNames = db.snapshot.objectStoreNames
                for storeName in storeNames {
                    let exact = IDBExactName(storeName)
                    if !existingNames.contains(where: { IDBExactName($0) == exact }) {
                        throw JSHostException(
                            "NotFoundError",
                            "Object store '\(storeName)' was not found."
                        )
                    }
                }

                // Deduplicate scope names preserving UTF-16 order.
                var uniqueScope: [String] = []
                var seenNames: Set<IDBExactName> = []
                for name in storeNames {
                    let exact = IDBExactName(name)
                    if seenNames.insert(exact).inserted {
                        uniqueScope.append(name)
                    }
                }

                let tx = IDBTransactionState(
                    manager: self,
                    connection: db,
                    mode: mode,
                    durability: durability,
                    scope: uniqueScope,
                    originalSnapshot: db.snapshot,
                    workingSnapshot: db.snapshot,
                    hadExistingDatabase: true,
                    openRequest: nil,
                    events: events
                )
                let txObj = self.makeTransactionObject(tx, in: context)
                tx.jsObject = txObj
                self.retainActive(txObj)
                db.enqueueTransaction(tx)
                tx.scheduleDeactivate()
                return .object(txObj)
            }
            interface.method("close", length: 0) { receiver, _ in
                let db = try requireDB(receiver)
                db.requestClose()
                return .undefined
            }
        }
    }

    func installTransactionInterface(in context: JSContext, events: EventInterfaces) {
        func requireTx(_ receiver: JSValue) throws -> IDBTransactionState {
            guard case .object(let object) = receiver,
                let state = object.hostState as? IDBTransactionState
            else {
                throw JSError.type("Illegal invocation: expected an IDBTransaction receiver")
            }
            return state
        }

        transactionPrototype = context.installHostInterface(
            "IDBTransaction",
            inheriting: events.targetPrototype
        ) { [weak self, weak context] interface in
            interface.getter("objectStoreNames") { [weak self, weak context] receiver in
                let tx = try requireTx(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                return .object(self.stringLists.make({ tx.scope }, in: context))
            }
            interface.getter("mode") { .string(try requireTx($0).mode.rawValue) }
            interface.getter("durability") { .string(try requireTx($0).durability) }
            interface.getter("db") { try requireTx($0).connection.jsObject.map(JSValue.object) ?? .null }
            interface.getter("error") { try requireTx($0).error }
            Self.installEventHandlers(["abort", "complete", "error"], on: interface) { try requireTx($0) }
            interface.method("objectStore", length: 1) { [weak self, weak context] receiver, arguments in
                let tx = try requireTx(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                guard !tx.finished else {
                    throw JSHostException("InvalidStateError", "The transaction has finished.")
                }
                guard let first = arguments.first else {
                    throw JSError.type("IDBTransaction.objectStore requires a name")
                }
                let name = try context.string(first)
                let exact = IDBExactName(name)
                guard tx.scope.contains(where: { IDBExactName($0) == exact }) else {
                    throw JSHostException("NotFoundError", "Object store '\(name)' is not in scope.")
                }
                return .object(
                    self.makeObjectStoreObject(
                        IDBObjectStoreHandle(transaction: tx, name: name),
                        in: context
                    )
                )
            }
            interface.method("abort", length: 0) { [weak context] receiver, _ in
                let tx = try requireTx(receiver)
                guard let context else { throw JSError.host("Context closed") }
                try tx.abortExplicitly(in: context)
                return .undefined
            }
            interface.method("commit", length: 0) { receiver, _ in
                let tx = try requireTx(receiver)
                try tx.commit()
                return .undefined
            }
        }
    }

    func installObjectStoreInterface(in context: JSContext) {
        func requireStore(_ receiver: JSValue) throws -> (JSObject, IDBObjectStoreHandle) {
            guard case .object(let object) = receiver,
                let handle = object.hostState as? IDBObjectStoreHandle
            else {
                throw JSError.type("Illegal invocation: expected an IDBObjectStore receiver")
            }
            return (object, handle)
        }

        objectStorePrototype = context.installHostInterface("IDBObjectStore") {
            [weak self, weak context] interface in
            interface.accessor(
                "name",
                get: { .string(try requireStore($0).1.name) },
                set: { [weak self, weak context] receiver, value in
                    let handle = try requireStore(receiver).1
                    guard let self, let context else { throw JSError.host("Context closed") }
                    let tx = handle.transaction
                    guard tx.mode == .versionchange else {
                        throw JSHostException(
                            "InvalidStateError",
                            "Object store name can only be modified during a versionchange transaction."
                        )
                    }
                    try tx.requireActive()
                    let newName = try context.string(value)
                    let oldName = handle.name
                    do {
                        try tx.workingSnapshot.renameObjectStore(oldName: oldName, newName: newName)
                    } catch {
                        throw self.domException(for: error)
                    }
                    handle.name = newName
                    let oldExact = IDBExactName(oldName)
                    tx.scope.removeAll { IDBExactName($0) == oldExact }
                    tx.scope.append(newName)
                    tx.scope.sort { IDBKey.compareUTF16($0, $1) < 0 }
                }
            )
            interface.getter("keyPath") { [weak self, weak context] receiver in
                let handle = try requireStore(receiver).1
                guard let self, let context else { throw JSError.host("Context closed") }
                let meta = try handle.requireMetadata()
                return try self.jsValue(from: meta.keyPath, in: context)
            }
            interface.getter("indexNames") { [weak self, weak context] receiver in
                let handle = try requireStore(receiver).1
                guard let self, let context else { throw JSError.host("Context closed") }
                return .object(
                    self.stringLists.make(
                        {
                            handle.transaction.workingSnapshot.objectStoreMetadata(named: handle.name)?
                                .indexNames ?? []
                        },
                        in: context
                    )
                )
            }
            interface.getter("transaction") {
                try requireStore($0).1.transaction.jsObject.map(JSValue.object) ?? .null
            }
            interface.getter("autoIncrement") {
                .boolean(try requireStore($0).1.requireMetadata().autoIncrement)
            }

            for (methodName, noOverwrite) in [("put", false), ("add", true)] {
                interface.method(methodName, length: 1) { [weak self, weak context] receiver, arguments in
                    let (storeObj, handle) = try requireStore(receiver)
                    guard let self, let context else { throw JSError.host("Context closed") }
                    guard let valueArg = arguments.first else {
                        throw JSError.type("IDBObjectStore.\(methodName) requires a value argument")
                    }
                    let keyArg = arguments.count >= 2 ? arguments[1] : .undefined
                    return .object(
                        try self.enqueueWrite(
                            storeObj: storeObj,
                            handle: handle,
                            value: valueArg,
                            explicitKeyArg: keyArg,
                            noOverwrite: noOverwrite,
                            in: context
                        )
                    )
                }
            }

            interface.method("delete", length: 1) { [weak self, weak context] receiver, arguments in
                let (storeObj, handle) = try requireStore(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                try tx.requireWritable()
                guard let arg = arguments.first else {
                    throw JSError.type("IDBObjectStore.delete requires a key or key range")
                }
                guard let range = try self.idbKeyRange(from: arg, in: context) else {
                    throw JSHostException("DataError", "Invalid key or key range.")
                }
                let (req, reqObj) = self.makeQueryRequest(
                    source: .object(storeObj),
                    tx: tx,
                    in: context
                )
                let storeName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak tx, weak req] ctx in
                    guard let tx, let req else { return }
                    do {
                        try tx.workingSnapshot.deleteRecords(storeName: storeName, range: range)
                        tx.succeedRequest(req, with: .undefined)
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("clear", length: 0) { [weak self, weak context] receiver, _ in
                let (storeObj, handle) = try requireStore(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                try tx.requireWritable()
                let (req, reqObj) = self.makeQueryRequest(
                    source: .object(storeObj),
                    tx: tx,
                    in: context
                )
                let storeName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak tx, weak req] ctx in
                    guard let tx, let req else { return }
                    do {
                        try tx.workingSnapshot.clearStore(storeName: storeName)
                        tx.succeedRequest(req, with: .undefined)
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("get", length: 1) { [weak self, weak context] receiver, arguments in
                let (storeObj, handle) = try requireStore(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                guard let arg = arguments.first,
                    let range = try self.idbKeyRange(from: arg, in: context)
                else {
                    throw JSHostException("DataError", "Invalid key or key range.")
                }
                let (req, reqObj) = self.makeQueryRequest(source: .object(storeObj), tx: tx, in: context)
                let storeName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        guard
                            let record = try tx.workingSnapshot.getRecord(storeName: storeName, range: range)
                        else {
                            tx.succeedRequest(req, with: .undefined)
                            return
                        }
                        tx.succeedRequest(req, with: try self.deserializeValue(record.value, in: ctx))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("getKey", length: 1) { [weak self, weak context] receiver, arguments in
                let (storeObj, handle) = try requireStore(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                guard let arg = arguments.first,
                    let range = try self.idbKeyRange(from: arg, in: context)
                else {
                    throw JSHostException("DataError", "Invalid key or key range.")
                }
                let (req, reqObj) = self.makeQueryRequest(source: .object(storeObj), tx: tx, in: context)
                let storeName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        guard let key = try tx.workingSnapshot.getKey(storeName: storeName, range: range)
                        else {
                            tx.succeedRequest(req, with: .undefined)
                            return
                        }
                        tx.succeedRequest(req, with: try self.jsValue(from: key, in: ctx))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("getAll", length: 0) { [weak self, weak context] receiver, arguments in
                let (storeObj, handle) = try requireStore(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                let parsed = try self.parseGetAllArguments(arguments, in: context)
                let (req, reqObj) = self.makeQueryRequest(source: .object(storeObj), tx: tx, in: context)
                let storeName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        let records = try tx.workingSnapshot.getAll(
                            storeName: storeName,
                            range: parsed.range,
                            count: parsed.count,
                            direction: parsed.direction
                        )
                        let values = try records.map { try self.deserializeValue($0.value, in: ctx) }
                        tx.succeedRequest(req, with: try ctx.makeArray(values))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("getAllKeys", length: 0) { [weak self, weak context] receiver, arguments in
                let (storeObj, handle) = try requireStore(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                let parsed = try self.parseGetAllArguments(arguments, in: context)
                let (req, reqObj) = self.makeQueryRequest(source: .object(storeObj), tx: tx, in: context)
                let storeName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        let keys = try tx.workingSnapshot.getAllKeys(
                            storeName: storeName,
                            range: parsed.range,
                            count: parsed.count,
                            direction: parsed.direction
                        )
                        let values = try keys.map { try self.jsValue(from: $0, in: ctx) }
                        tx.succeedRequest(req, with: try ctx.makeArray(values))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("getAllRecords", length: 0) { [weak self, weak context] receiver, arguments in
                let (storeObj, handle) = try requireStore(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                let parsed = try self.parseGetAllRecordsOptions(arguments.first, in: context)
                let (req, reqObj) = self.makeQueryRequest(source: .object(storeObj), tx: tx, in: context)
                let storeName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        let records = try tx.workingSnapshot.getAllRecords(
                            storeName: storeName,
                            range: parsed.range,
                            count: parsed.count,
                            direction: parsed.direction
                        )
                        let items: [JSValue] = try records.map { record in
                            let keyValue = try self.jsValue(from: record.key, in: ctx)
                            let primaryKeyValue = try self.jsValue(from: record.key, in: ctx)
                            let value = try self.deserializeValue(record.value, in: ctx)
                            return .object(
                                self.makeRecordObject(
                                    key: keyValue,
                                    primaryKey: primaryKeyValue,
                                    value: value,
                                    in: ctx
                                )
                            )
                        }
                        tx.succeedRequest(req, with: try ctx.makeArray(items))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("count", length: 0) { [weak self, weak context] receiver, arguments in
                let (storeObj, handle) = try requireStore(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                let range =
                    arguments.isEmpty ? nil : try self.idbKeyRange(from: arguments[0], in: context)
                let (req, reqObj) = self.makeQueryRequest(source: .object(storeObj), tx: tx, in: context)
                let storeName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak tx, weak req] ctx in
                    guard let tx, let req else { return }
                    do {
                        let total = try tx.workingSnapshot.count(storeName: storeName, range: range)
                        tx.succeedRequest(req, with: .number(Double(total)))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            for (methodName, keyOnly) in [("openCursor", false), ("openKeyCursor", true)] {
                interface.method(methodName, length: 0) { [weak self, weak context] receiver, arguments in
                    let (storeObj, handle) = try requireStore(receiver)
                    guard let self, let context else { throw JSError.host("Context closed") }
                    let tx = handle.transaction
                    let meta = try handle.requireMetadata()
                    try tx.requireActive()
                    let range =
                        arguments.isEmpty ? nil : try self.idbKeyRange(from: arguments[0], in: context)
                    let direction = try self.parseDirection(arguments.dropFirst().first, in: context)
                    return .object(
                        self.enqueueOpenCursor(
                            source: .objectStore(name: meta.name),
                            sourceObject: storeObj,
                            tx: tx,
                            range: range,
                            direction: direction,
                            keyOnly: keyOnly,
                            in: context
                        )
                    )
                }
            }

            interface.method("index", length: 1) { [weak self, weak context] receiver, arguments in
                let handle = try requireStore(receiver).1
                guard let self, let context else { throw JSError.host("Context closed") }
                guard !handle.transaction.finished else {
                    throw JSHostException("InvalidStateError", "The transaction has finished.")
                }
                _ = try handle.requireMetadata()
                guard let first = arguments.first else {
                    throw JSError.type("IDBObjectStore.index requires a name")
                }
                let indexName = try context.string(first)
                guard
                    handle.transaction.workingSnapshot.indexMetadata(
                        storeName: handle.name,
                        indexName: indexName
                    ) != nil
                else {
                    throw JSHostException("NotFoundError", "Index '\(indexName)' was not found.")
                }
                return .object(
                    self.makeIndexObject(
                        IDBIndexHandle(objectStore: handle, name: indexName),
                        in: context
                    )
                )
            }

            interface.method("createIndex", length: 2) { [weak self, weak context] receiver, arguments in
                let handle = try requireStore(receiver).1
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                guard tx.mode == .versionchange else {
                    throw JSHostException(
                        "InvalidStateError",
                        "createIndex can only be called during a versionchange transaction."
                    )
                }
                try tx.requireActive()
                let storeMeta = try handle.requireMetadata()
                guard arguments.count >= 2 else {
                    throw JSError.type("IDBObjectStore.createIndex requires name and keyPath")
                }
                let indexName = try context.string(arguments[0])
                guard let keyPath = try self.idbKeyPath(from: arguments[1], in: context) else {
                    throw JSHostException("SyntaxError", "Invalid keyPath for index.")
                }
                var unique = false
                var multiEntry = false
                if let options = arguments.dropFirst(2).first, case .object = options {
                    unique = try context.property("unique", of: options).isTruthy
                    multiEntry = try context.property("multiEntry", of: options).isTruthy
                }
                // Synchronously validate & register index metadata so store.indexNames and store.index()
                // reflect the new index immediately.
                do {
                    try tx.workingSnapshot.createIndex(
                        storeName: storeMeta.name,
                        indexName: indexName,
                        keyPath: keyPath,
                        unique: unique,
                        multiEntry: multiEntry,
                        populate: { _ in [] }
                    )
                } catch {
                    throw self.domException(for: error)
                }

                // Populate existing records asynchronously in FIFO order; if a unique/data constraint
                // fails, abort the upgrade transaction so schema & data roll back cleanly.
                let storeName = storeMeta.name
                let metadata = IDBIndexMetadata(
                    name: indexName,
                    keyPath: keyPath,
                    unique: unique,
                    multiEntry: multiEntry
                )
                tx.enqueue(request: nil) { [weak self, weak tx] ctx in
                    guard let self, let tx else { return }
                    guard
                        tx.workingSnapshot.indexMetadata(storeName: storeName, indexName: indexName) != nil
                    else {
                        return
                    }
                    do {
                        try tx.workingSnapshot.deleteIndex(storeName: storeName, indexName: indexName)
                        try tx.workingSnapshot.createIndex(
                            storeName: storeName,
                            indexName: indexName,
                            keyPath: keyPath,
                            unique: unique,
                            multiEntry: multiEntry
                        ) { cloned in
                            guard let jsVal = try? self.deserializeValue(cloned, in: ctx) else {
                                return []
                            }
                            return self.extractIndexKeys(metadata: metadata, from: jsVal, in: ctx)
                        }
                    } catch {
                        let jsErr = (try? self.domExceptionValue(for: error, in: ctx)) ?? .null
                        tx.abortWithError(jsErr, in: ctx)
                    }
                }

                return .object(
                    self.makeIndexObject(
                        IDBIndexHandle(objectStore: handle, name: indexName),
                        in: context
                    )
                )
            }

            interface.method("deleteIndex", length: 1) { [weak self, weak context] receiver, arguments in
                let handle = try requireStore(receiver).1
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                guard tx.mode == .versionchange else {
                    throw JSHostException(
                        "InvalidStateError",
                        "deleteIndex can only be called during a versionchange transaction."
                    )
                }
                try tx.requireActive()
                let storeMeta = try handle.requireMetadata()
                guard let first = arguments.first else {
                    throw JSError.type("IDBObjectStore.deleteIndex requires an index name")
                }
                let indexName = try context.string(first)
                do {
                    try tx.workingSnapshot.deleteIndex(storeName: storeMeta.name, indexName: indexName)
                } catch {
                    throw self.domException(for: error)
                }
                return .undefined
            }
        }
    }

    func installIndexInterface(in context: JSContext) {
        func requireIndex(_ receiver: JSValue) throws -> (JSObject, IDBIndexHandle) {
            guard case .object(let object) = receiver,
                let handle = object.hostState as? IDBIndexHandle
            else {
                throw JSError.type("Illegal invocation: expected an IDBIndex receiver")
            }
            return (object, handle)
        }

        indexPrototype = context.installHostInterface("IDBIndex") { [weak self, weak context] interface in
            interface.accessor(
                "name",
                get: { .string(try requireIndex($0).1.name) },
                set: { [weak self, weak context] receiver, value in
                    let handle = try requireIndex(receiver).1
                    guard let self, let context else { throw JSError.host("Context closed") }
                    let tx = handle.transaction
                    guard tx.mode == .versionchange else {
                        throw JSHostException(
                            "InvalidStateError",
                            "Index name can only be modified during a versionchange transaction."
                        )
                    }
                    try tx.requireActive()
                    let newName = try context.string(value)
                    do {
                        try tx.workingSnapshot.renameIndex(
                            storeName: handle.objectStore.name,
                            oldName: handle.name,
                            newName: newName
                        )
                    } catch {
                        throw self.domException(for: error)
                    }
                    handle.name = newName
                }
            )
            interface.getter("objectStore") { [weak self, weak context] receiver in
                let handle = try requireIndex(receiver).1
                guard let self, let context else { throw JSError.host("Context closed") }
                return .object(self.makeObjectStoreObject(handle.objectStore, in: context))
            }
            interface.getter("keyPath") { [weak self, weak context] receiver in
                let handle = try requireIndex(receiver).1
                guard let self, let context else { throw JSError.host("Context closed") }
                let meta = try handle.requireMetadata()
                return try self.jsValue(from: meta.keyPath, in: context)
            }
            interface.getter("multiEntry") { .boolean(try requireIndex($0).1.requireMetadata().multiEntry) }
            interface.getter("unique") { .boolean(try requireIndex($0).1.requireMetadata().unique) }

            interface.method("get", length: 1) { [weak self, weak context] receiver, arguments in
                let (indexObj, handle) = try requireIndex(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                guard let arg = arguments.first,
                    let range = try self.idbKeyRange(from: arg, in: context)
                else {
                    throw JSHostException("DataError", "Invalid key or key range.")
                }
                let (req, reqObj) = self.makeQueryRequest(source: .object(indexObj), tx: tx, in: context)
                let storeName = handle.objectStore.name
                let indexName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        guard
                            let clone = try tx.workingSnapshot.indexGet(
                                storeName: storeName,
                                indexName: indexName,
                                range: range
                            )
                        else {
                            tx.succeedRequest(req, with: .undefined)
                            return
                        }
                        tx.succeedRequest(req, with: try self.deserializeValue(clone, in: ctx))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("getKey", length: 1) { [weak self, weak context] receiver, arguments in
                let (indexObj, handle) = try requireIndex(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                guard let arg = arguments.first,
                    let range = try self.idbKeyRange(from: arg, in: context)
                else {
                    throw JSHostException("DataError", "Invalid key or key range.")
                }
                let (req, reqObj) = self.makeQueryRequest(source: .object(indexObj), tx: tx, in: context)
                let storeName = handle.objectStore.name
                let indexName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        guard
                            let key = try tx.workingSnapshot.indexGetKey(
                                storeName: storeName,
                                indexName: indexName,
                                range: range
                            )
                        else {
                            tx.succeedRequest(req, with: .undefined)
                            return
                        }
                        tx.succeedRequest(req, with: try self.jsValue(from: key, in: ctx))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("getAll", length: 0) { [weak self, weak context] receiver, arguments in
                let (indexObj, handle) = try requireIndex(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                let parsed = try self.parseGetAllArguments(arguments, in: context)
                let (req, reqObj) = self.makeQueryRequest(source: .object(indexObj), tx: tx, in: context)
                let storeName = handle.objectStore.name
                let indexName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        let clones = try tx.workingSnapshot.indexGetAll(
                            storeName: storeName,
                            indexName: indexName,
                            range: parsed.range,
                            count: parsed.count,
                            direction: parsed.direction
                        )
                        let values = try clones.map { try self.deserializeValue($0, in: ctx) }
                        tx.succeedRequest(req, with: try ctx.makeArray(values))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("getAllKeys", length: 0) { [weak self, weak context] receiver, arguments in
                let (indexObj, handle) = try requireIndex(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                let parsed = try self.parseGetAllArguments(arguments, in: context)
                let (req, reqObj) = self.makeQueryRequest(source: .object(indexObj), tx: tx, in: context)
                let storeName = handle.objectStore.name
                let indexName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        let keys = try tx.workingSnapshot.indexGetAllKeys(
                            storeName: storeName,
                            indexName: indexName,
                            range: parsed.range,
                            count: parsed.count,
                            direction: parsed.direction
                        )
                        let values = try keys.map { try self.jsValue(from: $0, in: ctx) }
                        tx.succeedRequest(req, with: try ctx.makeArray(values))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("getAllRecords", length: 0) { [weak self, weak context] receiver, arguments in
                let (indexObj, handle) = try requireIndex(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                let parsed = try self.parseGetAllRecordsOptions(arguments.first, in: context)
                let (req, reqObj) = self.makeQueryRequest(source: .object(indexObj), tx: tx, in: context)
                let storeName = handle.objectStore.name
                let indexName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        let records = try tx.workingSnapshot.indexGetAllRecords(
                            storeName: storeName,
                            indexName: indexName,
                            range: parsed.range,
                            count: parsed.count,
                            direction: parsed.direction
                        )
                        let items: [JSValue] = try records.map { record in
                            let keyValue = try self.jsValue(from: record.indexKey, in: ctx)
                            let primaryKeyValue = try self.jsValue(from: record.primaryKey, in: ctx)
                            let value = try self.deserializeValue(record.value, in: ctx)
                            return .object(
                                self.makeRecordObject(
                                    key: keyValue,
                                    primaryKey: primaryKeyValue,
                                    value: value,
                                    in: ctx
                                )
                            )
                        }
                        tx.succeedRequest(req, with: try ctx.makeArray(items))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("count", length: 0) { [weak self, weak context] receiver, arguments in
                let (indexObj, handle) = try requireIndex(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = handle.transaction
                let meta = try handle.requireMetadata()
                try tx.requireActive()
                let range =
                    arguments.isEmpty ? nil : try self.idbKeyRange(from: arguments[0], in: context)
                let (req, reqObj) = self.makeQueryRequest(source: .object(indexObj), tx: tx, in: context)
                let storeName = handle.objectStore.name
                let indexName = meta.name
                tx.enqueue(request: req, requestObject: reqObj) { [weak tx, weak req] ctx in
                    guard let tx, let req else { return }
                    do {
                        let total = try tx.workingSnapshot.indexCount(
                            storeName: storeName,
                            indexName: indexName,
                            range: range
                        )
                        tx.succeedRequest(req, with: .number(Double(total)))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            for (methodName, keyOnly) in [("openCursor", false), ("openKeyCursor", true)] {
                interface.method(methodName, length: 0) { [weak self, weak context] receiver, arguments in
                    let (indexObj, handle) = try requireIndex(receiver)
                    guard let self, let context else { throw JSError.host("Context closed") }
                    let tx = handle.transaction
                    let meta = try handle.requireMetadata()
                    try tx.requireActive()
                    let range =
                        arguments.isEmpty ? nil : try self.idbKeyRange(from: arguments[0], in: context)
                    let direction = try self.parseDirection(arguments.dropFirst().first, in: context)
                    return .object(
                        self.enqueueOpenCursor(
                            source: .index(storeName: handle.objectStore.name, indexName: meta.name),
                            sourceObject: indexObj,
                            tx: tx,
                            range: range,
                            direction: direction,
                            keyOnly: keyOnly,
                            in: context
                        )
                    )
                }
            }
        }
    }

    func installCursorInterfaces(in context: JSContext) {
        func requireCursor(_ receiver: JSValue) throws -> IDBCursorHandle {
            guard case .object(let object) = receiver,
                let handle = object.hostState as? IDBCursorHandle
            else {
                throw JSError.type("Illegal invocation: expected an IDBCursor receiver")
            }
            return handle
        }

        cursorPrototype = context.installHostInterface("IDBCursor") { [weak self, weak context] interface in
            interface.getter("source") { .object(try requireCursor($0).sourceObject) }
            interface.getter("direction") { .string(try requireCursor($0).direction.rawValue) }
            interface.getter("key") { try requireCursor($0).currentKey }
            interface.getter("primaryKey") { try requireCursor($0).currentPrimaryKey }
            interface.getter("request") {
                try requireCursor($0).request?.jsObject.map(JSValue.object) ?? .null
            }

            interface.method("advance", length: 1) { [weak context] receiver, arguments in
                let cursor = try requireCursor(receiver)
                guard let context else { throw JSError.host("Context closed") }
                guard let first = arguments.first else {
                    throw JSError.type("IDBCursor.advance requires a count")
                }
                let count = try Self.toEnforceRangeUnsignedLong(first, in: context)
                guard count >= 1 else {
                    throw JSError.type("IDBCursor.advance count must be greater than 0")
                }
                try cursor.transaction.requireActive()
                guard cursor.gotValue else {
                    throw JSHostException("InvalidStateError", "The cursor is already iterating or finished.")
                }
                cursor.gotValue = false
                guard let req = cursor.request, let reqObj = req.jsObject else { return .undefined }
                let cursorObj = cursor.jsObject
                req.readyState = "pending"
                req.result = .undefined
                let tx = cursor.transaction
                tx.enqueue(request: req, requestObject: reqObj) { [weak tx, weak req] ctx in
                    guard let tx, let req else { return }
                    do {
                        let step = try tx.workingSnapshot.stepCursor(
                            source: cursor.source,
                            range: cursor.range,
                            direction: cursor.direction,
                            position: cursor.position,
                            objectStorePosition: cursor.objectStorePosition,
                            count: Int(count)
                        )
                        if try cursor.applyStep(step, in: ctx) {
                            tx.succeedRequest(req, with: cursorObj.map(JSValue.object) ?? .null)
                        } else {
                            tx.succeedRequest(req, with: .null)
                        }
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .undefined
            }

            interface.method("continue", length: 0) { [weak self, weak context] receiver, arguments in
                let cursor = try requireCursor(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                try cursor.transaction.requireActive()
                guard cursor.gotValue else {
                    throw JSHostException("InvalidStateError", "The cursor is already iterating or finished.")
                }
                let targetKey: IDBKey?
                if let first = arguments.first, !first.isUndefined {
                    targetKey = try self.idbKey(from: first, in: context)
                } else {
                    targetKey = nil
                }
                if let targetKey, let pos = cursor.position {
                    let cmp = IDBKey.compare(targetKey, pos)
                    if cursor.direction.isForward && cmp <= 0 {
                        throw JSHostException(
                            "DataError",
                            "The parameter is less than or equal to this cursor's position."
                        )
                    }
                    if !cursor.direction.isForward && cmp >= 0 {
                        throw JSHostException(
                            "DataError",
                            "The parameter is greater than or equal to this cursor's position."
                        )
                    }
                }
                cursor.gotValue = false
                guard let req = cursor.request, let reqObj = req.jsObject else { return .undefined }
                let cursorObj = cursor.jsObject
                req.readyState = "pending"
                req.result = .undefined
                let tx = cursor.transaction
                tx.enqueue(request: req, requestObject: reqObj) { [weak tx, weak req] ctx in
                    guard let tx, let req else { return }
                    do {
                        let step = try tx.workingSnapshot.stepCursor(
                            source: cursor.source,
                            range: cursor.range,
                            direction: cursor.direction,
                            position: cursor.position,
                            objectStorePosition: cursor.objectStorePosition,
                            targetKey: targetKey
                        )
                        if try cursor.applyStep(step, in: ctx) {
                            tx.succeedRequest(req, with: cursorObj.map(JSValue.object) ?? .null)
                        } else {
                            tx.succeedRequest(req, with: .null)
                        }
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .undefined
            }

            interface.method("continuePrimaryKey", length: 2) {
                [weak self, weak context] receiver, arguments in
                let cursor = try requireCursor(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                try cursor.transaction.requireActive()
                guard case .index = cursor.source else {
                    throw JSHostException(
                        "InvalidAccessError",
                        "continuePrimaryKey is only valid on index cursors."
                    )
                }
                guard !cursor.direction.isUnique else {
                    throw JSHostException(
                        "InvalidAccessError",
                        "continuePrimaryKey is not valid for unique cursor directions."
                    )
                }
                guard cursor.gotValue else {
                    throw JSHostException("InvalidStateError", "The cursor is already iterating or finished.")
                }
                guard arguments.count >= 2 else {
                    throw JSError.type("IDBCursor.continuePrimaryKey requires key and primaryKey")
                }
                let targetKey = try self.idbKey(from: arguments[0], in: context)
                let targetPK = try self.idbKey(from: arguments[1], in: context)
                if let pos = cursor.position, let objPos = cursor.objectStorePosition {
                    let keyCmp = IDBKey.compare(targetKey, pos)
                    if cursor.direction == .next {
                        if keyCmp < 0 || (keyCmp == 0 && IDBKey.compare(targetPK, objPos) <= 0) {
                            throw JSHostException(
                                "DataError",
                                "The parameter is less than or equal to this cursor's position."
                            )
                        }
                    } else if cursor.direction == .prev {
                        if keyCmp > 0 || (keyCmp == 0 && IDBKey.compare(targetPK, objPos) >= 0) {
                            throw JSHostException(
                                "DataError",
                                "The parameter is greater than or equal to this cursor's position."
                            )
                        }
                    }
                }
                cursor.gotValue = false
                guard let req = cursor.request, let reqObj = req.jsObject else { return .undefined }
                let cursorObj = cursor.jsObject
                req.readyState = "pending"
                req.result = .undefined
                let tx = cursor.transaction
                tx.enqueue(request: req, requestObject: reqObj) { [weak tx, weak req] ctx in
                    guard let tx, let req else { return }
                    do {
                        let step = try tx.workingSnapshot.stepCursor(
                            source: cursor.source,
                            range: cursor.range,
                            direction: cursor.direction,
                            position: cursor.position,
                            objectStorePosition: cursor.objectStorePosition,
                            targetKey: targetKey,
                            targetPrimaryKey: targetPK
                        )
                        if try cursor.applyStep(step, in: ctx) {
                            tx.succeedRequest(req, with: cursorObj.map(JSValue.object) ?? .null)
                        } else {
                            tx.succeedRequest(req, with: .null)
                        }
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .undefined
            }

            interface.method("update", length: 1) { [weak self, weak context] receiver, arguments in
                let cursor = try requireCursor(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = cursor.transaction
                try tx.requireActive()
                try tx.requireWritable()
                guard !cursor.keyOnly else {
                    throw JSHostException("InvalidStateError", "Cannot call update() on a key cursor.")
                }
                guard cursor.gotValue, let primaryKey = cursor.objectStorePosition else {
                    throw JSHostException("InvalidStateError", "The cursor does not currently have a value.")
                }
                guard let valueArg = arguments.first else {
                    throw JSError.type("IDBCursor.update requires a value argument")
                }
                let storeName: String
                switch cursor.source {
                case .objectStore(let s): storeName = s
                case .index(let s, _): storeName = s
                }
                guard let storeMeta = tx.workingSnapshot.objectStoreMetadata(named: storeName) else {
                    throw JSHostException("InvalidStateError", "Object store no longer exists.")
                }
                let cloned = try self.cloneValue(valueArg, in: context)
                let deserialized = try self.deserializeValue(cloned, in: context)
                if let keyPath = storeMeta.keyPath {
                    let extracted = try self.extractPrimaryKey(at: keyPath, from: deserialized, in: context)
                    guard let extracted, IDBKey.compare(extracted, primaryKey) == 0 else {
                        throw JSHostException(
                            "DataError",
                            "The key in the updated value does not match the cursor's primary key."
                        )
                    }
                }
                let indexKeys = self.extractAllIndexKeys(
                    snapshot: tx.workingSnapshot,
                    storeName: storeName,
                    from: deserialized,
                    in: context
                )
                let (req, reqObj) = self.makeQueryRequest(source: receiver, tx: tx, in: context)
                tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
                    guard let self, let tx, let req else { return }
                    do {
                        let stored = try tx.workingSnapshot.putRecord(
                            storeName: storeName,
                            key: primaryKey,
                            value: cloned,
                            noOverwrite: false,
                            indexKeys: indexKeys
                        )
                        tx.succeedRequest(req, with: try self.jsValue(from: stored, in: ctx))
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }

            interface.method("delete", length: 0) { [weak self, weak context] receiver, _ in
                let cursor = try requireCursor(receiver)
                guard let self, let context else { throw JSError.host("Context closed") }
                let tx = cursor.transaction
                try tx.requireActive()
                try tx.requireWritable()
                guard cursor.gotValue, let primaryKey = cursor.objectStorePosition else {
                    throw JSHostException("InvalidStateError", "The cursor does not currently have a value.")
                }
                let storeName: String
                switch cursor.source {
                case .objectStore(let s): storeName = s
                case .index(let s, _): storeName = s
                }
                let range = try IDBKeyRangeValue.only(primaryKey)
                let (req, reqObj) = self.makeQueryRequest(source: receiver, tx: tx, in: context)
                tx.enqueue(request: req, requestObject: reqObj) { [weak tx, weak req] ctx in
                    guard let tx, let req else { return }
                    do {
                        try tx.workingSnapshot.deleteRecords(storeName: storeName, range: range)
                        tx.succeedRequest(req, with: .undefined)
                    } catch {
                        tx.failRequest(req, with: error, in: ctx)
                    }
                }
                return .object(reqObj)
            }
        }

        cursorWithValuePrototype = context.installHostInterface(
            "IDBCursorWithValue",
            inheriting: cursorPrototype
        ) { interface in
            interface.getter("value") { receiver in
                let cursor = try requireCursor(receiver)
                guard !cursor.keyOnly else {
                    throw JSError.type("Illegal invocation: expected an IDBCursorWithValue receiver")
                }
                return cursor.currentValue
            }
        }
    }

    // MARK: - Shared Operation Helpers

    private func makeQueryRequest(source: JSValue, tx: IDBTransactionState, in context: JSContext)
        -> (IDBRequestState, JSObject)
    {
        let req = IDBRequestState(
            isOpenRequest: false,
            source: source,
            transaction: tx.jsObject.map(JSValue.object),
            events: events!
        )
        let reqObj = makeRequestObject(req, isOpen: false, in: context)
        req.jsObject = reqObj
        req.target.parentEventTarget = tx.target
        return (req, reqObj)
    }

    private func parseDirection(_ arg: JSValue?, in context: JSContext) throws -> IDBCursorDirection {
        guard let arg, !arg.isUndefined else { return .next }
        let raw = try context.string(arg)
        guard let dir = IDBCursorDirection(rawValue: raw) else {
            throw JSError.type("Invalid cursor direction '\(raw)'")
        }
        return dir
    }

    private struct ParsedGetAllOptions {
        let range: IDBKeyRangeValue?
        let count: Int?
        let direction: IDBCursorDirection
    }

    private func isGetAllOptionsDictionary(_ value: JSValue, in context: JSContext) -> Bool {
        guard case .object(let object) = value else { return false }
        if object.hostState is KeyRangeBox { return false }
        if isArray(value, in: context) { return false }
        if isBufferSource(value, in: context) { return false }
        if let dateGetTime,
            context.withExceptionCapture({ take in
                defer { _ = take() }
                return (try? context.invokeCallback(dateGetTime, this: value, arguments: [])) != nil
            })
        {
            return false
        }
        return true
    }

    private func parseGetAllOptionsDictionary(
        _ objectValue: JSValue,
        fallbackCount: Int? = nil,
        in context: JSContext
    ) throws -> ParsedGetAllOptions {
        let rawCount = try context.property("count", of: objectValue)
        let count: Int?
        if !rawCount.isUndefined {
            count = Int(try Self.toEnforceRangeUnsignedLong(rawCount, in: context))
        } else {
            count = fallbackCount
        }
        let rawDirection = try context.property("direction", of: objectValue)
        let direction = try parseDirection(rawDirection, in: context)
        let rawQuery = try context.property("query", of: objectValue)
        let range = try idbKeyRange(from: rawQuery, in: context)
        return ParsedGetAllOptions(range: range, count: count, direction: direction)
    }

    private func parseGetAllArguments(
        _ arguments: [JSValue],
        in context: JSContext
    ) throws -> ParsedGetAllOptions {
        let positionalCount: Int? =
            arguments.count >= 2 && !arguments[1].isUndefined
            ? Int(try Self.toEnforceRangeUnsignedLong(arguments[1], in: context))
            : nil
        guard let first = arguments.first else {
            return ParsedGetAllOptions(range: nil, count: positionalCount, direction: .next)
        }
        switch first {
        case .undefined, .null:
            return ParsedGetAllOptions(range: nil, count: positionalCount, direction: .next)
        case .object where isGetAllOptionsDictionary(first, in: context):
            return try parseGetAllOptionsDictionary(
                first,
                fallbackCount: positionalCount,
                in: context
            )
        default:
            let range = try idbKeyRange(from: first, in: context)
            return ParsedGetAllOptions(range: range, count: positionalCount, direction: .next)
        }
    }

    private func parseGetAllRecordsOptions(
        _ arg: JSValue?,
        in context: JSContext
    ) throws -> ParsedGetAllOptions {
        guard let arg else {
            return ParsedGetAllOptions(range: nil, count: nil, direction: .next)
        }
        switch arg {
        case .undefined, .null:
            return ParsedGetAllOptions(range: nil, count: nil, direction: .next)
        case .object:
            return try parseGetAllOptionsDictionary(arg, in: context)
        default:
            throw JSError.type("IDBGetAllOptions must be an object")
        }
    }

    private func enqueueOpenCursor(
        source: IDBCursorSource,
        sourceObject: JSObject,
        tx: IDBTransactionState,
        range: IDBKeyRangeValue?,
        direction: IDBCursorDirection,
        keyOnly: Bool,
        in context: JSContext
    ) -> JSObject {
        let (req, reqObj) = makeQueryRequest(source: .object(sourceObject), tx: tx, in: context)
        let cursor = IDBCursorHandle(
            transaction: tx,
            source: source,
            sourceObject: sourceObject,
            direction: direction,
            range: range,
            keyOnly: keyOnly,
            request: req
        )
        let cursorObj = makeCursorObject(cursor, in: context)
        tx.enqueue(request: req, requestObject: reqObj) { [weak cursor, weak tx, weak req] ctx in
            guard let cursor, let tx, let req else { return }
            do {
                let step = try tx.workingSnapshot.stepCursor(
                    source: cursor.source,
                    range: cursor.range,
                    direction: cursor.direction,
                    position: nil,
                    objectStorePosition: nil
                )
                if try cursor.applyStep(step, in: ctx) {
                    tx.succeedRequest(req, with: .object(cursorObj))
                } else {
                    tx.succeedRequest(req, with: .null)
                }
            } catch {
                tx.failRequest(req, with: error, in: ctx)
            }
        }
        return reqObj
    }

    private func enqueueWrite(
        storeObj: JSObject,
        handle: IDBObjectStoreHandle,
        value: JSValue,
        explicitKeyArg: JSValue,
        noOverwrite: Bool,
        in context: JSContext
    ) throws -> JSObject {
        let tx = handle.transaction
        let meta = try handle.requireMetadata()
        try tx.requireActive()
        try tx.requireWritable()

        let hasExplicitKey: Bool
        if case .undefined = explicitKeyArg {
            hasExplicitKey = false
        } else {
            hasExplicitKey = true
        }

        if meta.keyPath != nil && hasExplicitKey {
            throw JSHostException(
                "DataError",
                "The object store uses in-line keys and the key parameter was provided."
            )
        }
        if meta.keyPath == nil && !meta.autoIncrement && !hasExplicitKey {
            throw JSHostException(
                "DataError",
                "The object store uses out-of-line keys and has no key generator and the key parameter was not provided."
            )
        }

        let explicitKey: IDBKey? = hasExplicitKey ? try idbKey(from: explicitKeyArg, in: context) : nil
        let initialClone = try cloneValue(value, in: context)
        let clonedJSValue = try deserializeValue(initialClone, in: context)

        var needsKeyGeneration = false
        var precomputedPrimaryKey = explicitKey

        if let keyPath = meta.keyPath {
            if let extracted = try extractPrimaryKey(at: keyPath, from: clonedJSValue, in: context) {
                precomputedPrimaryKey = extracted
            } else if meta.autoIncrement {
                try checkKeyInjectable(at: keyPath, into: clonedJSValue, in: context)
                needsKeyGeneration = true
            } else {
                throw JSHostException(
                    "DataError",
                    "Evaluating the object store's key path did not yield a value."
                )
            }
        } else if precomputedPrimaryKey == nil && meta.autoIncrement {
            needsKeyGeneration = true
        }

        let precomputedIndexKeys: [String: [IDBKey]]? =
            (needsKeyGeneration && meta.keyPath != nil)
            ? nil
            : extractAllIndexKeys(
                snapshot: tx.workingSnapshot,
                storeName: meta.name,
                from: clonedJSValue,
                in: context
            )

        let (req, reqObj) = makeQueryRequest(source: .object(storeObj), tx: tx, in: context)
        let storeName = meta.name
        let storeKeyPath = meta.keyPath

        tx.enqueue(request: req, requestObject: reqObj) { [weak self, weak tx, weak req] ctx in
            guard let self, let tx, let req else { return }
            do {
                let effectiveKey: IDBKey
                let effectiveClone: JSStructuredClone
                let effectiveIndexKeys: [String: [IDBKey]]

                if needsKeyGeneration {
                    let generated = try tx.workingSnapshot.generateKey(forStore: storeName)
                    effectiveKey = generated
                    if let storeKeyPath {
                        let mutableClone = try self.deserializeValue(initialClone, in: ctx)
                        try self.injectKey(generated, at: storeKeyPath, into: mutableClone, in: ctx)
                        effectiveClone = try self.cloneValue(mutableClone, in: ctx)
                        effectiveIndexKeys = self.extractAllIndexKeys(
                            snapshot: tx.workingSnapshot,
                            storeName: storeName,
                            from: mutableClone,
                            in: ctx
                        )
                    } else {
                        effectiveClone = initialClone
                        effectiveIndexKeys = precomputedIndexKeys ?? [:]
                    }
                } else {
                    guard let precomputedPrimaryKey else {
                        throw IDBEngineError.data("Missing key")
                    }
                    effectiveKey = precomputedPrimaryKey
                    effectiveClone = initialClone
                    effectiveIndexKeys = precomputedIndexKeys ?? [:]
                }

                let storedKey = try tx.workingSnapshot.putRecord(
                    storeName: storeName,
                    key: effectiveKey,
                    value: effectiveClone,
                    noOverwrite: noOverwrite,
                    indexKeys: effectiveIndexKeys
                )
                tx.succeedRequest(req, with: try self.jsValue(from: storedKey, in: ctx))
            } catch {
                tx.failRequest(req, with: error, in: ctx)
            }
        }
        return reqObj
    }
}
