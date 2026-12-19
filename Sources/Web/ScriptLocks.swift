import Foundation
import JavaScript
import Networking
import Synchronization

/// W3C Web Locks API (`LockManager` and `Lock`), partitioned by session and
/// storage origin via `LocalStorage.Key`.
///
/// No script callbacks, promise reactions, or argument conversions execute
/// while holding any mutex.
final class ScriptLocks: JSReferenceHolder {
    private enum LockMode: String, Sendable {
        case exclusive
        case shared
    }

    private enum RequestStatus: Sendable {
        case pending
        case granted
        case broken
    }

    private struct LockRecord: Sendable {
        let id: UInt64
        let name: String
        let mode: LockMode
        let clientId: String
        var status: RequestStatus
    }

    struct QueryInfo: Sendable {
        let name: String
        let mode: String
        let clientId: String
    }

    struct QuerySnapshot: Sendable {
        let held: [QueryInfo]
        let pending: [QueryInfo]
    }

    private final class OriginLockManager: Sendable {
        struct EnqueueOutcome: Sendable {
            enum Kind: Sendable {
                case grantedImmediately
                case queued
                case unavailable
            }
            let kind: Kind
            let brokenSameClient: [UInt64]
            let multiClient: Bool
        }

        struct PollOutcome: Sendable {
            let granted: [UInt64]
            let broken: [UInt64]
            let multiClient: Bool
        }

        private struct State: Sendable {
            var nextID: UInt64 = 1
            var held: [LockRecord] = []
            var pending: [LockRecord] = []
            var seenClients: Set<String> = []
            var grantedInbox: [String: [UInt64]] = [:]
            var brokenInbox: [String: [UInt64]] = [:]

            var hasMultipleClients: Bool { seenClients.count > 1 }
        }

        private let state = Mutex(State())

        func allocateID() -> UInt64 {
            state.withLock { state in
                let id = state.nextID
                state.nextID &+= 1
                if state.nextID == 0 { state.nextID = 1 }
                return id
            }
        }

        func query() -> QuerySnapshot {
            state.withLock { state in
                QuerySnapshot(
                    held: state.held.map {
                        QueryInfo(name: $0.name, mode: $0.mode.rawValue, clientId: $0.clientId)
                    },
                    pending: state.pending.map {
                        QueryInfo(name: $0.name, mode: $0.mode.rawValue, clientId: $0.clientId)
                    }
                )
            }
        }

        func hasMultipleClients() -> Bool {
            state.withLock { $0.hasMultipleClients }
        }

        func enqueue(
            id: UInt64,
            name: String,
            mode: LockMode,
            ifAvailable: Bool,
            steal: Bool,
            clientId: String
        ) -> EnqueueOutcome {
            state.withLock { state in
                state.seenClients.insert(clientId)
                let multiClient = state.hasMultipleClients

                if steal {
                    var brokenSameClient: [UInt64] = []
                    state.held.removeAll { record in
                        guard record.name == name else { return false }
                        if record.clientId == clientId {
                            brokenSameClient.append(record.id)
                        } else {
                            state.brokenInbox[record.clientId, default: []].append(record.id)
                        }
                        return true
                    }
                    let record = LockRecord(
                        id: id,
                        name: name,
                        mode: mode,
                        clientId: clientId,
                        status: .granted
                    )
                    state.held.insert(record, at: 0)
                    return EnqueueOutcome(
                        kind: .grantedImmediately,
                        brokenSameClient: brokenSameClient,
                        multiClient: multiClient
                    )
                }

                if Self.isGrantable(name: name, mode: mode, in: state) {
                    let record = LockRecord(
                        id: id,
                        name: name,
                        mode: mode,
                        clientId: clientId,
                        status: .granted
                    )
                    state.held.append(record)
                    return EnqueueOutcome(
                        kind: .grantedImmediately,
                        brokenSameClient: [],
                        multiClient: multiClient
                    )
                }

                if ifAvailable {
                    return EnqueueOutcome(
                        kind: .unavailable,
                        brokenSameClient: [],
                        multiClient: multiClient
                    )
                }

                let record = LockRecord(
                    id: id,
                    name: name,
                    mode: mode,
                    clientId: clientId,
                    status: .pending
                )
                state.pending.append(record)
                return EnqueueOutcome(
                    kind: .queued,
                    brokenSameClient: [],
                    multiClient: multiClient
                )
            }
        }

        /// Releases a held lock and grants any newly eligible pending requests.
        /// Returns IDs of requests newly granted to `clientId`.
        func release(id: UInt64, forClient clientId: String) -> [UInt64] {
            state.withLock { state in
                guard let index = state.held.firstIndex(where: { $0.id == id }) else {
                    return []
                }
                state.held.remove(at: index)
                return Self.grantEligible(in: &state, forClient: clientId)
            }
        }

        /// Removes a still-pending request due to abort. Returns `nil` if the
        /// request was no longer pending (e.g. already granted).
        func abortPending(id: UInt64, forClient clientId: String) -> [UInt64]? {
            state.withLock { state in
                guard let index = state.pending.firstIndex(where: { $0.id == id }) else {
                    return nil
                }
                state.pending.remove(at: index)
                return Self.grantEligible(in: &state, forClient: clientId)
            }
        }

        func poll(forClient clientId: String) -> PollOutcome {
            state.withLock { state in
                let granted = state.grantedInbox.removeValue(forKey: clientId) ?? []
                let broken = state.brokenInbox.removeValue(forKey: clientId) ?? []
                return PollOutcome(
                    granted: granted,
                    broken: broken,
                    multiClient: state.hasMultipleClients
                )
            }
        }

        func releaseAll(forClient clientId: String) {
            state.withLock { state in
                let hadPending = state.pending.contains { $0.clientId == clientId }
                state.pending.removeAll { $0.clientId == clientId }
                let hadHeld = state.held.contains { $0.clientId == clientId }
                state.held.removeAll { $0.clientId == clientId }
                state.seenClients.remove(clientId)
                state.grantedInbox.removeValue(forKey: clientId)
                state.brokenInbox.removeValue(forKey: clientId)
                if hadPending || hadHeld {
                    _ = Self.grantEligible(in: &state, forClient: clientId)
                }
            }
        }

        private static func isGrantable(name: String, mode: LockMode, in state: State) -> Bool {
            // An earlier queued request with the same name blocks both exclusive
            // and shared requests so callers cannot starve queued waiters.
            if state.pending.contains(where: { $0.name == name }) {
                return false
            }
            return !conflictsWithHeld(name: name, mode: mode, held: state.held)
        }

        private static func conflictsWithHeld(name: String, mode: LockMode, held: [LockRecord]) -> Bool {
            switch mode {
            case .exclusive:
                return held.contains { $0.name == name }
            case .shared:
                return held.contains { $0.name == name && $0.mode == .exclusive }
            }
        }

        private static func grantEligible(in state: inout State, forClient currentClientId: String)
            -> [UInt64]
        {
            var grantedSameClient: [UInt64] = []
            var blockedNames = Set<String>()
            var grantedIndices: [Int] = []

            for index in state.pending.indices {
                let candidate = state.pending[index]
                if blockedNames.contains(candidate.name) {
                    continue
                }
                if conflictsWithHeld(name: candidate.name, mode: candidate.mode, held: state.held) {
                    blockedNames.insert(candidate.name)
                    continue
                }
                var granted = candidate
                granted.status = .granted
                state.held.append(granted)
                grantedIndices.append(index)
                if granted.clientId == currentClientId {
                    grantedSameClient.append(granted.id)
                } else {
                    state.grantedInbox[granted.clientId, default: []].append(granted.id)
                }
            }

            for index in grantedIndices.reversed() {
                state.pending.remove(at: index)
            }
            return grantedSameClient
        }
    }

    private final class LockState {
        let name: String
        let mode: LockMode

        init(name: String, mode: LockMode) {
            self.name = name
            self.mode = mode
        }

        static func require(_ receiver: JSValue) throws -> LockState {
            guard case .object(let object) = receiver, let state = object.hostState as? LockState else {
                throw JSError.type("Illegal invocation: expected a Lock receiver")
            }
            return state
        }
    }

    private final class LockAbortAlgorithm: AbortAlgorithm {
        weak var locks: ScriptLocks?
        let requestID: UInt64

        init(locks: ScriptLocks, requestID: UInt64) {
            self.locks = locks
            self.requestID = requestID
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {}

        func abort(reason: JSValue) throws {
            locks?.handleAbort(requestID: requestID, reason: reason)
        }
    }

    private final class ActiveRequest: JSReferenceHolder {
        let id: UInt64
        let name: String
        let mode: LockMode
        let promise: JSHostPromise
        let callback: JSCallback
        let callbackValue: JSValue
        weak var signal: ScriptAbortSignal?
        var abortAlgorithm: LockAbortAlgorithm?
        var isHeld = false
        var isBroken = false
        var grantDispatched = false

        init(
            id: UInt64,
            name: String,
            mode: LockMode,
            promise: JSHostPromise,
            callback: JSCallback,
            callbackValue: JSValue,
            signal: ScriptAbortSignal?
        ) {
            self.id = id
            self.name = name
            self.mode = mode
            self.promise = promise
            self.callback = callback
            self.callbackValue = callbackValue
            self.signal = signal
        }

        func detachAbortAlgorithm() {
            if let algorithm = abortAlgorithm {
                signal?.remove(algorithm)
                abortAlgorithm = nil
            }
        }

        func visitReferences(_ graph: inout JSReferenceGraph) {
            graph.visit(promise)
            graph.visit(callbackValue)
        }
    }

    private struct LockOptions {
        var mode: LockMode = .exclusive
        var ifAvailable = false
        var steal = false
        var signal: ScriptAbortSignal?

        static func parse(_ value: JSValue, in context: JSContext) throws -> LockOptions {
            var options = LockOptions()
            switch value {
            case .undefined, .null:
                return options
            case .object:
                break
            default:
                throw JSError.type("LockOptions must be an object")
            }

            let rawMode = try context.property("mode", of: value)
            if case .undefined = rawMode {
                // Default mode is "exclusive".
            } else {
                let modeString = try context.string(rawMode)
                guard let parsed = LockMode(rawValue: modeString) else {
                    throw JSError.type("'\(modeString)' is not a valid value for enumeration LockMode")
                }
                options.mode = parsed
            }

            let rawIfAvailable = try context.property("ifAvailable", of: value)
            if case .undefined = rawIfAvailable {} else { options.ifAvailable = rawIfAvailable.isTruthy }

            let rawSteal = try context.property("steal", of: value)
            if case .undefined = rawSteal {} else { options.steal = rawSteal.isTruthy }

            let rawSignal = try context.property("signal", of: value)
            if case .undefined = rawSignal {
                // No AbortSignal supplied.
            } else {
                options.signal = try ScriptAbortSignal.require(rawSignal, in: context)
            }

            return options
        }
    }

    private static let managers = Mutex<[LocalStorage.Key: OriginLockManager]>([:])
    private static let registerCleanupOnce: Void = {
        LocalStorage.registerSessionCleanup { sessionID in
            managers.withLock { map in
                map = map.filter { $0.key.sessionID != sessionID }
            }
        }
    }()

    private weak var events: EventInterfaces?
    private weak var timers: ScriptTimers?
    private weak var context: JSContext?
    private weak var ownerObject: JSObject?
    private weak var lockPrototype: JSObject?
    private let clientId = UUID().uuidString
    private var requests: [UInt64: ActiveRequest] = [:]
    private var boundManager: OriginLockManager?
    private var pollingScheduled = false

    private init(
        events: EventInterfaces,
        timers: ScriptTimers,
        context: JSContext,
        lockPrototype: JSObject
    ) {
        _ = Self.registerCleanupOnce
        self.events = events
        self.timers = timers
        self.context = context
        self.lockPrototype = lockPrototype
    }

    deinit {
        boundManager?.releaseAll(forClient: clientId)
    }

    func visitReferences(_ graph: inout JSReferenceGraph) {
        for request in requests.values {
            graph.visit(record: request)
        }
    }

    private func requireManager() throws -> OriginLockManager {
        guard let events else { throw JSError.host("Context closed") }
        let key = events.ports.storageKey
        guard key.origin != "null" else {
            throw JSHostException("SecurityError", "LockManager is unavailable in an opaque origin")
        }
        let manager = Self.managers.withLock { map in
            if let existing = map[key] { return existing }
            let created = OriginLockManager()
            map[key] = created
            return created
        }
        boundManager = manager
        return manager
    }

    private static func requireLockManager(_ receiver: JSValue) throws -> ScriptLocks {
        guard case .object(let object) = receiver,
            let manager = object.hostState as? ScriptLocks
        else {
            throw JSError.type("Illegal invocation: expected a LockManager receiver")
        }
        return manager
    }

    private func scheduleGrant(requestID: UInt64, granted: Bool, manager: OriginLockManager) {
        guard let timers, let owner = ownerObject else { return }
        timers.queueTask(for: owner) { [weak self] _ in
            guard let self else { return }
            self.invokeCallback(requestID: requestID, granted: granted, manager: manager)
        }
    }

    private func scheduleGrants(_ ids: [UInt64], manager: OriginLockManager) {
        for id in ids {
            if let request = requests[id], !request.grantDispatched, !request.isBroken {
                request.grantDispatched = true
                request.isHeld = true
                request.detachAbortAlgorithm()
                scheduleGrant(requestID: id, granted: true, manager: manager)
            }
        }
    }

    private func ensurePolling(manager: OriginLockManager) {
        guard !pollingScheduled, !requests.isEmpty, manager.hasMultipleClients(),
            let timers, let owner = ownerObject
        else {
            return
        }
        pollingScheduled = true
        // Cross-realm notifications cannot directly touch another realm's
        // non-Sendable ScriptTimers, so poll briefly only while multiple realms
        // share this origin and this realm has active lock requests.
        timers.queueTask(for: owner, after: .milliseconds(2)) { [weak self] _ in
            guard let self else { return }
            self.pollingScheduled = false
            let outcome = manager.poll(forClient: self.clientId)
            for id in outcome.broken {
                self.handleBroken(requestID: id)
            }
            self.scheduleGrants(outcome.granted, manager: manager)
            if outcome.multiClient && !self.requests.isEmpty {
                self.ensurePolling(manager: manager)
            }
        }
    }

    private func handleBroken(requestID: UInt64) {
        guard let request = requests[requestID], !request.isBroken else { return }
        request.isBroken = true
        request.isHeld = false
        request.detachAbortAlgorithm()
        if let context {
            try? context.reject(
                request.promise,
                because: JSHostException(
                    "AbortError",
                    "Lock broken by another request with the 'steal' option."
                )
            )
        }
        if !request.grantDispatched {
            requests.removeValue(forKey: requestID)
        }
    }

    private func handleAbort(requestID: UInt64, reason: JSValue) {
        guard let manager = boundManager,
            let request = requests[requestID],
            let granted = manager.abortPending(id: requestID, forClient: clientId)
        else {
            return
        }
        request.detachAbortAlgorithm()
        requests.removeValue(forKey: requestID)
        if let context {
            do {
                let rejection = try context.rejectionReason(reason)
                try context.reject(request.promise, because: rejection)
            } catch {
                try? context.reject(request.promise, because: error)
            }
        }
        scheduleGrants(granted, manager: manager)
    }

    private func makeLockValue(name: String, mode: LockMode, in context: JSContext) -> JSValue {
        guard let lockPrototype else { return .null }
        let object = context.makeHostObject(prototype: lockPrototype)
        object.hostState = LockState(name: name, mode: mode)
        return .object(object)
    }

    func close() {
        pollingScheduled = false
        for request in requests.values {
            request.detachAbortAlgorithm()
        }
        requests.removeAll()
        boundManager?.releaseAll(forClient: clientId)
    }

    private func drainInbox(manager: OriginLockManager) {
        let outcome = manager.poll(forClient: clientId)
        for id in outcome.broken {
            handleBroken(requestID: id)
        }
        scheduleGrants(outcome.granted, manager: manager)
    }

    private func invokeCallback(requestID: UInt64, granted: Bool, manager: OriginLockManager) {
        drainInbox(manager: manager)
        guard let context, let request = requests[requestID] else { return }
        if request.isBroken {
            requests.removeValue(forKey: requestID)
            return
        }

        let lockValue: JSValue =
            granted ? makeLockValue(name: request.name, mode: request.mode, in: context) : .null

        let callbackResult: JSValue
        do {
            callbackResult = try context.invokeCallback(
                request.callback,
                this: .undefined,
                arguments: [lockValue]
            )
        } catch {
            drainInbox(manager: manager)
            if request.isHeld {
                request.isHeld = false
                let next = manager.release(id: request.id, forClient: clientId)
                scheduleGrants(next, manager: manager)
            }
            requests.removeValue(forKey: request.id)
            if !request.isBroken {
                try? context.reject(request.promise, because: error)
            }
            return
        }

        do {
            try context.observePromise(callbackResult, retaining: request) {
                [weak self, weak context, weak request] result in
                guard let self, let context, let request else { return }
                self.drainInbox(manager: manager)
                if request.isHeld {
                    request.isHeld = false
                    let next = manager.release(id: request.id, forClient: self.clientId)
                    self.scheduleGrants(next, manager: manager)
                }
                self.requests.removeValue(forKey: request.id)
                guard !request.isBroken else { return }
                switch result {
                case .success(let value):
                    try? context.resolve(request.promise, with: value)
                case .failure(let error):
                    try? context.reject(request.promise, because: error)
                }
            }
        } catch {
            drainInbox(manager: manager)
            if request.isHeld {
                request.isHeld = false
                let next = manager.release(id: request.id, forClient: clientId)
                scheduleGrants(next, manager: manager)
            }
            requests.removeValue(forKey: request.id)
            if !request.isBroken {
                try? context.reject(request.promise, because: error)
            }
        }
    }

    static func install(
        in context: JSContext,
        events: EventInterfaces,
        timers: ScriptTimers
    ) -> JSObject {
        let lockPrototype = context.installHostInterface("Lock") { interface in
            interface.getter("name") { .string(try LockState.require($0).name) }
            interface.getter("mode") { .string(try LockState.require($0).mode.rawValue) }
        }

        let managerPrototype = context.installHostInterface("LockManager") { interface in
            interface.method("request", length: 2) { [weak context] receiver, arguments in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                try context.withExceptionCapture { take in
                    do {
                        let locks = try requireLockManager(receiver)
                        let manager = try locks.requireManager()

                        guard arguments.count >= 2 else {
                            throw JSError.type("LockManager.request requires at least 2 arguments")
                        }
                        let name = try context.string(arguments[0])
                        let options: LockOptions
                        let callbackArg: JSValue
                        if arguments.count == 2 {
                            options = LockOptions()
                            callbackArg = arguments[1]
                        } else {
                            options = try LockOptions.parse(arguments[1], in: context)
                            callbackArg = arguments[2]
                        }
                        let callback = try context.callback(from: callbackArg)

                        // Web Locks §5.2 validation checks.
                        if name.hasPrefix("-") {
                            throw JSHostException("NotSupportedError", "Names cannot start with '-'")
                        }
                        if options.steal && options.ifAvailable {
                            throw JSHostException(
                                "NotSupportedError",
                                "The 'steal' and 'ifAvailable' options cannot be used together"
                            )
                        }
                        if options.steal && options.mode != .exclusive {
                            throw JSHostException(
                                "NotSupportedError",
                                "The 'steal' option may only be used with 'exclusive' mode"
                            )
                        }
                        if options.signal != nil && (options.steal || options.ifAvailable) {
                            throw JSHostException(
                                "NotSupportedError",
                                "The 'signal' option cannot be used with 'steal' or 'ifAvailable'"
                            )
                        }
                        if let signal = options.signal, signal.aborted {
                            let reason = try context.rejectionReason(signal.reason)
                            try context.reject(promise, because: reason)
                            return
                        }

                        let id = manager.allocateID()
                        let request = ActiveRequest(
                            id: id,
                            name: name,
                            mode: options.mode,
                            promise: promise,
                            callback: callback,
                            callbackValue: callbackArg,
                            signal: options.signal
                        )
                        locks.requests[id] = request

                        let outcome = manager.enqueue(
                            id: id,
                            name: name,
                            mode: options.mode,
                            ifAvailable: options.ifAvailable,
                            steal: options.steal,
                            clientId: locks.clientId
                        )

                        for brokenID in outcome.brokenSameClient {
                            locks.handleBroken(requestID: brokenID)
                        }

                        switch outcome.kind {
                        case .grantedImmediately:
                            request.grantDispatched = true
                            request.isHeld = true
                            locks.scheduleGrant(requestID: id, granted: true, manager: manager)
                        case .unavailable:
                            request.grantDispatched = true
                            request.isHeld = false
                            locks.scheduleGrant(requestID: id, granted: false, manager: manager)
                        case .queued:
                            if let signal = options.signal {
                                let algorithm = LockAbortAlgorithm(locks: locks, requestID: id)
                                request.abortAlgorithm = algorithm
                                try signal.add(algorithm)
                            }
                        }

                        if outcome.multiClient {
                            locks.ensurePolling(manager: manager)
                        }
                    } catch {
                        if let thrown = take() {
                            try context.reject(promise, because: try context.rejectionReason(thrown))
                        } else {
                            try context.reject(promise, because: error)
                        }
                    }
                }
                return promise.value
            }

            interface.method("query", length: 0) { [weak context] receiver, _ in
                guard let context else { return .undefined }
                let promise = try context.makePromise()
                do {
                    let locks = try requireLockManager(receiver)
                    let manager = try locks.requireManager()
                    let snapshot = manager.query()

                    func encode(_ list: [QueryInfo]) throws -> JSValue {
                        let objects = try list.map { info -> JSValue in
                            let entry = try context.makeObject()
                            entry["name"] = .string(info.name)
                            entry["mode"] = .string(info.mode)
                            entry["clientId"] = .string(info.clientId)
                            return .object(entry)
                        }
                        return try context.makeArray(objects)
                    }

                    let result = try context.makeObject()
                    result["held"] = try encode(snapshot.held)
                    result["pending"] = try encode(snapshot.pending)
                    try context.resolve(promise, with: .object(result))
                } catch {
                    try context.reject(promise, because: error)
                }
                return promise.value
            }
        }

        let managerObject = context.makeHostObject(prototype: managerPrototype)
        let locks = ScriptLocks(
            events: events,
            timers: timers,
            context: context,
            lockPrototype: lockPrototype
        )
        locks.ownerObject = managerObject
        managerObject.hostState = locks
        timers.onCancelAll { [weak locks] in locks?.close() }
        return managerObject
    }
}
